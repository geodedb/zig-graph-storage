// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: a backup or a restore that cannot give the whole graph is an
//! error and changes nothing.

const std = @import("std");
const testing = std.testing;
const alloc = testing.allocator;
const GraphEngine = @import("engine.zig").GraphEngine;
const Backup = @import("backup.zig").Backup;
const GraphConfig = @import("config.zig").GraphConfig;
const engine_undo = @import("engine_undo.zig");
const graph_dir = @import("graph_dir.zig");
const GraphDir = graph_dir.GraphDir;
const test_support = @import("testing_support.zig");

const uuid = [_]u8{0x87} ** 16;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd();

fn addNode(eng: *GraphEngine) !u64 {
    const txn = try eng.beginTxn();
    const id = try eng.allocNode();
    try eng.putNodeTxn(id, test_support.emptyNode(1), txn);
    try eng.commitTxn(txn);
    return id;
}

fn copyTree(from: []const u8, to: []const u8) !void {
    try cwd.createDirPath(io, to);
    var src = try cwd.openDir(io, from, .{ .iterate = true });
    defer src.close(io);
    var dst = try cwd.openDir(io, to, .{});
    defer dst.close(io);
    var walker = try src.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => try dst.createDirPath(io, entry.path),
        else => {
            const bytes = try src.readFileAlloc(io, entry.path, alloc, .unlimited);
            defer alloc.free(bytes);
            try dst.writeFile(io, .{ .sub_path = entry.path, .data = bytes });
        },
    };
}

/// Every name and byte under `path`, in an order that does not depend on the
/// directory.
fn treeHash(path: []const u8) !u64 {
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    var sum: u64 = 0;
    while (try walker.next(io)) |entry| {
        var h = std.hash.Wyhash.init(0);
        h.update(entry.path);
        if (entry.kind == .file) {
            const bytes = try dir.readFileAlloc(io, entry.path, alloc, .unlimited);
            defer alloc.free(bytes);
            h.update("\x00");
            h.update(bytes);
        }
        sum +%= h.final();
    }
    return sum;
}

fn count(dir_path: []const u8) !usize {
    var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

const Paths = struct {
    td: test_support.TestDataDir,
    arena: std.heap.ArenaAllocator,

    fn init() !Paths {
        return .{ .td = try test_support.TestDataDir.init(alloc), .arena = .init(alloc) };
    }
    fn deinit(self: *Paths) void {
        self.arena.deinit();
        self.td.deinit();
    }
    fn sub(self: *Paths, parts: []const []const u8) ![]u8 {
        const rest = try std.fs.path.join(self.arena.allocator(), parts);
        return std.fs.path.join(self.arena.allocator(), &.{ self.td.path, rest });
    }
    /// The graph's directory below the data directory `name`.
    fn graph(self: *Paths, name: []const u8) ![]u8 {
        const data = try self.sub(&.{name});
        var gd = try GraphDir.open(alloc, data, uuid);
        defer gd.deinit();
        return self.arena.allocator().dupe(u8, gd.path);
    }
};

fn restore(archive: []const u8, target: []const u8) !void {
    var bk = Backup.init(alloc);
    bk.setExpectedGraphUuid(uuid);
    bk.enableLegacyV1Restore();
    try bk.restoreBackup(archive, target);
}

fn backup(dir: []const u8, archive: []const u8, key: ?[32]u8) !void {
    var bk = if (key) |k| Backup.initWithKey(alloc, k) else Backup.init(alloc);
    defer bk.deinit();
    _ = try bk.createBackup(&.{ .allocator = alloc, .path = dir, .graph_uuid = uuid }, archive);
}

test "SONNY-8470: a restore beside a log of another state is refused and changes nothing" {
    var p = try Paths.init();
    defer p.deinit();
    const archive = try p.sub(&.{"g.geob"});
    const data = try p.sub(&.{"src"});
    var last: u64 = 0;
    {
        const eng = try GraphEngine.create(alloc, data, uuid, test_support.testConfig());
        defer eng.close() catch {};
        _ = try addNode(eng);
        try eng.checkpoint();
        try backup(eng.graph_dir.path, archive, null);
        // The log is truncated at a later number than the archive's, and then
        // holds one more commit.
        for (0..5) |_| _ = try addNode(eng);
        try eng.checkpoint();
        last = try addNode(eng);
        try copyTree(data, try p.sub(&.{"crashed"}));
    }
    const target = try p.graph("crashed");
    var dir = try cwd.openDir(io, target, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .file) try names.append(alloc, try p.arena.allocator().dupe(u8, e.name));
    }
    for (names.items) |name| try dir.deleteFile(io, name);

    for ([_][]const u8{ "log and number", "number alone", "log alone" }) |what| {
        errdefer std.debug.print("{s}\n", .{what});
        const log = try dir.readFileAlloc(io, "wal/graph.wal", alloc, .unlimited);
        defer alloc.free(log);
        const number = try dir.readFileAlloc(io, "wal/graph.wal.ckpt", alloc, .unlimited);
        defer alloc.free(number);
        if (std.mem.eql(u8, what, "number alone")) try dir.deleteFile(io, "wal/graph.wal");
        if (std.mem.eql(u8, what, "log alone")) try dir.deleteFile(io, "wal/graph.wal.ckpt");
        const before = try treeHash(target);
        try testing.expectError(error.RestoreTargetHasLog, restore(archive, target));
        try testing.expectEqual(before, try treeHash(target));
        try dir.writeFile(io, .{ .sub_path = "wal/graph.wal", .data = log });
        try dir.writeFile(io, .{ .sub_path = "wal/graph.wal.ckpt", .data = number });
    }

    // Moved away, the restore works. An empty log and the identity may stay.
    try dir.deleteFile(io, "wal/graph.wal.ckpt");
    try dir.writeFile(io, .{ .sub_path = "wal/graph.wal", .data = "" });
    try restore(archive, target);
    const eng = try GraphEngine.open(alloc, try p.sub(&.{"crashed"}), uuid, test_support.testConfig());
    defer eng.close() catch {};
    try testing.expect((try eng.getNode(last)) == null);
}

