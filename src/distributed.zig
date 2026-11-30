//! Building blocks for a transport-agnostic distributed deployment.
//! Network IO and durable consensus state are supplied by the embedding server.
const std = @import("std");

pub const Node = struct {
    id: []const u8,
    active: bool = true,
};

pub const ReplicaSet = struct {
    primary: usize,
    replicas: []usize,
};

const ScoredNode = struct { index: usize, score: u64 };

fn scoredNodeLess(_: void, a: ScoredNode, b: ScoredNode) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.index < b.index;
}

/// FNV-1a is used only for deterministic placement, not for security.
pub fn hashKey(key: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (key) |byte| {
        h = (h ^ byte) *% 0x100000001b3;
    }
    return h;
}

/// Rendezvous hashing gives stable placement as membership changes and avoids
/// maintaining a mutable ring. `replicas` includes the primary.
pub fn place(allocator: std.mem.Allocator, nodes: []const Node, key: []const u8, replicas: usize) !ReplicaSet {
    if (replicas == 0) return error.InvalidReplicaCount;
    var active_count: usize = 0;
    for (nodes) |node| {
        if (node.active) active_count += 1;
    }
    if (active_count == 0) return error.NoActiveNodes;
    const count = @min(replicas, active_count);
    const scores = try allocator.alloc(ScoredNode, active_count);
    defer allocator.free(scores);
    var n: usize = 0;
    for (nodes, 0..) |node, i| {
        if (!node.active) continue;
        var bytes = std.ArrayList(u8).empty;
        defer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, key);
        try bytes.append(allocator, 0xff);
        try bytes.appendSlice(allocator, node.id);
        scores[n] = .{ .index = i, .score = hashKey(bytes.items) };
        n += 1;
    }
    std.mem.sort(ScoredNode, scores, {}, scoredNodeLess);
    const selected = try allocator.alloc(usize, count);
    for (0..count) |i| selected[i] = scores[i].index;
    return .{ .primary = selected[0], .replicas = selected };
}

pub fn freeReplicaSet(allocator: std.mem.Allocator, set: ReplicaSet) void {
    allocator.free(set.replicas);
}

pub const Heartbeat = struct {
    last_seen_ms: u64 = 0,
    timeout_ms: u64,
    pub fn observe(self: *Heartbeat, now_ms: u64) void { self.last_seen_ms = now_ms; }
    pub fn isAlive(self: Heartbeat, now_ms: u64) bool {
        return now_ms <= self.last_seen_ms or now_ms - self.last_seen_ms <= self.timeout_ms;
    }
};

/// Election bookkeeping only. Persist term/vote and exchange messages through
/// a real consensus transport before using this in a multi-process cluster.
pub const Election = struct {
    term: u64 = 0,
    voted_for: ?usize = null,
    leader: ?usize = null,

    pub fn begin(self: *Election, candidate: usize) !u64 {
        if (self.term == std.math.maxInt(u64)) return error.TermExhausted;
        self.term += 1;
        self.voted_for = candidate;
        self.leader = null;
        return self.term;
    }

    pub fn recordVote(self: *Election, term: u64, candidate: usize) bool {
        if (term < self.term) return false;
        if (term > self.term) {
            self.term = term;
            self.voted_for = null;
            self.leader = null;
        }
        if (self.voted_for) |voted| return voted == candidate;
        self.voted_for = candidate;
        return true;
    }

    pub fn establish(self: *Election, term: u64, candidate: usize, votes: usize, members: usize) !void {
        if (members == 0 or votes < members / 2 + 1) return error.NoQuorum;
        if (term != self.term or self.voted_for != candidate) return error.StaleElection;
        self.leader = candidate;
    }
};

pub fn hasQuorum(acknowledgements: usize, members: usize) bool {
    return members != 0 and acknowledgements >= members / 2 + 1;
}

pub const WalReplicator = struct {
    context: *anyopaque,
    send_fn: *const fn (*anyopaque, []const u8, u64, []const u8) anyerror!void,

    /// Fan out a committed WAL record; returns only after a majority including
    /// the local leader has acknowledged it. Caller handles retry/idempotency.
    pub fn replicate(self: WalReplicator, peers: []const []const u8, sequence: u64, record: []const u8, acknowledgements_including_local: usize) !void {
        for (peers) |peer| try self.send_fn(self.context, peer, sequence, record);
        if (!hasQuorum(acknowledgements_including_local, peers.len + 1)) return error.NoQuorum;
    }
};

pub const Range = struct { start: u64, end: u64, owner: usize };
pub const Move = struct { start: u64, end: u64, from: usize, to: usize };

/// Produce ownership changes by comparing old and new hash-space ranges.
pub fn rebalancePlan(allocator: std.mem.Allocator, old: []const Range, new: []const Range) ![]Move {
    var moves = std.ArrayList(Move).empty;
    errdefer moves.deinit(allocator);
    for (new) |target| {
        for (old) |source| {
            const start = @max(target.start, source.start);
            const end = @min(target.end, source.end);
            if (start < end and target.owner != source.owner)
                try moves.append(allocator, .{ .start = start, .end = end, .from = source.owner, .to = target.owner });
        }
    }
    return moves.toOwnedSlice(allocator);
}

pub const SearchHit = struct { id: u64, score: f64 };

/// Merge per-shard top-k hits, deduplicate IDs by their highest score, then sort.
pub fn mergeSearch(allocator: std.mem.Allocator, shards: []const []const SearchHit, limit: usize) ![]SearchHit {
    var best = std.AutoHashMap(u64, f64).init(allocator);
    defer best.deinit();
    for (shards) |hits| for (hits) |hit| {
        const entry = try best.getOrPut(hit.id);
        if (!entry.found_existing or hit.score > entry.value_ptr.*) entry.value_ptr.* = hit.score;
    };
    var all = std.ArrayList(SearchHit).empty;
    defer all.deinit(allocator);
    var it = best.iterator();
    while (it.next()) |entry| try all.append(allocator, .{ .id = entry.key_ptr.*, .score = entry.value_ptr.* });
    std.mem.sort(SearchHit, all.items, {}, searchHitLess);
    const result = try allocator.alloc(SearchHit, @min(limit, all.items.len));
    @memcpy(result, all.items[0..result.len]);
    return result;
}

fn searchHitLess(_: void, a: SearchHit, b: SearchHit) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.id < b.id;
}
