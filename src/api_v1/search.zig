const std = @import("std");
const Engine = @import("../engine.zig").Engine;
const json = @import("json.zig");
const Distributed = @import("../distributed.zig");

pub const ShardLimit = 64;
pub const ResultLimit = 10;
pub const ReplicationResult = struct { acknowledgements: usize, peers: usize };

const MergedHit = struct { shard: []const u8, id: u64, score: f64, content: []u8 };

pub fn execute(allocator: std.mem.Allocator, engine: *Engine, body: []const u8) !?[]u8 {
    var parsed = try json.parse(allocator, body);
    defer parsed.deinit();
    const query = json.stringField(parsed.value, "query") orelse return null;
    const results = try engine.searchText(query);
    defer allocator.free(results);

    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("{\"results\":[");
    for (results, 0..) |result, index| {
        if (index != 0) try output.writer.writeAll(",");
        const maybe_content = try engine.documentContentDup(result.document_id);
        const content = maybe_content orelse "";
        defer if (maybe_content) |owned| allocator.free(owned);
        const encoded = try json.jsonString(allocator, content);
        defer allocator.free(encoded);
        try output.writer.print("{{\"id\":{d},\"score\":{d},\"content\":{s}}}", .{ result.document_id, result.score, encoded });
    }
    try output.writer.writeAll("]}");
    return try output.toOwnedSlice();
}

/// Runs the same BM25 query on each configured local shard and merges each
/// shard's top results. The shard collection name is part of each returned ID.
pub fn executeSharded(allocator: std.mem.Allocator, engines: []const *Engine, shard_names: []const []const u8, body: []const u8) !?[]u8 {
    if (engines.len == 0 or engines.len != shard_names.len or engines.len > ShardLimit) return error.InvalidShardConfiguration;
    var parsed = try json.parse(allocator, body);
    defer parsed.deinit();
    const query = json.stringField(parsed.value, "query") orelse return null;

    const per_shard = try allocator.alloc([]Distributed.SearchHit, engines.len);
    for (per_shard) |*hits| hits.* = &.{};
    defer for (per_shard) |hits| allocator.free(hits);
    defer allocator.free(per_shard);
    for (engines, 0..) |engine, shard_index| {
        const results = try engine.searchText(query);
        defer allocator.free(results);
        const count = @min(results.len, ResultLimit);
        per_shard[shard_index] = try allocator.alloc(Distributed.SearchHit, count);
        for (results[0..count], 0..) |result, rank| {
            if (shard_index > std.math.maxInt(u32) or result.document_id > std.math.maxInt(u32)) return error.ShardIdentifierTooLarge;
            const global_id = (@as(u64, @intCast(shard_index)) << 32) | @as(u64, @intCast(result.document_id));
            per_shard[shard_index][rank] = .{ .id = global_id, .score = result.score };
        }
    }
    const merged = try Distributed.mergeSearch(allocator, per_shard, ResultLimit);
    defer allocator.free(merged);

    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("{\"results\":[");
    for (merged, 0..) |hit, index| {
        if (index != 0) try output.writer.writeAll(",");
        const shard_index: usize = @intCast(hit.id >> 32);
        const document_id: usize = @intCast(hit.id & 0xffffffff);
        const content = (try engines[shard_index].documentContentDup(document_id)) orelse "";
        defer if (content.len != 0) allocator.free(content);
        const encoded_content = try json.jsonString(allocator, content);
        defer allocator.free(encoded_content);
        const encoded_shard = try json.jsonString(allocator, shard_names[shard_index]);
        defer allocator.free(encoded_shard);
        try output.writer.print("{{\"shard\":{s},\"id\":{d},\"score\":{d},\"content\":{s}}}", .{ encoded_shard, document_id, hit.score, encoded_content });
    }
    try output.writer.writeAll("]}");
    return try output.toOwnedSlice();
}

