// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: what was acknowledged is still there after a failed sync, a
//! damaged file or a crash, or the caller gets an error.

const std = @import("std");
const testing = std.testing;
const GraphEngine = @import("engine.zig").GraphEngine;
const GraphConfig = @import("config.zig").GraphConfig;
const NodeRec = @import("node.zig").NodeRec;
const test_support = @import("testing_support.zig");

const uuid = [_]u8{0x85} ** 16;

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
    const io = std.Io.Threaded.global_single_threaded.io();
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
