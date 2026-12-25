// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: a backup that is reported as good restores the whole graph, or
//! the restore says why not.

const std = @import("std");
const testing = std.testing;
const alloc = testing.allocator;
const GraphEngine = @import("engine.zig").GraphEngine;
const ShardedGraphEngine = @import("sharded_engine.zig").ShardedGraphEngine;
const SHARD_COUNT = @import("shard_count.zig").SHARD_COUNT;
const Backup = @import("backup.zig").Backup;
const EdgeEntry = @import("edge.zig").EdgeEntry;
const file_manager = @import("file_manager.zig");
const engine_persist = @import("engine_persist.zig");
const test_support = @import("testing_support.zig");

const uuid = [_]u8{0x86} ** 16;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd();

fn join(parts: []const []const u8) ![]u8 {
    return std.fs.path.join(alloc, parts);
}

/// The names in an archive. Owned, as is each name.
fn archiveNames(path: []const u8) !std.ArrayList([]u8) {
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    var names: std.ArrayList([]u8) = .empty;
    errdefer freeNames(&names);
    var count: [4]u8 = undefined;
    _ = try file.readPositionalAll(io, &count, 22);
    var pos: u64 = 26;
    for (0..std.mem.readInt(u32, &count, .little)) |_| {
        var len: [2]u8 = undefined;
        _ = try file.readPositionalAll(io, &len, pos);
        const name = try alloc.alloc(u8, std.mem.readInt(u16, &len, .little));
        errdefer alloc.free(name);
        _ = try file.readPositionalAll(io, name, pos + 2);
        var size: [8]u8 = undefined;
        _ = try file.readPositionalAll(io, &size, pos + 2 + name.len);
        pos += 2 + name.len + 8 + std.mem.readInt(u64, &size, .little);
        try names.append(alloc, name);
    }
    return names;
}

fn freeNames(names: *std.ArrayList([]u8)) void {
    for (names.items) |n| alloc.free(n);
    names.deinit(alloc);
}

fn has(names: []const []u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn restore(archive: []const u8, target: []const u8, id: [16]u8) !void {
    var bk = Backup.init(alloc);
    bk.setExpectedGraphUuid(id);
    bk.enableLegacyV1Restore();
    try bk.restoreBackup(archive, target);
}

/// What an archive from before 0.4.34 does not hold.
fn dropIncoming(dir: []const u8) !void {
    for ([_][]const u8{ "adj_in_remote.store", "adj_in_dir.store", "edges_exist.idx" }) |name| {
        const path = try join(&.{ dir, name });
        defer alloc.free(path);
        cwd.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    }
}

fn lessByEdge(_: void, a: EdgeEntry, b: EdgeEntry) bool {
    return a.edge_id < b.edge_id;
}

fn expectSameEdges(want: []EdgeEntry, got: []EdgeEntry) !void {
    std.mem.sort(EdgeEntry, want, {}, lessByEdge);
    std.mem.sort(EdgeEntry, got, {}, lessByEdge);
    try testing.expectEqualSlices(EdgeEntry, want, got);
}

test "SONNY-8470: every file of a graph is in its backup or rebuilt without it" {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    const archive = try join(&.{ td.path, "g.geob" });
    defer alloc.free(archive);
    const src = try join(&.{ td.path, "src" });
    defer alloc.free(src);
    const dst = try join(&.{ td.path, "dst" });
    defer alloc.free(dst);

    var a: u64 = 0;
    var b: u64 = 0;
    var dir_path: []u8 = undefined;
    {
        const eng = try GraphEngine.create(alloc, src, uuid, test_support.testConfig());
        defer eng.close() catch {};
        dir_path = try alloc.dupe(u8, eng.graph_dir.path);
        errdefer alloc.free(dir_path);
        const label = try eng.getOrAssignLabel("L");
        a = try eng.allocNode();
        b = try eng.allocNode();
        for ([_]u64{ a, b }, 0..) |id, i| {
            const txn = try eng.beginTxn();
            var rec = test_support.emptyNode(1);
            rec.prop_head = try eng.putPropertyTxn(0, "k", .{ .int = @intCast(i) }, txn);
            try eng.putNodeTxn(id, rec, txn);
            try eng.addLabelTxn(id, label, txn);
            try eng.commitTxn(txn);
        }
        _ = try eng.addEdgeColocated(a, b, 7);
        try eng.createPropertyIndex(label, "k");
        try eng.createOrderedIndex(label, "k");
        try eng.checkpoint();
    }
    defer alloc.free(dir_path);
    const target = try join(&.{ dst, dir_path[src.len + 1 ..] });
    defer alloc.free(target);
    {
        var gd = try @import("graph_dir.zig").GraphDir.open(alloc, src, uuid);
        defer gd.deinit();
        var bk = Backup.init(alloc);
        _ = try bk.createBackup(&gd, archive);
    }

    var names = try archiveNames(archive);
    defer freeNames(&names);
    for (file_manager.FILE_NAMES) |name| {
        errdefer std.debug.print("not in the archive: {s}\n", .{name});
        try testing.expect(has(names.items, name));
    }
    // A file this test does not know fails it: archive it, or show below that
    // an open without it rebuilds it.
    var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        errdefer std.debug.print("neither archived nor rebuilt: {s}\n", .{entry.name});
        // The restore makes an empty log with the graph's identity.
        if (std.mem.eql(u8, entry.name, "wal")) continue;
        const rebuilt = std.mem.eql(u8, entry.name, "prop_rev.idx") or std.mem.eql(u8, entry.name, "propidx.stamp") or std.mem.endsWith(u8, entry.name, ".btree");
        try testing.expect(rebuilt != has(names.items, entry.name));
    }

    try cwd.createDirPath(io, target);
    try restore(archive, target, uuid);
    const eng = try GraphEngine.open(alloc, dst, uuid, test_support.testConfig());
    defer eng.close() catch {};
    const label = try eng.getOrAssignLabel("L");
    try testing.expectEqual(@as(?u64, b), try eng.lookupPropertyIndex(label, "k", .{ .int = 1 }));
    try testing.expect(eng.hasOrderedIndex(label, "k"));
    // The owner of a property chain comes from prop_rev.idx.
    try eng.ensureDerivedHydrated();
    try testing.expectEqual(b, eng.prop_rev_index.owner((try eng.getNode(b)).?.prop_head).?.node);
    var buf: [2]u64 = undefined;
    try testing.expectEqual(@as(usize, 1), (try eng.probeEdge(a, 7, b, &buf)).len);
}