/// Search local collections and HTTP peers. Peer syntax is `name=http://ip:port/path`.
pub fn executeCluster(allocator: std.mem.Allocator, io: std.Io, engines: []const *Engine, shard_names: []const []const u8, peers: []const []const u8, cluster_token: ?[]const u8, body: []const u8) !?[]u8 {
    if (engines.len != shard_names.len or engines.len + peers.len > ShardLimit) return error.InvalidShardConfiguration;
    if (peers.len != 0 and cluster_token == null) return error.ClusterTokenRequired;
    var parsed = try json.parse(allocator, body);
    defer parsed.deinit();
    const query = json.stringField(parsed.value, "query") orelse return null;
    var hits = std.ArrayList(MergedHit).empty;
    defer {
        for (hits.items) |hit| allocator.free(hit.content);
        hits.deinit(allocator);
    }
    for (engines, 0..) |engine, index| {
        const results = try engine.searchText(query);
        defer allocator.free(results);
        for (results[0..@min(results.len, ResultLimit)], 0..) |result, rank| {
            const content = (try engine.documentContentDup(result.document_id)) orelse try allocator.dupe(u8, "");
            const rank_score = 1.0 / @as(f64, @floatFromInt(60 + rank + 1));
            hits.append(allocator, .{ .shard = shard_names[index], .id = result.document_id, .score = rank_score, .content = content }) catch |err| {
                allocator.free(content);
                return err;
            };
        }
    }
    for (peers) |spec| {
        const separator = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidPeer;
        if (separator == 0) return error.InvalidPeer;
        const peer_name = spec[0..separator];
        const response_body = try requestPeer(allocator, io, spec[separator + 1 ..], cluster_token, body);
        defer allocator.free(response_body);
        var peer_json = try json.parse(allocator, response_body);
        defer peer_json.deinit();
        if (peer_json.value != .object) return error.InvalidPeerResponse;
        const results_value = peer_json.value.object.get("results") orelse return error.InvalidPeerResponse;
        if (results_value != .array) return error.InvalidPeerResponse;
        for (results_value.array.items[0..@min(results_value.array.items.len, ResultLimit)], 0..) |value, rank| {
            if (value != .object) return error.InvalidPeerResponse;
            const id_value = value.object.get("id") orelse return error.InvalidPeerResponse;
            const score_value = value.object.get("score") orelse return error.InvalidPeerResponse;
            const content_value = value.object.get("content") orelse return error.InvalidPeerResponse;
            const id: u64 = switch (id_value) {
                .integer => |number| if (number < 0) return error.InvalidPeerResponse else @intCast(number),
                else => return error.InvalidPeerResponse,
            };
            switch (score_value) {
                .float, .integer => {},
                else => return error.InvalidPeerResponse,
            }
            if (content_value != .string) return error.InvalidPeerResponse;
            const content = try allocator.dupe(u8, content_value.string);
            const rank_score = 1.0 / @as(f64, @floatFromInt(60 + rank + 1));
            hits.append(allocator, .{ .shard = peer_name, .id = id, .score = rank_score, .content = content }) catch |err| {
                allocator.free(content);
                return err;
            };
        }
    }
    std.mem.sort(MergedHit, hits.items, {}, lessThanMerged);
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.writer.writeAll("{\"results\":[");
    var written: usize = 0;
    for (hits.items, 0..) |hit, hit_index| {
        var duplicate = false;
        for (hits.items[0..hit_index]) |previous| {
            if (previous.id == hit.id and std.mem.eql(u8, previous.shard, hit.shard)) duplicate = true;
        }
        if (duplicate) continue;
        if (written == ResultLimit) break;
        if (written != 0) try output.writer.writeAll(",");
        const encoded_shard = try json.jsonString(allocator, hit.shard);
        defer allocator.free(encoded_shard);
        const encoded_content = try json.jsonString(allocator, hit.content);
        defer allocator.free(encoded_content);
        try output.writer.print("{{\"shard\":{s},\"id\":{d},\"score\":{d},\"content\":{s}}}", .{ encoded_shard, hit.id, hit.score, encoded_content });
        written += 1;
    }
    try output.writer.writeAll("]}");
    return try output.toOwnedSlice();
}

fn lessThanMerged(_: void, a: MergedHit, b: MergedHit) bool {
    if (a.score != b.score) return a.score > b.score;
    if (!std.mem.eql(u8, a.shard, b.shard)) return std.mem.lessThan(u8, a.shard, b.shard);
    return a.id < b.id;
}

fn requestPeer(allocator: std.mem.Allocator, io: std.Io, url: []const u8, cluster_token: ?[]const u8, body: []const u8) ![]u8 {
    return requestPeerMethod(allocator, io, url, cluster_token, body, "application/json", 200);
}