test "SONNY-8470: store files older than what the log starts with do not open" {
    var p = try Paths.init();
    defer p.deinit();
    const data = try p.sub(&.{"src"});
    const eng = try GraphEngine.create(alloc, data, uuid, test_support.testConfig());
    defer eng.close() catch {};
    _ = try addNode(eng);
    try eng.checkpoint();
    // Both manifest slots are filled and good.
    try eng.checkpoint();
    try copyTree(data, try p.sub(&.{"mixed"}));
    try copyTree(data, try p.sub(&.{"emptied"}));
    for (0..5) |_| _ = try addNode(eng);
    try eng.checkpoint();
    const wal = try std.fs.path.join(p.arena.allocator(), &.{ eng.graph_dir.path, "wal" });
    try copyTree(wal, try std.fs.path.join(p.arena.allocator(), &.{ try p.graph("emptied"), "wal" }));
    _ = try addNode(eng);
    try copyTree(wal, try std.fs.path.join(p.arena.allocator(), &.{ try p.graph("mixed"), "wal" }));

    for ([_][]const u8{ "emptied", "mixed" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        for (0..2) |_| {
            if (GraphEngine.open(alloc, try p.sub(&.{name}), uuid, test_support.testConfig())) |e| {
                e.close() catch {};
                return error.TestExpectedError;
            } else |err| try testing.expectEqual(error.DataCorruption, err);
        }
    }
}

test "SONNY-8470: two backups to one path do not disturb each other or other files" {
    var p = try Paths.init();
    defer p.deinit();
    const data = try p.sub(&.{"src"});
    try (try GraphEngine.create(alloc, data, uuid, test_support.testConfig())).close();
    const Second = struct {
        dir: []const u8,
        out: []const u8,
        done: bool = false,

        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            backup(self.dir, self.out, null) catch return;
            self.done = true;
        }
    };
    const out_dir = try p.sub(&.{"out"});
    try cwd.createDirPath(io, out_dir);
    const out = try p.sub(&.{ "out", "g.geob" });
    const other = try p.sub(&.{ "out", "g.geob.tmp" });
    try cwd.writeFile(io, .{ .sub_path = other, .data = "not ours" });

    var second = Second{ .dir = try p.graph("src"), .out = out };
    var bk = Backup.init(alloc);
    bk.test_before_rename_hook = .{ .ctx = &second, .func = Second.run };
    _ = try bk.createBackup(&.{ .allocator = alloc, .path = second.dir, .graph_uuid = uuid }, out);
    try testing.expect(second.done);

    const kept = try cwd.readFileAlloc(io, other, alloc, .unlimited);
    defer alloc.free(kept);
    try testing.expectEqualStrings("not ours", kept);
    try testing.expectEqual(@as(usize, 2), try count(out_dir));
    bk.test_before_rename_hook = null;
    try testing.expect(try bk.validateBackup(out));
}

test "SONNY-8470: a restore reads an archive of any size" {
    var p = try Paths.init();
    defer p.deinit();
    const archive = try p.sub(&.{"large.geob"});
    {
        const file = try cwd.createFile(io, archive, .{});
        defer file.close(io);
        // One entry whose name is refused, in a sparse file of 5 GiB.
        try file.writePositionalAll(io, "GEOB" ++ [_]u8{ 1, 0 } ++ uuid ++ [_]u8{ 1, 0, 0, 0 } ++ [_]u8{ 2, 0 } ++ "..", 0);
        try file.setLength(io, 5 << 30);
    }
    try testing.expectError(error.InvalidBackupFilename, restore(archive, try p.sub(&.{"target"})));
    try testing.expectError(error.FileNotFound, cwd.access(io, try p.sub(&.{"target"}), .{}));
}

