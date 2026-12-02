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

pub const PersistentState = struct { term: u64 = 0, voted_for: ?usize = null, commit_index: u64 = 0 };

pub const LogEntry = struct { term: u64, index: u64, payload: []const u8 };
pub const SnapshotCommand = struct { collection: []const u8, snapshot: []const u8, rollback_snapshot: []const u8 };

pub fn encodeSnapshotCommand(allocator: std.mem.Allocator, collection: []const u8, snapshot: []const u8, rollback_snapshot: []const u8) ![]u8 {
    if (@as(u128, collection.len) > std.math.maxInt(u32)) return error.CollectionNameTooLong;
    const output = try allocator.alloc(u8, 12 + collection.len + rollback_snapshot.len + snapshot.len);
    std.mem.writeInt(u32, output[0..4], @intCast(collection.len), .little);
    std.mem.writeInt(u64, output[4..12], @intCast(rollback_snapshot.len), .little);
    @memcpy(output[12 .. 12 + collection.len], collection);
    @memcpy(output[12 + collection.len ..][0..rollback_snapshot.len], rollback_snapshot);
    @memcpy(output[12 + collection.len + rollback_snapshot.len ..], snapshot);
    return output;
}

pub fn decodeSnapshotCommand(payload: []const u8) !SnapshotCommand {
    if (payload.len < 12) return error.InvalidRaftCommand;
    const name_size = std.mem.readInt(u32, payload[0..4], .little);
    const rollback_size = std.mem.readInt(u64, payload[4..12], .little);
    const name_len = std.math.cast(usize, name_size) orelse return error.InvalidRaftCommand;
    const rollback_len = std.math.cast(usize, rollback_size) orelse return error.InvalidRaftCommand;
    if (name_len == 0 or name_len > payload.len - 12 or rollback_len > payload.len - 12 - name_len) return error.InvalidRaftCommand;
    const previous_start = 12 + name_len;
    const snapshot_start = previous_start + rollback_len;
    return .{ .collection = payload[12 .. 12 + name_len], .rollback_snapshot = payload[previous_start..snapshot_start], .snapshot = payload[snapshot_start..] };
}
pub const AppendEntriesRequest = struct {
    term: u64,
    leader_id: usize,
    prev_log_index: u64,
    prev_log_term: u64,
    entries: []const LogEntry,
    leader_commit: u64,
};
pub const AppendEntriesResponse = struct { term: u64, follower_id: usize, success: bool, match_index: u64 };

/// Storage adapter for the Raft safety-critical state. save_fn must return
/// only after term/vote are durable (including a flush/fsync).
pub const RaftStorage = struct {
    context: *anyopaque,
    load_fn: *const fn (*anyopaque) anyerror!PersistentState,
    save_fn: *const fn (*anyopaque, PersistentState) anyerror!void,
    load_log_fn: *const fn (*anyopaque, std.mem.Allocator) anyerror![]LogEntry,
    save_log_fn: *const fn (*anyopaque, []const LogEntry) anyerror!void,
};

