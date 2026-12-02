const std = @import("std");
const Manager = @import("collection_manager.zig").Manager;
const router = @import("router.zig");
const Mutex = @import("../concurrency.zig").Mutex;
const raft_http = @import("raft_http.zig");
const Distributed = @import("../distributed.zig");

const max_header_bytes = 16 * 1024;
const max_body_bytes = 64 * 1024 * 1024;
pub const worker_count = 100;
const max_requests_per_minute = 1200;

const RateLimiter = struct {
    mutex: Mutex = .{},
    window_start: ?@TypeOf(std.Io.Clock.awake.now(@as(std.Io, undefined))) = null,
    count: usize = 0,

    fn allow(self: *RateLimiter, io: std.Io) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.window_start) |start| {
            const elapsed = start.untilNow(io, .awake).nanoseconds;
            if (elapsed >= 60_000_000_000) {
                self.window_start = std.Io.Clock.awake.now(io);
                self.count = 0;
            }
        } else {
            self.window_start = std.Io.Clock.awake.now(io);
        }
        if (self.count >= max_requests_per_minute) return false;
        self.count += 1;
        return true;
    }
};

pub const ConnectionCounters = struct { accepted: u64 = 0, active: u64 = 0, completed: u64 = 0, failed: u64 = 0 };
const Job = struct { stream: std.Io.net.Stream };

const ThreadPool = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    manager: *Manager,
    rate_limiter: RateLimiter = .{},
    mutex: std.Io.Mutex = .init,
    available: std.Io.Condition = .init,
    jobs: std.ArrayList(Job) = .empty,
    accepted: u64 = 0,
    active: u64 = 0,
    completed: u64 = 0,
    failed: u64 = 0,

    fn start(self: *ThreadPool) !void {
        for (0..worker_count) |_| {
            const thread = try std.Thread.spawn(.{}, worker, .{self});
            thread.detach();
        }
    }

    fn enqueue(self: *ThreadPool, stream: std.Io.net.Stream) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.jobs.append(self.allocator, .{ .stream = stream });
        _ = @atomicRmw(u64, &self.accepted, .Add, 1, .monotonic);
        self.available.signal(self.io);
    }

    fn worker(self: *ThreadPool) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.jobs.items.len == 0) self.available.waitUncancelable(self.io, &self.mutex);
            const job = self.jobs.orderedRemove(0);
            _ = @atomicRmw(u64, &self.active, .Add, 1, .monotonic);
            self.mutex.unlock(self.io);

            handleConnection(self.io, self.allocator, self.manager, &self.rate_limiter, job.stream) catch |err| {
                _ = @atomicRmw(u64, &self.failed, .Add, 1, .monotonic);
                std.log.warn("HTTP request ignored: {s}", .{@errorName(err)});
                _ = @atomicRmw(u64, &self.active, .Sub, 1, .monotonic);
                continue;
            };
            _ = @atomicRmw(u64, &self.completed, .Add, 1, .monotonic);
            _ = @atomicRmw(u64, &self.active, .Sub, 1, .monotonic);
        }
    }

    fn counters(self: *const ThreadPool) ConnectionCounters {
        return .{
            .accepted = @atomicLoad(u64, &self.accepted, .monotonic),
            .active = @atomicLoad(u64, &self.active, .monotonic),
            .completed = @atomicLoad(u64, &self.completed, .monotonic),
            .failed = @atomicLoad(u64, &self.failed, .monotonic),
        };
    }
};

var active_pool_address: usize = 0;

pub fn connectionCounters() ConnectionCounters {
    const address = @atomicLoad(usize, &active_pool_address, .acquire);
    if (address == 0) return .{};
    const pool: *ThreadPool = @ptrFromInt(address);
    return pool.counters();
}

pub fn serve(io: std.Io, allocator: std.mem.Allocator, manager: *Manager, bind_address: []const u8, port: u16) !void {
    const address = std.Io.net.IpAddress.parse(bind_address, port) catch return error.InvalidAddress;
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const pool = try allocator.create(ThreadPool);
    pool.* = .{ .io = io, .allocator = allocator, .manager = manager };
    try pool.start();
    if (manager.raft != null) {
        const election_thread = try std.Thread.spawn(.{}, raftElectionLoop, .{ allocator, io, manager });
        election_thread.detach();
    }
    @atomicStore(usize, &active_pool_address, @intFromPtr(pool), .release);
    std.debug.print("API v1 en écoute sur http://{s}:{d}/api/v1\n", .{ bind_address, port });
    while (true) {
        const stream = try server.accept(io);
        pool.enqueue(stream) catch |err| {
            stream.close(io);
            std.log.warn("HTTP request could not be queued: {s}", .{@errorName(err)});
            continue;
        };
    }
}