/// Edges in, before the backup and after the restore, over every shard.
fn roundTripSharded(old_archive: bool) !void {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    const cfg = test_support.testConfig();
    var nodes: [SHARD_COUNT * 2]u64 = undefined;
    var want: [nodes.len][]EdgeEntry = undefined;
    var filled: usize = 0;
    defer for (want[0..filled]) |w| alloc.free(w);
    var dirs: [SHARD_COUNT][]u8 = undefined;
    var ids: [SHARD_COUNT][16]u8 = undefined;
    var named: usize = 0;
    defer for (dirs[0..named]) |d| alloc.free(d);
    {
        const eng = try ShardedGraphEngine.create(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        for (&nodes, 0..) |*n, i| {
            n.* = try eng.shards[i % SHARD_COUNT].allocNode();
            try eng.putNode(n.*, test_support.emptyNode(1));
        }
        for (nodes, 0..) |from, i| {
            for (nodes[0..5], 0..) |to, j| {
                if (i != j) _ = try eng.addEdgeColocatedWithPublicId(from, to, @intCast(1 + j % 2), 1000 * i + j + 1);
            }
        }
        for (nodes, 0..) |n, i| {
            want[i] = try eng.expandIn(n, null, alloc);
            filled += 1;
        }
        for (eng.shards, 0..) |s, i| {
            dirs[i] = try alloc.dupe(u8, s.graph_dir.path);
            ids[i] = s.graph_uuid;
            named += 1;
        }
    }
    for (dirs, ids) |dir, id| {
        const archive = try std.fmt.allocPrint(alloc, "{s}.geob", .{dir});
        defer alloc.free(archive);
        var bk = Backup.init(alloc);
        _ = try bk.createBackup(&.{ .allocator = alloc, .path = dir, .graph_uuid = id }, archive);
        try cwd.deleteTree(io, dir);
        try cwd.createDirPath(io, dir);
        try restore(archive, dir, id);
        if (old_archive) try dropIncoming(dir);
    }
    for (0..2) |_| {
        const eng = try ShardedGraphEngine.open(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        for (nodes, 0..) |n, i| {
            const got = try eng.expandIn(n, null, alloc);
            defer alloc.free(got);
            try expectSameEdges(want[i], got);
        }
    }
}

test "SONNY-8470: a restored graph has its incoming edges" {
    try roundTripSharded(false);
}

test "SONNY-8470: an archive without the incoming edges restores a graph that rebuilds them" {
    try roundTripSharded(true);
}

/// More than 64 pages of incoming chains and of their directory.
fn roundTripLarge(old_archive: bool) !void {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    const archive = try join(&.{ td.path, "g.geob" });
    defer alloc.free(archive);
    var cfg = test_support.testConfig();
    cfg.buffer_pool_pages = 1024;
    // The destinations are nodes of another shard: this engine has no record.
    cfg.base_shard_index = 1;
    const sources = 80;
    const degree = 120;
    // A 4 KiB page of the directory holds 508 heads: a page for each.
    const step = SHARD_COUNT * 500;
    var dir: []u8 = undefined;
    {
        const eng = try GraphEngine.create(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        dir = try alloc.dupe(u8, eng.graph_dir.path);
        errdefer alloc.free(dir);
        for (0..sources) |_| {
            const f = try eng.allocNode();
            const txn = try eng.beginTxn();
            try eng.putNodeTxn(f, test_support.emptyNode(1), txn);
            for (0..degree) |d| {
                _ = try eng.addEdgeColocatedTxnWithPublicId(f, d * step, 3, txn, f * 1000 + d + 1);
            }
            try eng.commitTxn(txn);
        }
        try testing.expect(eng.free_space_in_idx.allocatedCount() > 64);
        try testing.expect(eng.free_space_in_dir.allocatedCount() > 64);
    }
    defer alloc.free(dir);
    var bk = Backup.init(alloc);
    _ = try bk.createBackup(&.{ .allocator = alloc, .path = dir, .graph_uuid = uuid }, archive);
    try cwd.deleteTree(io, dir);
    try cwd.createDirPath(io, dir);
    try restore(archive, dir, uuid);
    if (old_archive) try dropIncoming(dir);

    // One transaction cannot hold all pages of the rebuild.
    cfg.buffer_pool_pages = 128;
    cfg.buffer_pool_auto_size = false;
    for (0..2) |_| {
        const eng = try GraphEngine.open(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        for (0..degree) |d| {
            var it = try eng.expandInRemoteIter(d * step, null);
            defer it.deinit();
            var seen = std.StaticBitSet((sources + 1) * SHARD_COUNT).initEmpty();
            while (try it.next()) |e| {
                try testing.expectEqual(e.neighbor * 1000 + d + 1, e.public_id);
                try testing.expectEqual(@as(u32, 3), e.rel_type);
                try testing.expect(!seen.isSet(e.neighbor));
                seen.set(e.neighbor);
            }
            try testing.expectEqual(@as(usize, sources), seen.count());
        }
    }
}

test "SONNY-8470: a restored graph has its incoming edges, more than 64 pages of them" {
    try roundTripLarge(false);
}

test "SONNY-8470: more than 64 pages of incoming edges are rebuilt when the archive lacks them" {
    try roundTripLarge(true);
}

test "SONNY-8470: an interrupted rebuild of the incoming edges is done again" {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    defer engine_persist.test_crash_in_edges = false;
    const cfg = test_support.testConfig();
    var ids: [2]u64 = undefined;
    var dir: []u8 = undefined;
    {
        const eng = try GraphEngine.create(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        dir = try alloc.dupe(u8, eng.graph_dir.path);
        for (&ids) |*id| {
            id.* = try eng.allocNode();
            try eng.putNode(id.*, test_support.emptyNode(1));
        }
        _ = try eng.addEdgeColocated(ids[0], ids[1], 7);
    }
    defer alloc.free(dir);
    try dropIncoming(dir);
    engine_persist.test_crash_in_edges = true;
    try testing.expectError(error.TestCrashInjected, GraphEngine.open(alloc, td.path, uuid, cfg));
    engine_persist.test_crash_in_edges = false;
    const marker = try join(&.{ dir, "in_edges.rebuild" });
    defer alloc.free(marker);
    try cwd.access(io, marker, .{});
    // What the first attempt had not written.
    const store = try join(&.{ dir, "adj_in_dir.store" });
    defer alloc.free(store);
    {
        const f = try cwd.openFile(io, store, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, &([_]u8{0} ** 4096), 0);
    }
    const eng = try GraphEngine.open(alloc, td.path, uuid, cfg);
    defer eng.close() catch {};
    var it = try eng.expandInRemoteIter(ids[1], null);
    defer it.deinit();
    try testing.expectEqual(ids[0], (try it.next()).?.neighbor);
    try testing.expectEqual(null, try it.next());
    try testing.expectError(error.FileNotFound, cwd.access(io, marker, .{}));
}