test "SONNY-8470: a backup is refused while the log holds what the store files lack" {
    const graph_key: [32]u8 = @splat(7);
    for ([_]?[32]u8{ null, graph_key }) |key| {
        var p = try Paths.init();
        defer p.deinit();
        var cfg: GraphConfig = test_support.testConfig();
        cfg.encryption_key = key;
        const data = try p.sub(&.{"src"});
        const out_dir = try p.sub(&.{"out"});
        try cwd.createDirPath(io, out_dir);
        const out = try p.sub(&.{ "out", "g.geob" });
        const eng = try GraphEngine.create(alloc, data, uuid, cfg);
        defer eng.close() catch {};
        const dir = eng.graph_dir.path;
        try eng.checkpoint();
        const id = try addNode(eng);
        const before = try treeHash(dir);
        try testing.expectError(error.CheckpointRequired, backup(dir, out, key));
        if (key != null) {
            try testing.expectError(error.EncryptionKeyRequired, backup(dir, out, null));
            try testing.expectError(error.EncryptionKeyMismatch, backup(dir, out, @splat(8)));
        }
        try testing.expectEqual(before, try treeHash(dir));
        try testing.expectEqual(@as(usize, 0), try count(out_dir));

        try eng.checkpoint();
        try backup(dir, out, key);
        // Nothing but an aborted transaction is no reason to refuse it for ever.
        const txn = try eng.beginTxn();
        try eng.putNodeTxn(id, test_support.emptyNode(2), txn);
        try eng.abortTxn(txn);
        try eng.checkpoint();
        try backup(dir, out, key);
        try testing.expectEqual(@as(usize, 1), try count(out_dir));
    }
}

test "SONNY-8470: the names in wal/ are durable after a create and a restore" {
    var p = try Paths.init();
    defer p.deinit();
    graph_dir.test_wal_dir_syncs = 0;
    try (try GraphEngine.create(alloc, try p.sub(&.{"src"}), uuid, test_support.testConfig())).close();
    try testing.expect(graph_dir.test_wal_dir_syncs > 0);
    const archive = try p.sub(&.{"g.geob"});
    try backup(try p.graph("src"), archive, null);
    graph_dir.test_wal_dir_syncs = 0;
    graph_dir.test_dir_syncs = 0;
    try restore(archive, try p.sub(&.{ "x", "y" }));
    try testing.expectEqual(@as(usize, 1), graph_dir.test_wal_dir_syncs);
    // The entries of x/ and x/y/.
    try testing.expectEqual(@as(usize, 2), graph_dir.test_dir_syncs);
}

test "SONNY-8470: an interrupted restore leaves nothing that opens" {
    var p = try Paths.init();
    defer p.deinit();
    const data = try p.sub(&.{"src"});
    {
        const eng = try GraphEngine.create(alloc, data, uuid, test_support.testConfig());
        defer eng.close() catch {};
        _ = try addNode(eng);
    }
    const archive = try p.sub(&.{"g.geob"});
    try backup(try p.graph("src"), archive, null);
    // Files are restored in the order of the archive: the first manifest comes
    // after every store file.
    const bytes = try cwd.readFileAlloc(io, archive, alloc, .unlimited);
    defer alloc.free(bytes);
    const first = std.mem.indexOf(u8, bytes, "manifest.").?;
    try testing.expect(std.mem.indexOfPos(u8, bytes, first, ".store") == null);
}

test "SONNY-8470: an abort ends its transaction also when nothing can be logged" {
    var p = try Paths.init();
    defer p.deinit();
    const data = try p.sub(&.{"src"});
    var id: u64 = 0;
    {
        const eng = try GraphEngine.create(alloc, data, uuid, test_support.testConfig());
        defer eng.close() catch {};
        id = try addNode(eng);
        for (0..3) |case| {
            errdefer std.debug.print("case {d}\n", .{case});
            const txn = try eng.beginTxn();
            // With another one open, the abort undoes in memory only.
            const other = if (case == 1) try eng.beginTxn() else null;
            if (case != 2) try eng.putNodeTxn(id, test_support.emptyNode(2), txn);
            eng.wal.test_fail_append = true;
            if (case == 0) engine_undo.abortFailedWrite(eng, txn) else try eng.abortTxn(txn);
            eng.wal.test_fail_append = false;
            if (other) |o| try eng.abortTxn(o);
            try testing.expectEqual(@as(usize, 0), eng.txn_manager.activeCount());
            try testing.expectEqual(@as(u64, 1), (try eng.getNode(id)).?.txn_stamp);
        }
        const deferred = eng.metrics.checkpoints_deferred;
        id = try addNode(eng);
        try eng.checkpoint();
        try testing.expectEqual(deferred, eng.metrics.checkpoints_deferred);
        try testing.expectEqual(@as(u64, 0), eng.wal.inner.file_end);
        id = try addNode(eng);
    }
    const eng = try GraphEngine.open(alloc, data, uuid, test_support.testConfig());
    defer eng.close() catch {};
    try testing.expect((try eng.getNode(id)) != null);
}