fn raftElectionLoop(allocator: std.mem.Allocator, io: std.Io, manager: *Manager) void {
    var now_ms: u64 = 0;
    while (true) {
        std.Thread.sleep(50 * std.time.ns_per_ms);
        now_ms +|= 50;
        @atomicStore(u64, &manager.raft_now_ms, now_ms, .monotonic);
        manager.raft_mutex.lock();
        const raft = manager.raft orelse {
            manager.raft_mutex.unlock();
            return;
        };
        const request = raft.tick(now_ms) catch |err| {
            manager.raft_mutex.unlock();
            std.log.err("Raft election timer failed: {s}", .{@errorName(err)});
            continue;
        };
        const is_leader = raft.role == .leader;
        const current_term = raft.term;
        const local_id = raft.id;
        const heartbeat_due = is_leader and now_ms -| manager.raft_last_heartbeat_ms >= 200;
        if (heartbeat_due) manager.raft_last_heartbeat_ms = now_ms;
        manager.raft_mutex.unlock();
        if (heartbeat_due) {
            var heartbeat_context = raft_http.Context{ .allocator = allocator, .io = io, .peers = manager.configuredSearchPeers(), .token = manager.cluster_token };
            var acknowledgements: usize = 1;
            const append_transport = raft_http.appendTransport(&heartbeat_context);
            for (0..raft.members) |peer| {
                if (peer == local_id) continue;
                manager.raft_mutex.lock();
                const append_request = raft.appendRequestDup(allocator, raft.next_index[peer]) catch |err| {
                    manager.raft_mutex.unlock();
                    std.log.err("Could not copy Raft log for peer {d}: {s}", .{ peer, @errorName(err) });
                    continue;
                };
                manager.raft_mutex.unlock();
                const append_response = append_transport.append_entries_fn(append_transport.context, peer, append_request) catch |err| {
                    Distributed.freeAppendRequest(allocator, append_request);
                    std.log.warn("Raft AppendEntries to peer {d} failed: {s}", .{ peer, @errorName(err) });
                    continue;
                };
                Distributed.freeAppendRequest(allocator, append_request);
                manager.raft_mutex.lock();
                raft.receiveAppendEntriesResponse(peer, append_response) catch |err| std.log.err("Raft commit persistence failed: {s}", .{@errorName(err)});
                manager.raft_mutex.unlock();
                manager.write_mutex.lock();
                manager.raft_mutex.lock();
                manager.applyRaftCommitted(io) catch |err| std.log.err("Could not apply committed Raft entries: {s}", .{@errorName(err)});
                manager.raft_mutex.unlock();
                manager.write_mutex.unlock();
                if (append_response.success and append_response.term == current_term) acknowledgements += 1;
            }
            if (@import("../distributed.zig").hasQuorum(acknowledgements, raft.members)) {
                manager.raft_mutex.lock();
                if (raft.role == .leader and raft.term == current_term) manager.raft_last_quorum_ms = now_ms;
                manager.raft_mutex.unlock();
            }
        }
        if (request) |vote_request| {
            if (is_leader) continue;
            var context = raft_http.Context{ .allocator = allocator, .io = io, .peers = manager.configuredSearchPeers(), .token = manager.cluster_token };
            const vote_transport = raft_http.transport(&context);
            for (0..raft.members) |peer| {
                if (peer == raft.id) continue;
                const vote_response = vote_transport.request_vote_fn(vote_transport.context, peer, vote_request) catch |err| {
                    std.log.warn("Raft vote request to peer {d} failed: {s}", .{ peer, @errorName(err) });
                    continue;
                };
                if (vote_response.voter_id != peer) continue;
                manager.raft_mutex.lock();
                raft.receiveVoteResponse(vote_response) catch |err| std.log.err("Raft vote persistence failed: {s}", .{@errorName(err)});
                manager.raft_mutex.unlock();
            }
        }
    }
}

