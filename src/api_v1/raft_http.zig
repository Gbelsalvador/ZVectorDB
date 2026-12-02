const std = @import("std");
const distributed = @import("../distributed.zig");
const search = @import("search.zig");
const json = @import("json.zig");

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    peers: []const []const u8,
    token: ?[]const u8,
};

pub fn transport(context: *Context) distributed.VoteTransport {
    return .{ .context = context, .request_vote_fn = requestVote };
}

pub fn sendHeartbeat(context: *Context, peer_id: usize, term: u64, leader_id: usize) !void {
    const endpoint = try peerEndpoint(context, peer_id, "/api/v1/internal/raft/heartbeat");
    defer context.allocator.free(endpoint);
    const body = try std.fmt.allocPrint(context.allocator, "{{\"term\":{d},\"leader_id\":{d}}}", .{ term, leader_id });
    defer context.allocator.free(body);
    const response_body = try search.requestPeerMethod(context.allocator, context.io, endpoint, context.token, body, "application/json", 200);
    context.allocator.free(response_body);
}

fn peerEndpoint(context: *Context, peer_id: usize, suffix: []const u8) ![]u8 {
    for (context.peers) |spec| {
        const separator = std.mem.indexOfScalar(u8, spec, '=') orelse continue;
        const id = std.fmt.parseInt(usize, spec[0..separator], 10) catch continue;
        if (id != peer_id) continue;
        const base = spec[separator + 1 ..];
        const path_start = std.mem.indexOf(u8, base, "/api/v1/") orelse base.len;
        return std.fmt.allocPrint(context.allocator, "{s}{s}", .{ std.mem.trimEnd(u8, base[0..path_start], "/"), suffix });
    }
    return error.UnknownRaftPeer;
}

fn requestVote(raw_context: *anyopaque, peer_id: usize, request: distributed.VoteRequest) anyerror!distributed.VoteResponse {
    const context: *Context = @ptrCast(@alignCast(raw_context));
    const url = try peerEndpoint(context, peer_id, "/api/v1/internal/raft/vote");
    defer context.allocator.free(url);
    const body = try std.fmt.allocPrint(context.allocator, "{{\"term\":{d},\"candidate_id\":{d},\"last_log_index\":{d},\"last_log_term\":{d}}}", .{ request.term, request.candidate_id, request.last_log_index, request.last_log_term });
    defer context.allocator.free(body);
    const response_body = try search.requestPeerMethod(context.allocator, context.io, url, context.token, body, "application/json", 200);
    defer context.allocator.free(response_body);
    var parsed = try json.parse(context.allocator, response_body);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidVoteResponse;
    const term = parsed.value.object.get("term") orelse return error.InvalidVoteResponse;
    const voter = parsed.value.object.get("voter_id") orelse return error.InvalidVoteResponse;
    const granted = parsed.value.object.get("granted") orelse return error.InvalidVoteResponse;
    if (term != .integer or voter != .integer or granted != .bool or term.integer < 0 or voter.integer < 0) return error.InvalidVoteResponse;
    return .{
        .term = std.math.cast(u64, term.integer) orelse return error.InvalidVoteResponse,
        .voter_id = std.math.cast(usize, voter.integer) orelse return error.InvalidVoteResponse,
        .granted = granted.bool,
    };
}
