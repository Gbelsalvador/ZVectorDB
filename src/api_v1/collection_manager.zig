const std = @import("std");
const Engine = @import("../engine.zig").Engine;
const constants = @import("constants.zig");
const json = @import("json.zig");
const distributed = @import("../distributed.zig");
const Mutex = @import("../concurrency.zig").Mutex;

const registry_path = "zvectordb.collections";
const registry_temp_path = "zvectordb.collections.tmp";
const Entry = struct { engine: *Engine };

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMap(Entry),
    search_shards: std.ArrayList([]const u8) = .empty,
    search_peers: std.ArrayList([]const u8) = .empty,
    cluster_token: ?[]u8 = null,
    raft: ?*distributed.RaftElection = null,
    raft_mutex: Mutex = .{},
    write_mutex: Mutex = .{},
    raft_now_ms: u64 = 0,
    raft_last_heartbeat_ms: u64 = 0,
    raft_last_quorum_ms: u64 = 0,
    raft_applied_index: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Manager {
        var manager = Manager{ .allocator = allocator, .io = io, .entries = std.StringHashMap(Entry).init(allocator) };
        errdefer manager.deinit();

        const registry = std.Io.Dir.cwd().readFileAlloc(io, registry_path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (registry) |bytes| {
            defer allocator.free(bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \r\t");
                if (name.len == 0) continue;
                if (manager.entries.contains(name)) return error.DuplicateCollectionInRegistry;
                try manager.openEntry(name);
            }
        } else {
            try manager.openEntry(constants.CollectionName);
            try manager.persistRegistry();
        }
        return manager;
    }

    pub fn deinit(self: *Manager) void {
        for (self.search_shards.items) |name| self.allocator.free(name);
        self.search_shards.deinit(self.allocator);
        for (self.search_peers.items) |peer| self.allocator.free(peer);
        self.search_peers.deinit(self.allocator);
        if (self.cluster_token) |token| self.allocator.free(token);
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.engine.deinit();
            self.allocator.destroy(entry.value_ptr.engine);
        }
        self.entries.deinit();
    }

    pub fn get(self: *Manager, name: []const u8) ?*Engine {
        const entry = self.entries.get(name) orelse return null;
        return entry.engine;
    }

    /// Configure the additional local collections queried by every search.
    /// Names are copied so they remain valid for the server lifetime.
    pub fn configureSearchShards(self: *Manager, names: []const []const u8) !void {
        if (names.len > 64) return error.TooManySearchShards;
        var replacement = std.ArrayList([]const u8).empty;
        errdefer {
            for (replacement.items) |name| self.allocator.free(name);
            replacement.deinit(self.allocator);
        }
        for (names) |name| {
            if (!isValidName(name) or !self.entries.contains(name)) return error.InvalidSearchShard;
            for (replacement.items) |existing| {
                if (std.mem.eql(u8, existing, name)) return error.DuplicateSearchShard;
            }
            try replacement.append(self.allocator, try self.allocator.dupe(u8, name));
        }
        for (self.search_shards.items) |name| self.allocator.free(name);
        self.search_shards.deinit(self.allocator);
        self.search_shards = replacement;
    }

    pub fn configuredSearchShards(self: *const Manager) []const []const u8 {
        return self.search_shards.items;
    }

    pub fn configureSearchPeers(self: *Manager, peers: []const []const u8) !void {
        if (peers.len > 64) return error.TooManySearchPeers;
        var replacement = std.ArrayList([]const u8).empty;
        errdefer {
            for (replacement.items) |peer| self.allocator.free(peer);
            replacement.deinit(self.allocator);
        }
        for (peers) |peer| {
            const separator = std.mem.indexOfScalar(u8, peer, '=') orelse return error.InvalidSearchPeer;
            if (separator == 0 or !std.mem.startsWith(u8, peer[separator + 1 ..], "http://")) return error.InvalidSearchPeer;
            for (replacement.items) |existing| {
                const existing_separator = std.mem.indexOfScalar(u8, existing, '=') orelse unreachable;
                if (std.mem.eql(u8, existing[0..existing_separator], peer[0..separator])) return error.DuplicateSearchPeer;
            }
            try replacement.append(self.allocator, try self.allocator.dupe(u8, peer));
        }
        for (self.search_peers.items) |peer| self.allocator.free(peer);
        self.search_peers.deinit(self.allocator);
        self.search_peers = replacement;
    }

    pub fn configuredSearchPeers(self: *const Manager) []const []const u8 {
        return self.search_peers.items;
    }

    pub fn attachRaft(self: *Manager, raft: *distributed.RaftElection) void {
        self.raft_mutex.lock();
        defer self.raft_mutex.unlock();
        self.raft = raft;
        self.raft_applied_index = raft.commit_index;
    }

    pub fn applyRaftCommitted(self: *Manager, io: std.Io) !void {
        const raft = self.raft orelse return;
        if (raft.commit_index <= self.raft_applied_index) return;
        for (raft.entriesBetween(self.raft_applied_index + 1, raft.commit_index + 1)) |entry| {
            const command = try distributed.decodeSnapshotCommand(entry.payload);
            const engine = self.get(command.collection) orelse return error.RaftCollectionMissing;
            try engine.installSnapshot(io, command.snapshot);
            self.raft_applied_index = entry.index;
        }
    }

    pub fn recoverRaftUncommitted(self: *Manager, io: std.Io, raft: *distributed.RaftElection) !void {
        var index = raft.lastLogIndex();
        while (index > raft.commit_index) : (index -= 1) {
            const entry = raft.log.items[@intCast(index - 1)];
            const command = try distributed.decodeSnapshotCommand(entry.payload);
            if (command.rollback_snapshot.len == 0) return error.MissingRaftRollbackSnapshot;
            const engine = self.get(command.collection) orelse return error.RaftCollectionMissing;
            try engine.installSnapshot(io, command.rollback_snapshot);
        }
    }

    pub fn setClusterToken(self: *Manager, token: []const u8) !void {
        if (token.len < 16 or token.len > 256) return error.InvalidClusterToken;
        const owned = try self.allocator.dupe(u8, token);
        if (self.cluster_token) |current| self.allocator.free(current);
        self.cluster_token = owned;
    }

    pub fn create(self: *Manager, name: []const u8) !void {
        if (!isValidName(name)) return error.InvalidCollectionName;
        if (self.entries.contains(name)) return error.CollectionAlreadyExists;
        try self.openEntry(name);
        self.persistRegistry() catch |err| {
            const removed = self.entries.fetchRemove(name).?;
            self.destroyEntry(removed.key, removed.value);
            deleteCollectionFiles(self.io, self.allocator, name);
            return err;
        };
    }

    pub fn delete(self: *Manager, name: []const u8) !bool {
        if (!isValidName(name)) return false;
        const paths = try storagePaths(self.allocator, name);
        defer self.allocator.free(paths.database);
        defer self.allocator.free(paths.hnsw);
        const wal_path = try std.fmt.allocPrint(self.allocator, "{s}.wal", .{paths.database});
        defer self.allocator.free(wal_path);
        const removed = self.entries.fetchRemove(name) orelse return false;
        self.persistRegistry() catch |err| {
            try self.entries.put(removed.key, removed.value);
            return err;
        };
        self.destroyEntry(removed.key, removed.value);
        std.Io.Dir.cwd().deleteFile(self.io, paths.database) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        std.Io.Dir.cwd().deleteFile(self.io, paths.hnsw) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        std.Io.Dir.cwd().deleteFile(self.io, wal_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        const suffixes = [_][]const u8{ ".CURRENT", ".snapshot.0", ".snapshot.1" };
        for (suffixes) |suffix| {
            const path = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ paths.database, suffix });
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        return true;
    }

    pub fn listJson(self: *Manager) ![]u8 {
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();
        try output.writer.writeAll("{\"collections\":[");
        var iterator = self.entries.iterator();
        var first = true;
        while (iterator.next()) |entry| {
            if (!first) try output.writer.writeAll(",");
            first = false;
            const encoded = try json.jsonString(self.allocator, entry.key_ptr.*);
            defer self.allocator.free(encoded);
            try output.writer.print("{{\"name\":{s}}}", .{encoded});
        }
        try output.writer.writeAll("]}");
        return output.toOwnedSlice();
    }

    fn openEntry(self: *Manager, name: []const u8) !void {
        if (!isValidName(name)) return error.InvalidCollectionName;
        const paths = try storagePaths(self.allocator, name);
        defer self.allocator.free(paths.database);
        defer self.allocator.free(paths.hnsw);
        const engine = try self.allocator.create(Engine);
        engine.* = Engine.init(self.allocator);
        engine.setStoragePaths(paths.database, paths.hnsw) catch |err| {
            engine.deinit();
            self.allocator.destroy(engine);
            return err;
        };
        engine.open(self.io) catch |err| {
            // Engine.open deinitializes its owned resources on failure.
            self.allocator.destroy(engine);
            return err;
        };
        var transferred = false;
        errdefer if (!transferred) {
            engine.deinit();
            self.allocator.destroy(engine);
        };
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.entries.put(key, .{ .engine = engine });
        transferred = true;
    }

    fn destroyEntry(self: *Manager, name: []const u8, entry: Entry) void {
        self.allocator.free(name);
        entry.engine.deinit();
        self.allocator.destroy(entry.engine);
    }

    fn persistRegistry(self: *Manager) !void {
        {
            var file = try std.Io.Dir.cwd().createFile(self.io, registry_temp_path, .{});
            defer file.close(self.io);
            var buffer: [1024]u8 = undefined;
            var writer = file.writer(self.io, &buffer);
            var iterator = self.entries.iterator();
            while (iterator.next()) |entry| {
                try writer.interface.writeAll(entry.key_ptr.*);
                try writer.interface.writeAll("\n");
            }
            try writer.interface.flush();
            try file.sync(self.io);
        }
        try std.Io.Dir.cwd().rename(registry_temp_path, std.Io.Dir.cwd(), registry_path, self.io);
    }
};

