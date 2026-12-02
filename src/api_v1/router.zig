const std = @import("std");
const Engine = @import("../engine.zig").Engine;
const Manager = @import("collection_manager.zig").Manager;
const collections = @import("collections.zig");
const documents = @import("documents.zig");
const search = @import("search.zig");
const json = @import("json.zig");
const distributed = @import("../distributed.zig");
const raft_http = @import("raft_http.zig");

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
    if (std.mem.eql(u8, request.path, "/api/v1/internal/raft/append")) {
        if (!request.internal_peer or !std.mem.eql(u8, request.method, "POST")) return response(allocator, 404, "{\"error\":\"not_found\"}");
        const raft = manager.raft orelse return response(allocator, 503, "{\"error\":\"raft_disabled\"}");
        if (request.body.len < 48) return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        var offset: usize = 0;
        const term = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const leader = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const prev_index = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const prev_term = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const leader_commit = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const count = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const entry_count = std.math.cast(usize, count) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        if (entry_count > (request.body.len - 48) / 24) return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        const entries = try allocator.alloc(distributed.LogEntry, entry_count);
        defer allocator.free(entries);
        for (entries) |*entry| {
            const entry_term = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
            const index = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
            const length = readRaftU64(request.body, &offset) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
            const payload_len = std.math.cast(usize, length) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
            if (payload_len > request.body.len - offset) return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
            entry.* = .{ .term = entry_term, .index = index, .payload = request.body[offset .. offset + payload_len] };
            offset += payload_len;
        }
        const leader_id = std.math.cast(usize, leader) orelse return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        if (offset != request.body.len) return response(allocator, 400, "{\"error\":\"invalid_append_entries\"}");
        manager.write_mutex.lock();
        defer manager.write_mutex.unlock();
        manager.raft_mutex.lock();
        defer manager.raft_mutex.unlock();
        const now_ms = @atomicLoad(u64, &manager.raft_now_ms, .monotonic);
        const previous_commit = raft.commit_index;
        const append_request = distributed.AppendEntriesRequest{ .term = term, .leader_id = leader_id, .prev_log_index = prev_index, .prev_log_term = prev_term, .entries = entries, .leader_commit = leader_commit };
        const result = raft.receiveAppendEntries(append_request, now_ms) catch return response(allocator, 503, "{\"error\":\"raft_storage_failure\"}");
        if (result.success) {
            const commit_target = @min(leader_commit, result.match_index);
            if (commit_target > previous_commit) {
                for (raft.entriesBetween(previous_commit + 1, commit_target + 1)) |committed| {
                    const command = distributed.decodeSnapshotCommand(committed.payload) catch return response(allocator, 503, "{\"error\":\"invalid_committed_entry\"}");
                    const engine = manager.get(command.collection) orelse return response(allocator, 503, "{\"error\":\"raft_collection_missing\"}");
                    engine.installSnapshot(io, command.snapshot) catch return response(allocator, 503, "{\"error\":\"raft_apply_failed\"}");
                }
                raft.commitThrough(commit_target) catch return response(allocator, 503, "{\"error\":\"raft_storage_failure\"}");
                manager.raft_applied_index = commit_target;
            }
        }
        return .{ .status = 200, .body = try std.fmt.allocPrint(allocator, "{{\"term\":{d},\"follower_id\":{d},\"success\":{s},\"match_index\":{d}}}", .{ result.term, result.follower_id, if (result.success) "true" else "false", result.match_index }) };
    }
    const snapshot_prefix = "/api/v1/internal/snapshot/";
    if (std.mem.startsWith(u8, request.path, snapshot_prefix)) {
        if (!request.internal_peer or !std.mem.eql(u8, request.method, "POST")) return response(allocator, 404, "{\"error\":\"not_found\"}");
        if (manager.raft != null) return response(allocator, 409, "{\"error\":\"snapshot_requires_raft_commit\"}");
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
            if (manager.raft != null) return response(allocator, 503, "{\"error\":\"collection_changes_not_in_raft_log\"}");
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
            if (manager.raft != null) return response(allocator, 503, "{\"error\":\"collection_changes_not_in_raft_log\"}");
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

fn readRaftU64(body: []const u8, offset: *usize) ?u64 {
    if (body.len -| offset.* < 8) return null;
    const value = std.mem.readInt(u64, body[offset.* ..][0..8], .little);
    offset.* += 8;
    return value;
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
    if (manager.raft) |raft| {
        const command = try distributed.encodeSnapshotCommand(allocator, collection, snapshot, rollback orelse return error.RaftRollbackSnapshotRequired);
        defer allocator.free(command);
        manager.raft_mutex.lock();
        const entry = raft.appendLocal(command) catch {
            manager.raft_mutex.unlock();
            if (rollback) |prior| engine.installSnapshot(io, prior) catch {};
            return response(allocator, 503, "{\"error\":\"raft_append_failed\"}");
        };
        manager.raft_mutex.unlock();
        var context = raft_http.Context{ .allocator = allocator, .io = io, .peers = peers, .token = manager.cluster_token };
        const transport = raft_http.appendTransport(&context);
        for (0..raft.members) |peer| {
            if (peer == raft.id) continue;
            for (0..4) |_| {
                manager.raft_mutex.lock();
                const append_request = raft.appendRequestDup(allocator, raft.next_index[peer]) catch {
                    manager.raft_mutex.unlock();
                    break;
                };
                manager.raft_mutex.unlock();
                const append_response = transport.append_entries_fn(transport.context, peer, append_request) catch {
                    distributed.RaftElection.freeAppendRequest(allocator, append_request);
                    break;
                };
                distributed.RaftElection.freeAppendRequest(allocator, append_request);
                manager.raft_mutex.lock();
                raft.receiveAppendEntriesResponse(peer, append_response) catch {};
                const replicated = raft.match_index[peer] >= entry.index;
                manager.raft_mutex.unlock();
                if (replicated) break;
            }
        }
        manager.raft_mutex.lock();
        const committed = raft.role == .leader and raft.commit_index >= entry.index;
        if (committed) manager.applyRaftCommitted(io) catch |err| {
            manager.raft_mutex.unlock();
            std.log.err("Committed Raft entry could not be applied: {s}", .{@errorName(err)});
            return response(allocator, 503, "{\"error\":\"raft_apply_failed\"}");
        };
        manager.raft_mutex.unlock();
        if (committed) return .{ .status = status, .body = body };
        if (rollback) |prior| engine.installSnapshot(io, prior) catch {};
        return response(allocator, 503, "{\"error\":\"write_uncommitted\"}");
    }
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
