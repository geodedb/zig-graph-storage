// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: what was acknowledged is still there after a failed sync, a
//! damaged file or a crash, or the caller gets an error.

const std = @import("std");
const testing = std.testing;
const GraphEngine = @import("engine.zig").GraphEngine;
const graph_dir = @import("graph_dir.zig");
const GraphDir = graph_dir.GraphDir;
const Backup = @import("backup.zig").Backup;
const GraphConfig = @import("config.zig").GraphConfig;
const NodeRec = @import("node.zig").NodeRec;
const test_support = @import("testing_support.zig");

const uuid = [_]u8{0x85} ** 16;
const io = std.Io.Threaded.global_single_threaded.io();

fn node(stamp: u64) NodeRec {
    return test_support.emptyNode(stamp);
}

/// `count` new nodes with stamp 1, in small transactions.
fn addNodes(engine: *GraphEngine, count: usize) !u64 {
    var first: ?u64 = null;
    var left = count;
    while (left > 0) {
        const n = @min(left, 100);
        const txn = try engine.beginTxn();
        for (0..n) |_| {
            const id = try engine.allocNode();
            if (first == null) first = id;
            try engine.putNodeTxn(id, node(1), txn);
        }
        try engine.commitTxn(txn);
        left -= n;
    }
    return first.?;
}

test "SONNY-8470: after a failed store sync the engine takes no writes until it is opened again" {
    var td = try test_support.TestDataDir.init(testing.allocator);
    defer td.deinit();
    var id: u64 = 0;
    {
        const engine = try GraphEngine.create(testing.allocator, td.path, uuid, test_support.testConfig());
        var open = true;
        defer if (open) engine.close() catch {};
        id = try addNodes(engine, 1);
        engine.file_manager.test_fail_sync = true;
        try testing.expectError(error.InputOutput, engine.checkpoint());
        engine.file_manager.test_fail_sync = false;

        try testing.expectError(error.StoreSyncFailed, engine.beginTxn());
        try testing.expectError(error.StoreSyncFailed, engine.putNode(id, node(2)));
        try testing.expectError(error.StoreSyncFailed, engine.allocNode());
        try testing.expectError(error.StoreSyncFailed, engine.checkpoint());
        try testing.expectError(error.StoreSyncFailed, engine.checkpointLight());
        try testing.expectEqual(@as(u64, 1), (try engine.getNode(id)).?.txn_stamp);
        open = false;
        try testing.expectError(error.StoreSyncFailed, engine.close());
    }
    const engine = try GraphEngine.open(testing.allocator, td.path, uuid, test_support.testConfig());
    defer engine.close() catch {};
    try testing.expectEqual(@as(u64, 1), (try engine.getNode(id)).?.txn_stamp);
    try engine.putNode(id, node(2));
    try engine.checkpoint();
}

test "SONNY-8470: a transaction that is open when a store sync fails cannot commit, but it can abort" {
    var td = try test_support.TestDataDir.init(testing.allocator);
    defer td.deinit();
    const engine = try GraphEngine.create(testing.allocator, td.path, uuid, test_support.testConfig());
    defer engine.close() catch {};
    const id = try addNodes(engine, 1);
    const txn = try engine.beginTxn();
    try engine.putNodeTxn(id, node(2), txn);
    engine.file_manager.test_fail_sync = true;
    try testing.expectError(error.InputOutput, engine.file_manager.syncAll());
    engine.file_manager.test_fail_sync = false;
    try testing.expectError(error.StoreSyncFailed, engine.putNodeTxn(id, node(3), txn));
    try testing.expectError(error.StoreSyncFailed, engine.commitTxn(txn));
    try engine.abortTxn(txn);
    try testing.expectEqual(@as(u64, 1), (try engine.getNode(id)).?.txn_stamp);
}

