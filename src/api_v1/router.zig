const std = @import("std");
const Engine = @import("../engine.zig").Engine;
const Manager = @import("collection_manager.zig").Manager;
const collections = @import("collections.zig");
const documents = @import("documents.zig");
const search = @import("search.zig");
const json = @import("json.zig");
const distributed = @import("../distributed.zig");

pub const Request = struct { method: []const u8, path: []const u8, body: []const u8 = "", internal_peer: bool = false };
pub const Response = struct { status: u16, body: []u8 };

pub fn route(allocator: std.mem.Allocator, manager: *Manager, io: std.Io, request: Request) !Response {
    if (std.mem.eql(u8, request.path, "/api/v1/internal/raft/vote")) {
        if (!request.internal_peer or !std.mem.eql(u8, request.method, "POST")) return response(allocator, 404, "{\"error\":\"not_found\"}");
        const raft = manager.raft orelse return response(allocator, 503, "{\"error\":\"raft_disabled\"}");
        var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        const obj = parsed.value.object;
        const term = obj.get("term") orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        const candidate = obj.get("candidate_id") orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        const last_index = obj.get("last_log_index") orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        const last_term = obj.get("last_log_term") orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        if (term != .integer or candidate != .integer or last_index != .integer or last_term != .integer or term.integer < 0 or candidate.integer < 0 or last_index.integer < 0 or last_term.integer < 0)
            return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}");
        const vote_request = distributed.VoteRequest{
            .term = std.math.cast(u64, term.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}"),
            .candidate_id = std.math.cast(usize, candidate.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}"),
            .last_log_index = std.math.cast(u64, last_index.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}"),
            .last_log_term = std.math.cast(u64, last_term.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_vote_request\"}"),
        };
        manager.raft_mutex.lock();
        defer manager.raft_mutex.unlock();
        const now_ms = @atomicLoad(u64, &manager.raft_now_ms, .monotonic);
        const result = raft.receiveVoteRequest(vote_request, now_ms) catch return response(allocator, 503, "{\"error\":\"raft_storage_failure\"}");
        return .{ .status = 200, .body = try std.fmt.allocPrint(allocator, "{{\"term\":{d},\"voter_id\":{d},\"granted\":{s}}}", .{ result.term, result.voter_id, if (result.granted) "true" else "false" }) };
    }
    if (std.mem.eql(u8, request.path, "/api/v1/internal/raft/heartbeat")) {
        if (!request.internal_peer or !std.mem.eql(u8, request.method, "POST")) return response(allocator, 404, "{\"error\":\"not_found\"}");
        const raft = manager.raft orelse return response(allocator, 503, "{\"error\":\"raft_disabled\"}");
        var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        defer parsed.deinit();
        if (parsed.value != .object) return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        const term = parsed.value.object.get("term") orelse return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        const leader = parsed.value.object.get("leader_id") orelse return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        if (term != .integer or leader != .integer or term.integer < 0 or leader.integer < 0) return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        const current_term = std.math.cast(u64, term.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        const leader_id = std.math.cast(usize, leader.integer) orelse return response(allocator, 400, "{\"error\":\"invalid_heartbeat\"}");
        manager.raft_mutex.lock();
        defer manager.raft_mutex.unlock();
        const now_ms = @atomicLoad(u64, &manager.raft_now_ms, .monotonic);
        const accepted = raft.receiveLeaderContact(current_term, leader_id, now_ms) catch return response(allocator, 503, "{\"error\":\"raft_storage_failure\"}");
        return response(allocator, if (accepted) 200 else 409, if (accepted) "{\"accepted\":true}" else "{\"accepted\":false}");
    }
    const snapshot_prefix = "/api/v1/internal/snapshot/";
    if (std.mem.startsWith(u8, request.path, snapshot_prefix)) {
        if (!request.internal_peer or !std.mem.eql(u8, request.method, "POST")) return response(allocator, 404, "{\"error\":\"not_found\"}");
        const name = request.path[snapshot_prefix.len..];
        const engine = manager.get(name) orelse return response(allocator, 404, "{\"error\":\"collection_not_found\"}");
        engine.installSnapshot(io, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_snapshot\"}");
        return response(allocator, 200, "{\"installed\":true}");
    }
    if (std.mem.eql(u8, request.path, "/api/v1/health") and std.mem.eql(u8, request.method, "GET"))
        return response(allocator, 200, "{\"status\":\"ok\"}");
    if (std.mem.eql(u8, request.path, "/api/v1/collections")) {
        if (std.mem.eql(u8, request.method, "GET")) return .{ .status = 200, .body = try collections.list(manager) };
        if (std.mem.eql(u8, request.method, "POST")) {
            var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_json\"}");
            defer parsed.deinit();
            const name = json.stringField(parsed.value, "name") orelse return response(allocator, 400, "{\"error\":\"name_required\"}");
            collections.create(manager, name) catch |err| switch (err) {
                error.InvalidCollectionName => return response(allocator, 400, "{\"error\":\"invalid_collection_name\"}"),
                error.CollectionAlreadyExists => return response(allocator, 409, "{\"error\":\"collection_exists\"}"),
                else => return err,
            };
            return .{ .status = 201, .body = try collections.get(allocator, manager, name) orelse unreachable };
        }
        return response(allocator, 405, "{\"error\":\"method_not_allowed\"}");
    }

    const prefix = "/api/v1/collections/";
    if (!std.mem.startsWith(u8, request.path, prefix)) return response(allocator, 404, "{\"error\":\"not_found\"}");
    const tail = request.path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, tail, '/') orelse tail.len;
    const collection_name = tail[0..slash];
    const engine = manager.get(collection_name) orelse return response(allocator, 404, "{\"error\":\"collection_not_found\"}");
    if (slash == tail.len) {
        if (std.mem.eql(u8, request.method, "GET")) return .{ .status = 200, .body = try collections.get(allocator, manager, collection_name) orelse unreachable };
        if (std.mem.eql(u8, request.method, "DELETE")) {
            const deleted = try collections.delete(manager, collection_name);
            return response(allocator, if (deleted) 200 else 404, if (deleted) "{\"deleted\":true}" else "{\"error\":\"collection_not_found\"}");
        }
        return response(allocator, 405, "{\"error\":\"method_not_allowed\"}");
    }

    const resource = tail[slash + 1 ..];
    if (std.mem.eql(u8, resource, "documents")) {
        if (std.mem.eql(u8, request.method, "GET")) return .{ .status = 200, .body = try documents.list(allocator, engine) };
        if (std.mem.eql(u8, request.method, "POST")) {
            manager.write_mutex.lock();
            defer manager.write_mutex.unlock();
            if (!isRaftLeader(manager)) return response(allocator, 503, "{\"error\":\"not_leader\"}");
            var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_json\"}");
            defer parsed.deinit();
            const content = json.stringField(parsed.value, "content") orelse return response(allocator, 400, "{\"error\":\"content_required\"}");
            const rollback = try captureRollbackSnapshot(manager, engine, io);
            defer if (rollback) |snapshot| allocator.free(snapshot);
            const result = try documents.create(allocator, engine, io, content);
            return replicateWrite(allocator, manager, io, collection_name, engine, 201, result, rollback);
        }
    }
    if (std.mem.eql(u8, resource, "search") and std.mem.eql(u8, request.method, "POST")) {
        var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_search_request\"}");
        defer parsed.deinit();
        if (request.internal_peer) {
            const result = search.execute(allocator, engine, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_search_request\"}");
            return .{ .status = if (result == null) 400 else 200, .body = result orelse try allocator.dupe(u8, "{\"error\":\"query_required\"}") };
        }
        var requested = std.ArrayList([]const u8).empty;
        defer requested.deinit(allocator);
        var explicit_shards = false;
        if (parsed.value == .object) {
            if (parsed.value.object.get("shards")) |shards_value| {
                explicit_shards = true;
                if (shards_value != .array or shards_value.array.items.len == 0 or shards_value.array.items.len >= search.ShardLimit)
                    return response(allocator, 400, "{\"error\":\"invalid_shards\"}");
                for (shards_value.array.items) |shard_value| {
                    if (shard_value != .string or shard_value.string.len == 0)
                        return response(allocator, 400, "{\"error\":\"invalid_shards\"}");
                    try requested.append(allocator, shard_value.string);
                }
            }
        }
        if (!explicit_shards) try requested.appendSlice(allocator, manager.configuredSearchShards());
        const peers = manager.configuredSearchPeers();
        if (requested.items.len != 0 or peers.len != 0) {
            const engines = try allocator.alloc(*Engine, requested.items.len + 1);
            defer allocator.free(engines);
            const names = try allocator.alloc([]const u8, requested.items.len + 1);
            defer allocator.free(names);
            engines[0] = engine;
            names[0] = collection_name;
            var count: usize = 1;
            for (requested.items) |shard_name| {
                var duplicate = false;
                for (names[0..count]) |existing| {
                    if (std.mem.eql(u8, existing, shard_name)) duplicate = true;
                }
                if (duplicate) continue;
                const shard_engine = manager.get(shard_name) orelse return response(allocator, 404, "{\"error\":\"shard_not_found\"}");
                engines[count] = shard_engine;
                names[count] = shard_name;
                count += 1;
            }
            const result = search.executeCluster(allocator, io, engines[0..count], names[0..count], peers, manager.cluster_token, request.body) catch return response(allocator, 503, "{\"error\":\"shard_unavailable\"}");
            return .{ .status = if (result == null) 400 else 200, .body = result orelse try allocator.dupe(u8, "{\"error\":\"query_required\"}") };
        }
        const result = search.execute(allocator, engine, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_search_request\"}");
        return .{ .status = if (result == null) 400 else 200, .body = result orelse try allocator.dupe(u8, "{\"error\":\"query_required\"}") };
    }

    if (std.mem.startsWith(u8, resource, "documents/")) {
        const raw_id = resource["documents/".len..];
        const id = std.fmt.parseInt(usize, raw_id, 10) catch return response(allocator, 400, "{\"error\":\"invalid_document_id\"}");
        if (std.mem.eql(u8, request.method, "GET")) {
            const result = try documents.get(allocator, engine, id);
            return .{ .status = if (result == null) 404 else 200, .body = result orelse try allocator.dupe(u8, "{\"error\":\"document_not_found\"}") };
        }
        if (std.mem.eql(u8, request.method, "PUT")) {
            manager.write_mutex.lock();
            defer manager.write_mutex.unlock();
            if (!isRaftLeader(manager)) return response(allocator, 503, "{\"error\":\"not_leader\"}");
            var parsed = json.parse(allocator, request.body) catch return response(allocator, 400, "{\"error\":\"invalid_json\"}");
            defer parsed.deinit();
            const content = json.stringField(parsed.value, "content") orelse return response(allocator, 400, "{\"error\":\"content_required\"}");
            const rollback = try captureRollbackSnapshot(manager, engine, io);
            defer if (rollback) |snapshot| allocator.free(snapshot);
            const result = try documents.update(allocator, engine, io, id, content);
            if (result == null) return response(allocator, 404, "{\"error\":\"document_not_found\"}");
            return replicateWrite(allocator, manager, io, collection_name, engine, 200, result.?, rollback);
        }
        if (std.mem.eql(u8, request.method, "DELETE")) {
            manager.write_mutex.lock();
            defer manager.write_mutex.unlock();
            if (!isRaftLeader(manager)) return response(allocator, 503, "{\"error\":\"not_leader\"}");
            const rollback = try captureRollbackSnapshot(manager, engine, io);
            defer if (rollback) |snapshot| allocator.free(snapshot);
            const deleted = try documents.delete(engine, io, id);
            if (!deleted) return response(allocator, 404, "{\"error\":\"document_not_found\"}");
            return replicateWrite(allocator, manager, io, collection_name, engine, 200, try allocator.dupe(u8, "{\"deleted\":true}"), rollback);
        }
    }
    return response(allocator, 405, "{\"error\":\"method_not_allowed\"}");
}