const Paths = struct { database: []u8, hnsw: []u8 };

fn storagePaths(allocator: std.mem.Allocator, name: []const u8) !Paths {
    if (std.mem.eql(u8, name, constants.CollectionName)) {
        const database = try allocator.dupe(u8, "zvectordb.db");
        errdefer allocator.free(database);
        const hnsw = try allocator.dupe(u8, "zvectordb.hnsw");
        return .{ .database = database, .hnsw = hnsw };
    }
    const database = try std.fmt.allocPrint(allocator, "zvectordb.collection.{s}.db", .{name});
    errdefer allocator.free(database);
    const hnsw = try std.fmt.allocPrint(allocator, "zvectordb.collection.{s}.hnsw", .{name});
    return .{ .database = database, .hnsw = hnsw };
}

fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_' and char != '-') return false;
    }
    return true;
}

fn deleteCollectionFiles(io: std.Io, allocator: std.mem.Allocator, name: []const u8) void {
    const paths = storagePaths(allocator, name) catch return;
    defer allocator.free(paths.database);
    defer allocator.free(paths.hnsw);
    const wal_path = allocator.alloc(u8, paths.database.len + ".wal".len) catch return;
    defer allocator.free(wal_path);
    @memcpy(wal_path[0..paths.database.len], paths.database);
    @memcpy(wal_path[paths.database.len..], ".wal");
    std.Io.Dir.cwd().deleteFile(io, paths.database) catch {};
    std.Io.Dir.cwd().deleteFile(io, paths.hnsw) catch {};
    std.Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    const suffixes = [_][]const u8{ ".CURRENT", ".snapshot.0", ".snapshot.1" };
    for (suffixes) |suffix| {
        const path = std.fmt.allocPrint(allocator, "{s}{s}", .{ paths.database, suffix }) catch continue;
        defer allocator.free(path);
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}
