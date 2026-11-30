const std = @import("std");
const Engine = @import("../engine.zig").Engine;
const json = @import("json.zig");
const Distributed = @import("../distributed.zig");

pub const ShardLimit = 64;
pub const ResultLimit = 10;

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
