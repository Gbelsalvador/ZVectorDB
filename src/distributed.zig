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

/// Core of Raft's leader election. The embedding server must persist `term`
/// and `voted_for` before sending a granted vote, and must deliver the returned
/// VoteRequest to every other member. This type deliberately does not perform
/// network IO or persist state itself.
pub const Role = enum { follower, candidate, leader };

pub const VoteRequest = struct {
    term: u64,
    candidate_id: usize,
    last_log_index: u64,
    last_log_term: u64,
};

pub const VoteResponse = struct { term: u64, voter_id: usize, granted: bool };

pub const PersistentState = struct { term: u64 = 0, voted_for: ?usize = null };

/// Storage adapter for the Raft safety-critical state. save_fn must return
/// only after term/vote are durable (including a flush/fsync).
pub const RaftStorage = struct {
    context: *anyopaque,
    load_fn: *const fn (*anyopaque) anyerror!PersistentState,
    save_fn: *const fn (*anyopaque, PersistentState) anyerror!void,
};

/// Atomic file-backed implementation of Raft's term/vote storage. Keep one
/// file per node. Each save writes and syncs a temporary file before rename.
pub const FileRaftStorage = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,

    pub fn adapter(self: *FileRaftStorage) RaftStorage {
        return .{ .context = self, .load_fn = loadCallback, .save_fn = saveCallback };
    }

    fn loadCallback(context: *anyopaque) anyerror!PersistentState {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer self.allocator.free(bytes);
        if (bytes.len != 29 or !std.mem.eql(u8, bytes[0..8], "ZVRAFT01")) return error.InvalidRaftState;
        if (std.mem.readInt(u32, bytes[25..29], .little) != std.hash.Crc32.hash(bytes[0..25])) return error.InvalidRaftState;
        const term = std.mem.readInt(u64, bytes[8..16], .little);
        const has_vote = bytes[16];
        if (has_vote > 1) return error.InvalidRaftState;
        const vote_id = std.mem.readInt(u64, bytes[17..25], .little);
        if (has_vote == 0 and vote_id != 0) return error.InvalidRaftState;
        if (has_vote == 1 and vote_id > std.math.maxInt(usize)) return error.InvalidRaftState;
        return .{ .term = term, .voted_for = if (has_vote == 1) @intCast(vote_id) else null };
    }

    fn saveCallback(context: *anyopaque, state: PersistentState) anyerror!void {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        if (state.voted_for) |id| if (@as(u128, id) > std.math.maxInt(u64)) return error.NodeIdTooLarge;
        const temp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path});
        defer self.allocator.free(temp_path);
        defer std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
        var bytes: [29]u8 = undefined;
        @memcpy(bytes[0..8], "ZVRAFT01");
        std.mem.writeInt(u64, bytes[8..16], state.term, .little);
        bytes[16] = if (state.voted_for == null) 0 else 1;
        std.mem.writeInt(u64, bytes[17..25], if (state.voted_for) |id| @intCast(id) else 0, .little);
        std.mem.writeInt(u32, bytes[25..29], std.hash.Crc32.hash(bytes[0..25]), .little);
        var file = try std.Io.Dir.cwd().createFile(self.io, temp_path, .{});
        var opened = true;
        defer if (opened) file.close(self.io);
        var buffer: [64]u8 = undefined;
        var writer = file.writer(self.io, &buffer);
        try writer.interface.writeAll(&bytes);
        try writer.flush();
        try file.sync(self.io);
        file.close(self.io);
        opened = false;
        try std.Io.Dir.cwd().rename(temp_path, std.Io.Dir.cwd(), self.path, self.io);
    }
};

pub const VoteTransport = struct {
    context: *anyopaque,
    request_vote_fn: *const fn (*anyopaque, usize, VoteRequest) anyerror!VoteResponse,
};