test "SONNY-8470: after a failed store sync a read never returns the bytes from before the lost write" {
    const a = testing.allocator;
    const count = 3000;
    var cfg: GraphConfig = test_support.testConfig();
    cfg.buffer_pool_pages = 16;
    cfg.buffer_pool_auto_size = false;
    // Whether the updated page has left the pool before the sync fails.
    for ([_]bool{ false, true }) |evicted_before| {
        var td = try test_support.TestDataDir.init(a);
        defer td.deinit();
        const engine = try GraphEngine.create(a, td.path, uuid, cfg);
        defer engine.close() catch {};
        const first = try addNodes(engine, count);
        try engine.checkpoint();

        const file = engine.file_manager.getFile(.nodes).?;
        const synced = try a.alloc(u8, @intCast((try file.stat(io)).size));
        defer a.free(synced);
        try testing.expect(synced.len > 32 * cfg.page_size);
        try testing.expectEqual(synced.len, try file.readPositionalAll(io, synced, 0));

        try engine.putNode(first, node(2));
        if (evicted_before) {
            for (0..count) |i| _ = try engine.getNode(first + i);
        }
        engine.file_manager.test_fail_sync = true;
        try testing.expectError(error.InputOutput, engine.checkpoint());
        engine.file_manager.test_fail_sync = false;
        // The kernel dropped what it could not write.
        try file.writePositionalAll(io, synced, 0);

        for (0..count) |i| {
            if (engine.getNode(first + i)) |rec| {
                const want: u64 = if (i == 0) 2 else 1;
                try testing.expectEqual(want, rec.?.txn_stamp);
            } else |err| {
                try testing.expect(evicted_before);
                try testing.expectEqual(error.StoreSyncFailed, err);
            }
        }
        if (engine.getNode(first)) |rec| {
            try testing.expectEqual(@as(u64, 2), rec.?.txn_stamp);
        } else |err| {
            try testing.expect(evicted_before);
            try testing.expectEqual(error.StoreSyncFailed, err);
        }
    }
}

/// The path of a file in the store's directory.
fn storePath(dir: []const u8, name: []const u8) ![]u8 {
    var gd = try GraphDir.open(testing.allocator, dir, uuid);
    defer gd.deinit();
    return std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ gd.path, name });
}

fn flip(path: []const u8, at: u64) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try file.readPositionalAll(io, &b, at));
    b[0] ^= 0x10;
    try file.writePositionalAll(io, &b, at);
}

test "SONNY-8470: a damaged log record is an error also after a clean close" {
    const a = testing.allocator;
    for ([_]?[32]u8{ null, @splat(7) }) |key| {
        var cfg = test_support.testConfig();
        cfg.encryption_key = key;
        var td = try test_support.TestDataDir.init(a);
        defer td.deinit();
        var first: u64 = 0;
        {
            const engine = try GraphEngine.create(a, td.path, uuid, cfg);
            first = try addNodes(engine, 1);
            for (0..5) |_| _ = try addNodes(engine, 1);
            // The close fails its checkpoint, so the log keeps the commits,
            // and leaves the sidecar that lets the next open skip the scan.
            engine.file_manager.test_fail_sync = true;
            try testing.expectError(error.InputOutput, engine.close());
        }
        const path = try storePath(td.path, "wal/graph.wal");
        defer a.free(path);
        const log = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        defer a.free(log);
        try testing.expect(log.len > 1000);
        // The first record, and two in the middle.
        for ([_]u64{ 30, log.len / 3, log.len / 2 }) |at| {
            try flip(path, at);
            if (GraphEngine.open(a, td.path, uuid, cfg)) |engine| {
                engine.close() catch {};
                return error.TestExpectedError;
            } else |err| try testing.expectEqual(error.WalCorrupted, err);
            try flip(path, at);
            const now = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
            defer a.free(now);
            try testing.expectEqualSlices(u8, log, now);
        }
        const engine = try GraphEngine.open(a, td.path, uuid, cfg);
        defer engine.close() catch {};
        for (0..6) |i| try testing.expect((try engine.getNode(first + i)) != null);
    }
}

/// Two checkpoints with a commit between them and, before the first, an
/// aborted transaction whose log records were numbered but never written.
/// Then the manifest of the second one is damaged.
fn damagedNewestManifest(dir: []const u8, cfg: GraphConfig) !GraphDir.ManifestSlot {
    const a = testing.allocator;
    var newest: GraphDir.ManifestSlot = .a;
    {
        const engine = try GraphEngine.create(a, dir, uuid, cfg);
        defer engine.close() catch {};
        const first = try addNodes(engine, 300);
        // Two are open, so the abort drops the records of the first one
        // instead of logging how to undo them.
        const txn = try engine.beginTxn();
        const other = try engine.beginTxn();
        for (0..300) |i| try engine.putNodeTxn(first + i, node(2), txn);
        try engine.abortTxn(txn);
        try engine.abortTxn(other);
        try testing.expect(engine.wal.current_lsn > engine.wal.currentLsn());
        try engine.checkpoint();
        _ = try addNodes(engine, 1);
        try engine.checkpoint();
        try testing.expectEqual(@as(u64, 0), engine.wal.inner.file_end);
        newest = engine.checkpointer.last_slot;
    }
    const path = try storePath(dir, if (newest == .a) "manifest.a" else "manifest.b");
    defer a.free(path);
    try flip(path, 60);
    return newest;
}