fn handleConnection(io: std.Io, allocator: std.mem.Allocator, manager: *Manager, limiter: *RateLimiter, stream: std.Io.net.Stream) !void {
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var headers: std.Io.Writer.Allocating = .init(allocator);
    defer headers.deinit();
    var header_bytes: usize = 0;
    var content_length: usize = 0;
    var first_line = true;
    while (true) {
        // takeDelimiterExclusive leaves the newline unread; consume it here
        // so the next iteration advances to the next header.
        const maybe_line = try reader.interface.takeDelimiter('\n');
        const line = maybe_line orelse return error.InvalidRequest;
        header_bytes += line.len + 1;
        if (header_bytes > max_header_bytes) return error.HeadersTooLarge;
        if (first_line) {
            try headers.writer.writeAll(line);
            first_line = false;
        } else if (line.len == 0 or std.mem.eql(u8, line, "\r")) {
            break;
        } else if (line.len >= "Content-Length:".len and std.ascii.eqlIgnoreCase(line[0.."Content-Length:".len], "Content-Length:")) {
            const raw = std.mem.trim(u8, line["Content-Length:".len..], " \r\t");
            content_length = try std.fmt.parseInt(usize, raw, 10);
        }
        try headers.writer.writeAll("\n");
    }
    if (manager.cluster_token) |token| {
        if (!hasBearerToken(headers.written(), token)) {
            const unauthorized = try allocator.dupe(u8, "{\"error\":\"unauthorized\"}");
            defer allocator.free(unauthorized);
            try writeResponse(io, allocator, stream, .{ .status = 401, .body = unauthorized });
            return;
        }
    }
    if (content_length > max_body_bytes) return error.BodyTooLarge;
    if (!limiter.allow(io)) {
        const too_many = try allocator.dupe(u8, "{\"error\":\"rate_limit_exceeded\"}");
        defer allocator.free(too_many);
        try writeResponse(io, allocator, stream, .{ .status = 429, .body = too_many });
        return;
    }
    const request_line = headers.written();
    const line_end = std.mem.indexOfScalar(u8, request_line, '\n') orelse return error.InvalidRequest;
    var parts = std.mem.tokenizeScalar(u8, request_line[0..line_end], ' ');
    const method = parts.next() orelse return error.InvalidRequest;
    const path = parts.next() orelse return error.InvalidRequest;
    const body = try allocator.alloc(u8, content_length);
    defer allocator.free(body);
    if (content_length != 0) try reader.interface.readSliceAll(body);
    const result = try router.route(allocator, manager, io, .{ .method = method, .path = path, .body = body, .internal_peer = hasHeaderValue(headers.written(), "X-ZvectorDB-Internal:", "peer") });
    defer allocator.free(result.body);
    try writeResponse(io, allocator, stream, result);
}

fn hasBearerToken(header_bytes: []const u8, token: []const u8) bool {
    var lines = std.mem.splitScalar(u8, header_bytes, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len < "Authorization:".len or !std.ascii.eqlIgnoreCase(line[0.."Authorization:".len], "Authorization:")) continue;
        const value = std.mem.trim(u8, line["Authorization:".len..], " \r\t");
        const prefix = "Bearer ";
        if (!std.mem.startsWith(u8, value, prefix)) return false;
        return std.mem.eql(u8, value[prefix.len..], token);
    }
    return false;
}

fn hasHeaderValue(header_bytes: []const u8, name: []const u8, expected: []const u8) bool {
    var lines = std.mem.splitScalar(u8, header_bytes, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len < name.len or !std.ascii.eqlIgnoreCase(line[0..name.len], name)) continue;
        return std.mem.eql(u8, std.mem.trim(u8, line[name.len..], " \r\t"), expected);
    }
    return false;
}

fn writeResponse(io: std.Io, allocator: std.mem.Allocator, stream: std.Io.net.Stream, result: router.Response) !void {
    const reason: []const u8 = switch (result.status) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        503 => "Service Unavailable",
        404 => "Not Found",
        405 => "Method Not Allowed",
        429 => "Too Many Requests",
        else => "Internal Server Error",
    };
    const header = try std.fmt.allocPrint(allocator, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ result.status, reason, result.body.len });
    defer allocator.free(header);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(header);
    try writer.interface.writeAll(result.body);
    try writer.interface.flush();
}
