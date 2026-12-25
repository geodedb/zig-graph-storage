// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: an index that is loaded has every write that recovery replayed,
//! and one that cannot be loaded is reported.

const std = @import("std");
const testing = std.testing;
const alloc = testing.allocator;
const GraphEngine = @import("engine.zig").GraphEngine;
const LogLevel = @import("config.zig").LogLevel;
const test_support = @import("testing_support.zig");

const uuid = [_]u8{0x88} ** 16;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd();

fn addNode(eng: *GraphEngine, label: u32, value: i64) !u64 {
    const txn = try eng.beginTxn();
    const id = try eng.allocNode();
    var rec = test_support.emptyNode(1);
    rec.prop_head = try eng.putPropertyTxn(0, "k", .{ .int = value }, txn);
    try eng.putNodeTxn(id, rec, txn);
    try eng.addLabelTxn(id, label, txn);
    try eng.commitTxn(txn);
    return id;
}

/// The files as a process that dies now leaves them.
fn copyFiles(from: []const u8, to: []const u8) !void {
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

test "SONNY-8470: a property index has the writes that recovery replayed" {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    const data = try std.fs.path.join(alloc, &.{ td.path, "live" });
    defer alloc.free(data);
    const crashed = try std.fs.path.join(alloc, &.{ td.path, "crashed" });
    defer alloc.free(crashed);
    var ids: [3]u64 = undefined;
    {
        const eng = try GraphEngine.create(alloc, data, uuid, test_support.testConfig());
        defer eng.close() catch {};
        const label = try eng.getOrAssignLabel("L");
        ids[0] = try addNode(eng, label, 10);
        try eng.createPropertyIndex(label, "k");
        try eng.checkpoint();
        ids[1] = try addNode(eng, label, 11);
        try copyFiles(data, crashed);
    }
    // The second time the index comes from the files again; the third one
    // follows a session that wrote and was closed.
    for (0..3) |round| {
        const eng = try GraphEngine.open(alloc, crashed, uuid, test_support.testConfig());
        errdefer std.debug.print("round {d}\n", .{round});
        const label = try eng.getOrAssignLabel("L");
        errdefer eng.close() catch {};
        for (ids[0..if (round < 2) 2 else 3], 0..) |id, i| {
            try testing.expectEqual(@as(?u64, id), try eng.lookupPropertyIndex(label, "k", .{ .int = 10 + @as(i64, @intCast(i)) }));
        }
        // Rebuilt only after the crash.
        try testing.expectEqual(round == 0, eng.property_catalog_dirty);
        if (round == 1) ids[2] = try addNode(eng, label, 12);
        try eng.close();
    }
}

test "SONNY-8470: property indexes without a readable stamp are rebuilt" {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    var stamp: []u8 = undefined;
    var id: u64 = 0;
    {
        const eng = try GraphEngine.create(alloc, td.path, uuid, test_support.testConfig());
        defer eng.close() catch {};
        const label = try eng.getOrAssignLabel("L");
        id = try addNode(eng, label, 10);
        try eng.createPropertyIndex(label, "k");
        stamp = try std.fs.path.join(alloc, &.{ eng.graph_dir.path, "propidx.stamp" });
    }
    defer alloc.free(stamp);
    for (0..3) |how| {
        switch (how) {
            // As a version without the stamp leaves it.
            0 => try cwd.deleteFile(io, stamp),
            1 => try cwd.writeFile(io, .{ .sub_path = stamp, .data = "" }),
            else => try cwd.writeFile(io, .{ .sub_path = stamp, .data = &@as([36]u8, @splat(1)) }),
        }
        const eng = try GraphEngine.open(alloc, td.path, uuid, test_support.testConfig());
        defer eng.close() catch {};
        try testing.expect(eng.property_catalog_dirty);
        const label = try eng.getOrAssignLabel("L");
        try testing.expectEqual(@as(?u64, id), try eng.lookupPropertyIndex(label, "k", .{ .int = 10 }));
    }
}

var warnings: usize = 0;

fn onLog(level: LogLevel, msg: []const u8) void {
    if (level == .warn and std.mem.indexOf(u8, msg, "ordered_propidx.snap") != null) warnings += 1;
}

test "SONNY-8470: ordered indexes that cannot be loaded are reported" {
    var td = try test_support.TestDataDir.init(alloc);
    defer td.deinit();
    var cfg = test_support.testConfig();
    cfg.log_fn = onLog;
    var path: []u8 = undefined;
    {
        const eng = try GraphEngine.create(alloc, td.path, uuid, cfg);
        defer eng.close() catch {};
        const label = try eng.getOrAssignLabel("L");
        _ = try addNode(eng, label, 10);
        try eng.createOrderedIndex(label, "k");
        path = try std.fs.path.join(alloc, &.{ eng.graph_dir.path, "ordered_propidx.snap" });
    }
    defer alloc.free(path);
    const good = try cwd.readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(good);
    for ([_][]const u8{ good, good[0 .. good.len - 1], "" }, [_]usize{ 0, 1, 1 }) |data, want| {
        try cwd.writeFile(io, .{ .sub_path = path, .data = data });
        warnings = 0;
        try (try GraphEngine.open(alloc, td.path, uuid, cfg)).close();
        try testing.expectEqual(want, warnings);
    }
}