fn expectOlderStateRefused(dir: []const u8, cfg: GraphConfig) !void {
    // Also the second time: the first may not leave anything that hides it.
    for (0..2) |_| {
        if (GraphEngine.open(testing.allocator, dir, uuid, cfg)) |engine| {
            engine.close() catch {};
            return error.TestExpectedError;
        } else |err| try testing.expectEqual(error.DataCorruption, err);
    }
}

test "SONNY-8470: an older manifest is not used when the log it needs was truncated, whatever was aborted before" {
    var td = try test_support.TestDataDir.init(testing.allocator);
    defer td.deinit();
    _ = try damagedNewestManifest(td.path, test_support.testConfig());
    try expectOlderStateRefused(td.path, test_support.testConfig());
}

test "SONNY-8470: an older manifest is not used when the log has lost its last number" {
    var td = try test_support.TestDataDir.init(testing.allocator);
    defer td.deinit();
    _ = try damagedNewestManifest(td.path, test_support.testConfig());
    // An emptied log has its number only in this file, which a crash right
    // after the truncation leaves missing or stale.
    const sidecar = try storePath(td.path, "wal/graph.wal.ckpt");
    defer testing.allocator.free(sidecar);
    try std.Io.Dir.cwd().deleteFile(io, sidecar);
    try expectOlderStateRefused(td.path, test_support.testConfig());
}

test "SONNY-8470: a lost manifest is treated like a damaged one" {
    var td = try test_support.TestDataDir.init(testing.allocator);
    defer td.deinit();
    const newest = try damagedNewestManifest(td.path, test_support.testConfig());
    for ([_][]const u8{ if (newest == .a) "manifest.a" else "manifest.b", "wal/graph.wal.ckpt" }) |name| {
        const path = try storePath(td.path, name);
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().deleteFile(io, path);
    }
    try expectOlderStateRefused(td.path, test_support.testConfig());
}

test "SONNY-8470: a backup that fails leaves the previous one at its path" {
    const a = testing.allocator;
    var td = try test_support.TestDataDir.init(a);
    defer td.deinit();
    try (try GraphEngine.create(a, td.path, uuid, test_support.testConfig())).close();
    var gd = try GraphDir.open(a, td.path, uuid);
    defer gd.deinit();
    const out = try std.fmt.allocPrint(a, "{s}/graph.backup", .{td.path});
    defer a.free(out);

    var backup = Backup.init(a);
    defer backup.deinit();
    _ = try backup.createBackup(&gd, out);
    const before = try std.Io.Dir.cwd().readFileAlloc(io, out, a, .unlimited);
    defer a.free(before);

    // The last file of the archive cannot be read: a directory.
    const last = try storePath(td.path, "indexes/catalog.bin");
    defer a.free(last);
    std.Io.Dir.cwd().deleteFile(io, last) catch |err| if (err != error.FileNotFound) return err;
    try std.Io.Dir.cwd().createDirPath(io, last);
    try testing.expect(std.meta.isError(backup.createBackup(&gd, out)));

    const after = try std.Io.Dir.cwd().readFileAlloc(io, out, a, .unlimited);
    defer a.free(after);
    try testing.expectEqualSlices(u8, before, after);
    // Nothing else is left behind.
    var dir = try std.Io.Dir.cwd().openDir(io, td.path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "graph.backup."));

    try std.Io.Dir.cwd().deleteDir(io, last);
    _ = try backup.createBackup(&gd, out);
}

test "SONNY-8470: every directory a new graph creates is made durable" {
    const a = testing.allocator;
    var td = try test_support.TestDataDir.init(a);
    defer td.deinit();
    // Neither a/ nor a/b/ exists.
    const dir = try std.fmt.allocPrint(a, "{s}/a/b", .{td.path});
    defer a.free(dir);
    graph_dir.test_dir_syncs = 0;
    try (try GraphEngine.create(a, dir, uuid, test_support.testConfig())).close();
    // graphs/, b/, a/ and the directory that holds a/; b/ again.
    try testing.expectEqual(@as(usize, 5), graph_dir.test_dir_syncs);
    graph_dir.test_dir_syncs = 0;
    try (try GraphEngine.create(a, dir, [_]u8{0x86} ** 16, test_support.testConfig())).close();
    try testing.expectEqual(@as(usize, 2), graph_dir.test_dir_syncs);
}