pub const RaftElection = struct {
    allocator: std.mem.Allocator,
    id: usize,
    members: usize,
    votes_seen: []bool,
    storage: ?RaftStorage = null,
    election_timeout_ms: u64,
    role: Role = .follower,
    term: u64 = 0,
    voted_for: ?usize = null,
    leader_id: ?usize = null,
    votes_received: usize = 0,
    last_log_index: u64 = 0,
    last_log_term: u64 = 0,
    last_contact_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, id: usize, members: usize, election_timeout_ms: u64) !RaftElection {
        if (members == 0 or id >= members) return error.InvalidMembership;
        if (election_timeout_ms == 0) return error.InvalidTimeout;
        const votes_seen = try allocator.alloc(bool, members);
        @memset(votes_seen, false);
        return .{ .allocator = allocator, .id = id, .members = members, .votes_seen = votes_seen, .election_timeout_ms = election_timeout_ms };
    }

    pub fn deinit(self: *RaftElection) void {
        self.allocator.free(self.votes_seen);
    }

    /// Construct from durable state. Use this initializer in a multi-process
    /// deployment; `init` is only suitable for simulations and volatile use.
    pub fn initWithStorage(allocator: std.mem.Allocator, id: usize, members: usize, election_timeout_ms: u64, storage: RaftStorage) !RaftElection {
        var self = try init(allocator, id, members, election_timeout_ms);
        errdefer self.deinit();
        const persisted = try storage.load_fn(storage.context);
        if (persisted.voted_for != null and persisted.voted_for.? >= members) return error.InvalidPersistentVote;
        self.term = persisted.term;
        self.voted_for = persisted.voted_for;
        self.storage = storage;
        return self;
    }

    fn persist(self: *RaftElection, term: u64, voted_for: ?usize) !void {
        if (self.storage) |storage| try storage.save_fn(storage.context, .{ .term = term, .voted_for = voted_for });
    }

    /// Start a campaign when the election deadline expires. The caller sends
    /// the request to peers and feeds their responses to `receiveVoteResponse`.
    pub fn tick(self: *RaftElection, now_ms: u64) !?VoteRequest {
        if (self.role == .leader or now_ms < self.last_contact_ms or
            now_ms - self.last_contact_ms < self.election_timeout_ms) return null;
        if (self.term == std.math.maxInt(u64)) return error.TermExhausted;
        const next_term = self.term + 1;
        try self.persist(next_term, self.id);
        self.term = next_term;
        self.role = .candidate;
        self.voted_for = self.id;
        self.leader_id = null;
        @memset(self.votes_seen, false);
        self.votes_seen[self.id] = true;
        self.votes_received = 1;
        self.last_contact_ms = now_ms;
        const request = VoteRequest{
            .term = self.term,
            .candidate_id = self.id,
            .last_log_index = self.last_log_index,
            .last_log_term = self.last_log_term,
        };
        if (hasQuorum(self.votes_received, self.members)) {
            self.role = .leader;
            self.leader_id = self.id;
        }
        return request;
    }

    /// Grant at most one vote per term, and only to a candidate whose log is
    /// at least as up to date as this node's log, as Raft requires.
    pub fn receiveVoteRequest(self: *RaftElection, request: VoteRequest, now_ms: u64) !VoteResponse {
        if (request.term > self.term) {
            try self.persist(request.term, null);
            self.becomeFollower(request.term);
        }
        var granted = false;
        if (request.term == self.term and request.candidate_id < self.members and
            (self.voted_for == null or self.voted_for.? == request.candidate_id))
        {
            const up_to_date = request.last_log_term > self.last_log_term or
                (request.last_log_term == self.last_log_term and request.last_log_index >= self.last_log_index);
            if (up_to_date) {
                try self.persist(self.term, request.candidate_id);
                self.voted_for = request.candidate_id;
                self.last_contact_ms = now_ms;
                self.leader_id = null;
                granted = true;
            }
        }
        return .{ .term = self.term, .voter_id = self.id, .granted = granted };
    }

    /// Count each peer once. A higher term immediately demotes this node;
    /// becoming leader requires a strict majority of the configured members.
    pub fn receiveVoteResponse(self: *RaftElection, response: VoteResponse) !void {
        if (response.term > self.term) {
            try self.persist(response.term, null);
            self.becomeFollower(response.term);
            return;
        }
        if (self.role != .candidate or response.term != self.term or
            !response.granted or response.voter_id >= self.members or response.voter_id == self.id)
            return;
        if (self.votes_seen[response.voter_id]) return;
        self.votes_seen[response.voter_id] = true;
        self.votes_received += 1;
        if (hasQuorum(self.votes_received, self.members)) {
            self.role = .leader;
            self.leader_id = self.id;
        }
    }

    /// Accept a leader's AppendEntries/heartbeat term. Log replication and
    /// consistency checks are handled by the embedding server.
    pub fn receiveLeaderContact(self: *RaftElection, term: u64, leader_id: usize, now_ms: u64) !bool {
        if (term < self.term or leader_id >= self.members) return false;
        if (term == self.term and self.leader_id != null and self.leader_id.? != leader_id) return false;
        if (term == self.term and self.role == .leader and leader_id != self.id) return false;
        if (term > self.term) {
            try self.persist(term, null);
            self.becomeFollower(term);
        }
        self.role = .follower;
        self.leader_id = leader_id;
        self.last_contact_ms = now_ms;
        return true;
    }

    /// Start an election and synchronously solicit each peer. The supplied
    /// transport can be implemented by TCP, HTTP, or an in-process test bus.
    /// Production transports should apply deadlines and retry policy.
    pub fn campaign(self: *RaftElection, now_ms: u64, transport: VoteTransport) !bool {
        const request = (try self.tick(now_ms)) orelse return self.role == .leader;
        for (0..self.members) |peer| {
            if (peer == self.id or self.role != .candidate) continue;
            const response = try transport.request_vote_fn(transport.context, peer, request);
            try self.receiveVoteResponse(response);
        }
        return self.role == .leader;
    }

    fn becomeFollower(self: *RaftElection, term: u64) void {
        self.term = term;
        self.role = .follower;
        self.voted_for = null;
        self.leader_id = null;
        self.votes_received = 0;
        @memset(self.votes_seen, false);
    }
};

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