fn isRaftLeader(manager: *Manager) bool {
    manager.raft_mutex.lock();
    defer manager.raft_mutex.unlock();
    const raft = manager.raft orelse return true;
    const now_ms = @atomicLoad(u64, &manager.raft_now_ms, .monotonic);
    const recently_quorate = now_ms -| manager.raft_last_quorum_ms <= 300;
    return raft.role == .leader and raft.leader_id == raft.id and recently_quorate;
}

fn captureRollbackSnapshot(manager: *Manager, engine: *Engine, io: std.Io) !?[]u8 {
    if (manager.raft == null) return null;
    return try engine.snapshotDup(io);
}

fn replicateWrite(allocator: std.mem.Allocator, manager: *Manager, io: std.Io, collection: []const u8, engine: *Engine, status: u16, body: []u8, rollback: ?[]const u8) !Response {
    errdefer allocator.free(body);
    const peers = manager.configuredSearchPeers();
    if (peers.len == 0) return .{ .status = status, .body = body };
    const snapshot = engine.snapshotDup(io) catch {
        if (rollback) |prior| engine.installSnapshot(io, prior) catch {};
        if (manager.raft != null) return response(allocator, 503, "{\"error\":\"write_uncommitted\"}");
        return replicationPending(allocator, body, peers.len, 1);
    };
    defer allocator.free(snapshot);
    const result = search.replicateSnapshot(allocator, io, peers, manager.cluster_token, collection, snapshot) catch {
        if (rollback) |prior| engine.installSnapshot(io, prior) catch {};
        if (manager.raft != null) return response(allocator, 503, "{\"error\":\"write_uncommitted\"}");
        return replicationPending(allocator, body, peers.len, 1);
    };
    if (distributed.hasQuorum(result.acknowledgements + 1, result.peers + 1)) return .{ .status = status, .body = body };
    if (rollback) |prior| engine.installSnapshot(io, prior) catch {};
    if (manager.raft != null) return response(allocator, 503, "{\"error\":\"write_uncommitted\"}");
    return replicationPending(allocator, body, result.peers, result.acknowledgements + 1);
}

fn replicationPending(allocator: std.mem.Allocator, body: []u8, peers: usize, acknowledgements: usize) !Response {
    errdefer allocator.free(body);
    const required = (peers + 1) / 2 + 1;
    const warning = try std.fmt.allocPrint(allocator, "{{\"warning\":\"replication_pending\",\"required\":{d},\"acknowledged\":{d},\"result\":{s}}}", .{ required, acknowledgements, body });
    allocator.free(body);
    return .{ .status = 202, .body = warning };
}

fn response(allocator: std.mem.Allocator, status: u16, body: []const u8) !Response {
    return .{ .status = status, .body = try allocator.dupe(u8, body) };
}