/// Push a full collection snapshot to peers configured for that same collection.
pub fn replicateSnapshot(allocator: std.mem.Allocator, io: std.Io, peers: []const []const u8, token: ?[]const u8, collection: []const u8, snapshot: []const u8) !ReplicationResult {
    if (token == null) return error.ClusterTokenRequired;
    var acknowledgements: usize = 0;
    var members: usize = 0;
    for (peers) |spec| {
        const separator = std.mem.indexOfScalar(u8, spec, '=') orelse continue;
        const url = spec[separator + 1 ..];
        const path_start = std.mem.indexOf(u8, url, "/api/v1/collections/") orelse continue;
        const remote_tail = url[path_start + "/api/v1/collections/".len ..];
        const remote_end = std.mem.indexOfScalar(u8, remote_tail, '/') orelse continue;
        if (!std.mem.eql(u8, remote_tail[0..remote_end], collection)) continue;
        members += 1;
        const endpoint = try std.fmt.allocPrint(allocator, "{s}/api/v1/internal/snapshot/{s}", .{ url[0..path_start], collection });
        defer allocator.free(endpoint);
        const response_body = requestPeerMethod(allocator, io, endpoint, token, snapshot, "application/octet-stream", 200) catch continue;
        allocator.free(response_body);
        acknowledgements += 1;
    }
    return .{ .acknowledgements = acknowledgements, .peers = members };
}

pub fn requestPeerMethod(allocator: std.mem.Allocator, io: std.Io, url: []const u8, cluster_token: ?[]const u8, body: []const u8, content_type: []const u8, expected_status: u16) ![]u8 {
    const scheme = "http://";
    if (!std.mem.startsWith(u8, url, scheme)) return error.UnsupportedPeerScheme;
    const rest = url[scheme.len..];
    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidPeer;
    const authority = rest[0..path_start];
    const host_port = if (authority.len != 0 and authority[0] == '[') blk: {
        const bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidPeer;
        if (bracket + 1 >= authority.len or authority[bracket + 1] != ':') return error.InvalidPeer;
        break :blk .{ authority[1..bracket], authority[bracket + 2 ..] };
    } else blk: {
        const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return error.InvalidPeer;
        break :blk .{ authority[0..colon], authority[colon + 1 ..] };
    };
    const host = host_port[0];
    const port = try std.fmt.parseInt(u16, host_port[1], 10);
    const address = try std.Io.net.IpAddress.parse(host, port);
    const stream = try address.connect(io, .{ .mode = .stream, .timeout = .{ .duration = .{ .clock = .awake, .raw = .{ .nanoseconds = 2_000_000_000 } } } });
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.print("POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n", .{ rest[path_start..], authority, content_type, body.len });
    if (cluster_token) |token| try writer.interface.print("Authorization: Bearer {s}\r\n", .{token});
    try writer.interface.writeAll("X-ZvectorDB-Internal: peer\r\nConnection: close\r\n\r\n");
    try writer.interface.writeAll(body);
    try writer.interface.flush();
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var response = std.ArrayList(u8).empty;
    errdefer response.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const amount = reader.interface.readSliceShort(&chunk) catch break;
        if (amount == 0) break;
        try response.appendSlice(allocator, chunk[0..amount]);
        if (response.items.len > 1024 * 1024 + 16 * 1024) return error.PeerResponseTooLarge;
    }
    const header_end = std.mem.indexOf(u8, response.items, "\r\n\r\n") orelse return error.InvalidPeerResponse;
    const first_line_end = std.mem.indexOf(u8, response.items[0..header_end], "\r\n") orelse return error.InvalidPeerResponse;
    const status_line = response.items[0..first_line_end];
    if (status_line.len < 12 or try std.fmt.parseInt(u16, status_line[9..12], 10) != expected_status) return error.PeerRequestFailed;
    const header = response.items[0..header_end];
    var content_length: ?usize = null;
    var lines = std.mem.splitScalar(u8, header, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len < "Content-Length:".len or !std.ascii.eqlIgnoreCase(line[0.."Content-Length:".len], "Content-Length:")) continue;
        content_length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["Content-Length:".len..], " \r\t"), 10);
        break;
    }
    const response_body = response.items[header_end + 4 ..];
    if (content_length == null or content_length.? != response_body.len) return error.TruncatedPeerResponse;
    const result = try allocator.dupe(u8, response_body);
    response.deinit(allocator);
    return result;
}
