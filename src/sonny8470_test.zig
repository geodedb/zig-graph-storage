// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! SONNY-8470: what the encoders write is what the decoders read, and what a
//! caller learns about a commit whose log sync failed.

const std = @import("std");
const testing = std.testing;
const enc = @import("ordered_encoding.zig");
const Manifest = @import("manifest.zig").Manifest;
const wal_record = @import("wal_record.zig");
const GraphEngine = @import("engine.zig").GraphEngine;
const NodeRec = @import("node.zig").NodeRec;
const test_support = @import("testing_support.zig");

const ints = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -1, 0, 1, std.math.maxInt(i64) - 1, std.math.maxInt(i64) };

test "SONNY-8470: ordered index keys round-trip and keep the order of the values" {
    var prng = std.Random.DefaultPrng.init(8470);
    const r = prng.random();
    const a = testing.allocator;
    for (0..5000) |i| {
        const x = if (i < ints.len) ints[i] else r.int(i64) >> r.int(u6);
        const y = if (i < ints.len) ints[ints.len - 1 - i] else r.int(i64) >> r.int(u6);
        const id = if (i % 7 == 0) std.math.maxInt(u64) else r.int(u64);
        const kx = try enc.encodeOrdered(a, .{ .int = x }, id);
        defer a.free(kx);
        const ky = try enc.encodeOrdered(a, .{ .int = y }, id);
        defer a.free(ky);
        try testing.expectEqual(std.math.order(x, y), std.mem.order(u8, kx, ky));
        const d = try enc.decode(a, kx);
        try testing.expectEqual(x, d.value.int);
        try testing.expectEqual(id, d.node_id);

        const f: f64 = @bitCast(r.int(u64));
        const g: f64 = switch (i) {
            0 => std.math.inf(f64),
            1 => -std.math.inf(f64),
            2 => std.math.floatTrueMin(f64),
            3 => -std.math.floatMax(f64),
            else => @bitCast(r.int(u64)),
        };
        if (!std.math.isNan(f) and !std.math.isNan(g)) {
            const kf = try enc.encodeOrdered(a, .{ .float = f }, id);
            defer a.free(kf);
            const kg = try enc.encodeOrdered(a, .{ .float = g }, id);
            defer a.free(kg);
            try testing.expectEqual(std.math.order(f, g), std.mem.order(u8, kf, kg));
            try testing.expectEqual(f, (try enc.decode(a, kf)).value.float);
        }

        var sb: [12]u8 = undefined;
        for (&sb) |*c| c.* = switch (r.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 0xFF,
            else => r.int(u8),
        };
        const s = sb[0..r.uintAtMost(usize, sb.len)];
        const t = sb[0..r.uintAtMost(usize, sb.len)];
        const ks = try enc.encodeOrdered(a, .{ .string = s }, id);
        defer a.free(ks);
        const kt = try enc.encodeOrdered(a, .{ .string = t }, id);
        defer a.free(kt);
        try testing.expectEqual(std.mem.order(u8, s, t), std.mem.order(u8, ks, kt));
        const ds = try enc.decode(a, ks);
        defer ds.deinit(a);
        try testing.expectEqualSlices(u8, s, ds.value.string);
    }
}

test "SONNY-8470: manifests and log records round-trip" {
    var prng = std.Random.DefaultPrng.init(8471);
    const r = prng.random();
    const a = testing.allocator;
    for (0..500) |i| {
        var m = Manifest{};
        inline for (@typeInfo(Manifest).@"struct".fields) |f| {
            if (comptime std.mem.eql(u8, f.name, "format_version")) continue;
            if (@typeInfo(f.type) == .int) {
                @field(m, f.name) = if (i == 0) std.math.maxInt(f.type) else r.int(f.type);
            }
        }
        r.bytes(&m.graph_uuid);
        for ([_]?[32]u8{ null, @splat(9) }) |key| {
            const bytes = try m.serializeWithKey(a, key);
            defer a.free(bytes);
            try testing.expectEqualDeep(m, try Manifest.deserializeWithKey(a, bytes, key));
        }

        var payload: [200]u8 = undefined;
        r.bytes(&payload);
        var rec = wal_record.WalRecord{
            .lsn = if (i == 0) std.math.maxInt(u64) else r.int(u64),
            .txn_id = if (i == 1) std.math.maxInt(u64) else r.int(u64),
            .record_type = r.enumValue(@FieldType(wal_record.WalRecord, "record_type")),
            .file_id = r.int(@FieldType(wal_record.WalRecord, "file_id")),
            .page_id = if (i == 2) std.math.maxInt(u64) else r.int(u64),
            .payload = payload[0..r.uintAtMost(usize, payload.len)],
            .checksum = 0,
        };
        var buf: [512]u8 = undefined;
        const n = try rec.serializeInto(&buf);
        const got = try wal_record.WalRecord.deserialize(a, buf[0..n]);
        defer got.record.deinit(a);
        rec.checksum = got.record.computeChecksum();
        try testing.expectEqualDeep(rec, got.record);
    }
}

test "SONNY-8470: a commit whose log sync failed has an unknown outcome, and nothing after it succeeds" {
    const uuid = [_]u8{0x84} ** 16;
    const rec = NodeRec{ .out_head = 0, .in_head = 0, .prop_head = 0, .label_head = 0, .label_count = 0, .flags = 0, ._pad = .{ 0, 0, 0, 0 }, .txn_stamp = 1 };
    for ([_]bool{ true, false }) |auto_commit| {
        var td = try test_support.TestDataDir.init(testing.allocator);
        defer td.deinit();
        var first: u64 = 0;
        {
            const engine = try GraphEngine.create(testing.allocator, td.path, uuid, test_support.testConfig());
            var open = true;
            defer if (open) engine.close() catch {};
            first = try engine.allocNode();
            try engine.putNode(first, rec);

            const id = try engine.allocNode();
            if (auto_commit) {
                engine.wal.test_fail_sync = true;
                try testing.expectError(error.CommitOutcomeUnknown, engine.putNode(id, rec));
            } else {
                const txn = try engine.beginTxn();
                try engine.putNodeTxn(id, rec, txn);
                engine.wal.test_fail_sync = true;
                try testing.expectError(error.CommitOutcomeUnknown, engine.commitTxn(txn));
                try testing.expect(std.meta.isError(engine.abortTxn(txn)));
            }
            // The kernel reports the lost write once.
            engine.wal.test_fail_sync = false;
            try testing.expect((try engine.getNode(first)) != null);
            try testing.expect((try engine.getNode(id)) == null);
            try testing.expect(std.meta.isError(engine.putNode(id, rec)));
            try testing.expect(std.meta.isError(engine.beginTxn()));
            try testing.expect(std.meta.isError(engine.checkpoint()));
            try testing.expect(std.meta.isError(engine.checkpointLight()));
            open = false;
            try testing.expect(std.meta.isError(engine.close()));
        }
        const engine = try GraphEngine.open(testing.allocator, td.path, uuid, test_support.testConfig());
        var open = true;
        defer if (open) engine.close() catch {};
        try testing.expect((try engine.getNode(first)) != null);
        const id = try engine.allocNode();
        try engine.putNode(id, rec);
        try engine.checkpoint();
        open = false;
        try engine.close();
    }
}