/// Atomic file-backed implementation of Raft's term/vote storage. Keep one
/// file per node. Each save writes and syncs a temporary file before rename.
pub const FileRaftStorage = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,

    pub fn adapter(self: *FileRaftStorage) RaftStorage {
        return .{ .context = self, .load_fn = loadCallback, .save_fn = saveCallback, .load_log_fn = loadLogCallback, .save_log_fn = saveLogCallback };
    }

    fn loadCallback(context: *anyopaque) anyerror!PersistentState {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer self.allocator.free(bytes);
        const previous_format = bytes.len == 29 and std.mem.eql(u8, bytes[0..8], "ZVRAFT01");
        const current_format = bytes.len == 37 and std.mem.eql(u8, bytes[0..8], "ZVRAFT02");
        if (!previous_format and !current_format) return error.InvalidRaftState;
        if (previous_format and std.mem.readInt(u32, bytes[25..29], .little) != std.hash.Crc32.hash(bytes[0..25])) return error.InvalidRaftState;
        if (current_format and std.mem.readInt(u32, bytes[33..37], .little) != std.hash.Crc32.hash(bytes[0..33])) return error.InvalidRaftState;
        const term = std.mem.readInt(u64, bytes[8..16], .little);
        const has_vote = bytes[16];
        if (has_vote > 1) return error.InvalidRaftState;
        const vote_id = std.mem.readInt(u64, bytes[17..25], .little);
        if (has_vote == 0 and vote_id != 0) return error.InvalidRaftState;
        if (has_vote == 1 and std.math.cast(usize, vote_id) == null) return error.InvalidRaftState;
        return .{ .term = term, .voted_for = if (has_vote == 1) @intCast(vote_id) else null, .commit_index = if (current_format) std.mem.readInt(u64, bytes[25..33], .little) else 0 };
    }

    fn saveCallback(context: *anyopaque, state: PersistentState) anyerror!void {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        if (state.voted_for) |id| if (@as(u128, id) > std.math.maxInt(u64)) return error.NodeIdTooLarge;
        const temp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path});
        defer self.allocator.free(temp_path);
        defer std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
        var bytes: [37]u8 = undefined;
        @memcpy(bytes[0..8], "ZVRAFT02");
        std.mem.writeInt(u64, bytes[8..16], state.term, .little);
        bytes[16] = if (state.voted_for == null) 0 else 1;
        std.mem.writeInt(u64, bytes[17..25], if (state.voted_for) |id| @intCast(id) else 0, .little);
        std.mem.writeInt(u64, bytes[25..33], state.commit_index, .little);
        std.mem.writeInt(u32, bytes[33..37], std.hash.Crc32.hash(bytes[0..33]), .little);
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

    fn loadLogCallback(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]LogEntry {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        const path = try std.fmt.allocPrint(allocator, "{s}.log", .{self.path});
        defer allocator.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return try allocator.alloc(LogEntry, 0),
            else => return err,
        };
        defer allocator.free(data);
        if (data.len < 16 or !std.mem.eql(u8, data[0..8], "ZVRLOG02")) return error.InvalidRaftLog;
        const content = data[0 .. data.len - 4];
        if (std.mem.readInt(u32, data[data.len - 4 ..][0..4], .little) != std.hash.Crc32.hash(content)) return error.InvalidRaftLog;
        const count = std.mem.readInt(u32, content[8..12], .little);
        if (@as(usize, @intCast(count)) > (content.len - 12) / 20) return error.InvalidRaftLog;
        var entries = try allocator.alloc(LogEntry, @intCast(count));
        var initialized: usize = 0;
        errdefer {
            for (entries[0..initialized]) |entry| allocator.free(entry.payload);
            allocator.free(entries);
        }
        var offset: usize = 12;
        for (entries, 0..) |*entry, i| {
            if (content.len -| offset < 20) return error.InvalidRaftLog;
            const term = std.mem.readInt(u64, content[offset..][0..8], .little);
            const index = std.mem.readInt(u64, content[offset + 8 ..][0..8], .little);
            const size = std.mem.readInt(u32, content[offset + 16 ..][0..4], .little);
            offset += 20;
            const payload_size: usize = @intCast(size);
            if (payload_size > content.len - offset or index != @as(u64, @intCast(i + 1))) return error.InvalidRaftLog;
            entry.* = .{ .term = term, .index = index, .payload = try allocator.dupe(u8, content[offset .. offset + payload_size]) };
            initialized += 1;
            offset += payload_size;
        }
        if (offset != content.len) return error.InvalidRaftLog;
        return entries;
    }

    fn saveLogCallback(context: *anyopaque, entries: []const LogEntry) anyerror!void {
        const self: *FileRaftStorage = @ptrCast(@alignCast(context));
        if (@as(u128, entries.len) > std.math.maxInt(u32)) return error.RaftLogTooLarge;
        const path = try std.fmt.allocPrint(self.allocator, "{s}.log", .{self.path});
        defer self.allocator.free(path);
        const temp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path});
        defer self.allocator.free(temp_path);
        defer std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};
        var encoded = std.ArrayList(u8).empty;
        defer encoded.deinit(self.allocator);
        try encoded.appendSlice(self.allocator, "ZVRLOG02");
        var count_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_bytes, @intCast(entries.len), .little);
        try encoded.appendSlice(self.allocator, &count_bytes);
        for (entries) |entry| {
            if (@as(u128, entry.payload.len) > std.math.maxInt(u32)) return error.RaftEntryTooLarge;
            var header: [20]u8 = undefined;
            std.mem.writeInt(u64, header[0..8], entry.term, .little);
            std.mem.writeInt(u64, header[8..16], entry.index, .little);
            std.mem.writeInt(u32, header[16..20], @intCast(entry.payload.len), .little);
            try encoded.appendSlice(self.allocator, &header);
            try encoded.appendSlice(self.allocator, entry.payload);
        }
        var checksum_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &checksum_bytes, std.hash.Crc32.hash(encoded.items), .little);
        try encoded.appendSlice(self.allocator, &checksum_bytes);
        var file = try std.Io.Dir.cwd().createFile(self.io, temp_path, .{});
        var opened = true;
        defer if (opened) file.close(self.io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(self.io, &buffer);
        try writer.interface.writeAll(encoded.items);
        try writer.flush();
        try file.sync(self.io);
        file.close(self.io);
        opened = false;
        try std.Io.Dir.cwd().rename(temp_path, std.Io.Dir.cwd(), path, self.io);
    }
};

pub const VoteTransport = struct {
    context: *anyopaque,
    request_vote_fn: *const fn (*anyopaque, usize, VoteRequest) anyerror!VoteResponse,
};

pub const AppendTransport = struct {
    context: *anyopaque,
    append_entries_fn: *const fn (*anyopaque, usize, AppendEntriesRequest) anyerror!AppendEntriesResponse,
};

pub const RaftElection = struct {
    allocator: std.mem.Allocator,
    id: usize,
    members: usize,
    votes_seen: []bool,
    log: std.ArrayList(LogEntry) = .empty,
    commit_index: u64 = 0,
    next_index: []u64,
    match_index: []u64,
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
        errdefer allocator.free(votes_seen);
        const next_index = try allocator.alloc(u64, members);
        @memset(next_index, 1);
        errdefer allocator.free(next_index);
        const match_index = try allocator.alloc(u64, members);
        @memset(match_index, 0);
        return .{ .allocator = allocator, .id = id, .members = members, .votes_seen = votes_seen, .next_index = next_index, .match_index = match_index, .election_timeout_ms = election_timeout_ms };
    }

    pub fn deinit(self: *RaftElection) void {
        self.allocator.free(self.votes_seen);
        self.allocator.free(self.next_index);
        self.allocator.free(self.match_index);
        for (self.log.items) |entry| self.allocator.free(entry.payload);
        self.log.deinit(self.allocator);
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
        const restored_log = try storage.load_log_fn(storage.context, allocator);
        errdefer {
            for (restored_log) |entry| allocator.free(entry.payload);
            allocator.free(restored_log);
        }
        if (persisted.commit_index > @as(u64, @intCast(restored_log.len))) return error.InvalidRaftCommitIndex;
        try self.log.appendSlice(allocator, restored_log);
        self.commit_index = persisted.commit_index;
        allocator.free(restored_log);
        return self;
    }

    fn persist(self: *RaftElection, term: u64, voted_for: ?usize) !void {
        if (self.storage) |storage| try storage.save_fn(storage.context, .{ .term = term, .voted_for = voted_for, .commit_index = self.commit_index });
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
            .last_log_index = self.lastLogIndex(),
            .last_log_term = self.lastLogTerm(),
        };
        if (hasQuorum(self.votes_received, self.members)) {
            self.role = .leader;
            self.leader_id = self.id;
            self.match_index[self.id] = self.lastLogIndex();
            @memset(self.next_index, self.lastLogIndex() +| 1);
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
            const local_last_term = self.lastLogTerm();
            const local_last_index = self.lastLogIndex();
            const up_to_date = request.last_log_term > local_last_term or
                (request.last_log_term == local_last_term and request.last_log_index >= local_last_index);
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
            self.match_index[self.id] = self.lastLogIndex();
            @memset(self.next_index, self.lastLogIndex() +| 1);
        }
    }

    pub fn lastLogIndex(self: *const RaftElection) u64 {
        return if (self.log.items.len == 0) self.last_log_index else self.log.items[self.log.items.len - 1].index;
    }

    pub fn lastLogTerm(self: *const RaftElection) u64 {
        return if (self.log.items.len == 0) self.last_log_term else self.log.items[self.log.items.len - 1].term;
    }

    pub fn appendLocal(self: *RaftElection, payload: []const u8) !LogEntry {
        if (self.role != .leader) return error.NotLeader;
        if (self.lastLogIndex() == std.math.maxInt(u64)) return error.LogIndexExhausted;
        const owned = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(owned);
        const entry = LogEntry{ .term = self.term, .index = self.lastLogIndex() + 1, .payload = owned };
        try self.log.append(self.allocator, entry);
        if (self.storage) |storage| storage.save_log_fn(storage.context, self.log.items) catch |err| {
            _ = self.log.pop();
            return err;
        };
        self.match_index[self.id] = entry.index;
        return entry;
    }

    pub fn appendRequest(self: *RaftElection, next: u64) AppendEntriesRequest {
        const bounded = @min(@max(next, 1), self.lastLogIndex() +| 1);
        const prev_index = bounded - 1;
        const prev_term = if (prev_index == 0) 0 else self.log.items[@intCast(prev_index - 1)].term;
        return .{
            .term = self.term,
            .leader_id = self.id,
            .prev_log_index = prev_index,
            .prev_log_term = prev_term,
            .entries = self.log.items[@intCast(prev_index)..],
            .leader_commit = self.commit_index,
        };
    }

    pub fn appendRequestDup(self: *RaftElection, allocator: std.mem.Allocator, next: u64) !AppendEntriesRequest {
        var request = self.appendRequest(next);
        const copied = try allocator.alloc(LogEntry, request.entries.len);
        var initialized: usize = 0;
        errdefer {
            for (copied[0..initialized]) |entry| allocator.free(entry.payload);
            allocator.free(copied);
        }
        for (request.entries, 0..) |entry, i| {
            copied[i] = .{ .term = entry.term, .index = entry.index, .payload = try allocator.dupe(u8, entry.payload) };
            initialized += 1;
        }
        request.entries = copied;
        return request;
    }

    pub fn freeAppendRequest(allocator: std.mem.Allocator, request: AppendEntriesRequest) void {
        for (request.entries) |entry| allocator.free(entry.payload);
        allocator.free(request.entries);
    }

    pub fn receiveAppendEntries(self: *RaftElection, request: AppendEntriesRequest, now_ms: u64) !AppendEntriesResponse {
        if (request.term < self.term or request.leader_id >= self.members)
            return .{ .term = self.term, .follower_id = self.id, .success = false, .match_index = self.lastLogIndex() };
        if (request.term > self.term) {
            try self.persist(request.term, null);
            self.becomeFollower(request.term);
        }
        if (self.leader_id != null and self.leader_id.? != request.leader_id)
            return .{ .term = self.term, .follower_id = self.id, .success = false, .match_index = self.lastLogIndex() };
        self.role = .follower;
        self.leader_id = request.leader_id;
        self.last_contact_ms = now_ms;
        if (request.prev_log_index > self.lastLogIndex())
            return .{ .term = self.term, .follower_id = self.id, .success = false, .match_index = self.lastLogIndex() };
        if (request.prev_log_index != 0 and self.log.items[@intCast(request.prev_log_index - 1)].term != request.prev_log_term)
            return .{ .term = self.term, .follower_id = self.id, .success = false, .match_index = request.prev_log_index - 1 };
        for (request.entries, 0..) |entry, offset| {
            const expected_index = request.prev_log_index + @as(u64, @intCast(offset)) + 1;
            if (entry.index != expected_index or entry.term > request.term) return error.InvalidAppendEntries;
            if (entry.index <= self.lastLogIndex()) {
                const existing = self.log.items[@intCast(entry.index - 1)];
                if (existing.term == entry.term) continue;
                if (entry.index <= self.commit_index) return error.CommittedLogConflict;
                while (@as(u64, @intCast(self.log.items.len)) >= entry.index) self.allocator.free(self.log.pop().?.payload);
            }
            const owned = try self.allocator.dupe(u8, entry.payload);
            self.log.append(self.allocator, .{ .term = entry.term, .index = entry.index, .payload = owned }) catch |err| {
                self.allocator.free(owned);
                return err;
            };
        }
        if (request.entries.len != 0) if (self.storage) |storage| try storage.save_log_fn(storage.context, self.log.items);
        return .{ .term = self.term, .follower_id = self.id, .success = true, .match_index = self.lastLogIndex() };
    }

    pub fn commitThrough(self: *RaftElection, index: u64) !void {
        if (index > self.lastLogIndex()) return error.CommitBeyondLog;
        if (index <= self.commit_index) return;
        const previous = self.commit_index;
        self.commit_index = index;
        self.persist(self.term, self.voted_for) catch |err| {
            self.commit_index = previous;
            return err;
        };
    }

    pub fn entriesBetween(self: *const RaftElection, first: u64, end_exclusive: u64) []const LogEntry {
        const start = @min(first, self.lastLogIndex() +| 1);
        const end = @min(end_exclusive, self.lastLogIndex() +| 1);
        if (start >= end) return &.{};
        return self.log.items[@intCast(start - 1)..@intCast(end - 1)];
    }

    pub fn receiveAppendEntriesResponse(self: *RaftElection, peer_id: usize, response: AppendEntriesResponse) !void {
        if (response.term > self.term) {
            try self.persist(response.term, null);
            self.becomeFollower(response.term);
            return;
        }
        if (self.role != .leader or response.term != self.term or peer_id >= self.members or peer_id == self.id or response.follower_id != peer_id) return;
        if (response.success) {
            self.match_index[peer_id] = @max(self.match_index[peer_id], response.match_index);
            self.next_index[peer_id] = self.match_index[peer_id] +| 1;
            var candidate = self.lastLogIndex();
            while (candidate > self.commit_index) : (candidate -= 1) {
                const index: usize = @intCast(candidate - 1);
                if (self.log.items[index].term != self.term) continue;
                var replicated: usize = 1;
                for (self.match_index, 0..) |match, member| if (member != self.id and match >= candidate) { replicated += 1; };
                if (hasQuorum(replicated, self.members)) {
                    try self.commitThrough(candidate);
                    break;
                }
            }
        } else {
            if (self.next_index[peer_id] > 1) self.next_index[peer_id] -= 1;
        }
    }

    pub fn replicateToPeer(self: *RaftElection, peer_id: usize, transport: AppendTransport) !void {
        if (self.role != .leader or peer_id >= self.members or peer_id == self.id) return error.InvalidRaftPeer;
        const request = self.appendRequest(self.next_index[peer_id]);
        const response = try transport.append_entries_fn(transport.context, peer_id, request);
        try self.receiveAppendEntriesResponse(peer_id, response);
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
