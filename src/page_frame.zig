// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

const std = @import("std");
const types = @import("types.zig");

pub const PageId = types.PageId;
pub const FileId = types.FileId;
pub const Lsn = types.Lsn;

/// SONNY-6648: why a dirty frame may not be written to its store file yet.
pub const Hold = enum(u8) {
    /// Writable whenever it is dirty.
    none,
    /// It was dirtied while a transaction was open: it may hold bytes of a
    /// transaction that has not ended. Recovery has no undo, so those bytes
    /// must not reach disk (no-steal). Released when no transaction is open.
    open_txn,
    /// Its transactions committed under `sync_mode = .deferred`, whose
    /// COMMIT records may not be synced yet. Written only after a WAL sync
    /// (`BufferPool.wal_sync_hook`), so disk never holds part of a
    /// transaction the log lost.
    unsynced,
};

/// A buffer pool frame holding one page's data in memory.
pub const PageFrame = struct {
    file_id: FileId,
    page_id: PageId,
    data: [*]u8, // pointer into the buffer pool's contiguous allocation
    page_size: u32, // so we know the slice length
    // PERF-0058 (pin-contention): pin_count is the synchronisation pivot between
    // the lock-free cache-HIT fast path and the structural slow path. EVERY
    // access that can race is atomic: the fast-path pin CAS-increments it
    // (refusing the PIN_EVICTING sentinel), `unpin` @atomicRmw-decrements it, and
    // eviction CAS-claims it 0 -> PIN_EVICTING. Because the pin and the eviction
    // claim are CAS operations on the SAME word, they are totally ordered by that
    // word's modification order (exactly one wins) — that is what makes pin-vs-
    // evict exclusion correct WITHOUT any Dekker/StoreLoad fence. NO access is
    // a plain store (SONNY-6438): a fast-path reader that looked the frame up
    // under its previous identity can CAS-pin it the moment eviction releases
    // it (0), before the slow path republishes it, and then undoes that pin.
    // The slow path therefore publishes its own pin with an atomic +1 (never
    // `= 1`, which would swallow the reader's +1 so its undo steals ours) and
    // eviction releases with an atomic store. See BufferPool.pin (fast path +
    // slow path) / unpin / evictFrame.
    pin_count: u32 = 0,
    // PERF-0058 (pin-contention): clock/second-chance reference bit. The
    // cache-HIT pin path sets this to 1 with a single relaxed atomic store
    // (`@atomicStore(... .monotonic)`) INSTEAD of moving the frame to the LRU
    // head, so concurrent hits no longer serialize on a pool-wide LRU list
    // write. Eviction reads/clears it (under the exclusive `table_lock`) to give
    // recently-touched frames a second chance before reclaiming them. A lost or
    // stale bit only ever costs eviction *quality* (an approximate-LRU victim),
    // never correctness. 0 = not referenced since last eviction sweep; 1 =
    // referenced.
    referenced: u8 = 0,
    dirty: bool = false,
    /// SONNY-6605: flushes that have copied this frame (and cleared `dirty`)
    /// and whose write has not completed: while non-zero the bytes on disk
    /// may still be older than the frame's. SONNY-6632: a flush waits for
    /// it to reach zero before it copies the frame, so writes of a frame land
    /// in copy order (at most one is in flight); a count for the pool-wide
    /// total (`BufferPool.writes_in_flight_total`). Always mutated under the
    /// pool mutex.
    writes_in_flight: u16 = 0,
    loading: bool = false,
    // True while this frame is being torn down for reuse by eviction: its
    // dirty bytes are being flushed to disk with the pool mutex dropped, after
    // which the frame is repurposed for a different page. A frame in this state
    // must NOT be pinned or aliased by a concurrent `pin` of the SAME page (the
    // page is about to disappear) and must NOT be chosen as a victim by another
    // eviction. See BufferPool.evictFrame / pin / isEvictable. Always mutated
    // under the pool mutex.
    evicting: bool = false,
    valid: bool = false, // true if frame contains actual page data (not empty slot)
    /// SONNY-6648: see `Hold`. A held frame is neither evicted nor flushed.
    /// Always mutated under the pool mutex.
    hold: Hold = .none,
    lsn: Lsn = 0,
    /// The `BufferPool.write_epoch` in which this frame's bytes last went to
    /// the store file; 0 when it was loaded from synced bytes. Under the pool
    /// mutex.
    write_epoch: u64 = 0,
    // LRU doubly-linked list pointers (index-based, not pointer-based)
    lru_prev: ?u32 = null, // index into frames array
    lru_next: ?u32 = null, // index into frames array

    /// Get the page data as a slice.
    pub fn dataSlice(self: *const PageFrame) []u8 {
        return self.data[0..self.page_size];
    }

    /// SONNY-6605: the page's bytes on disk may be older than this frame's.
    /// Caller holds the pool mutex.
    pub fn newerThanDisk(self: *const PageFrame) bool {
        return @atomicLoad(bool, &self.dirty, .acquire) or self.writes_in_flight != 0;
    }

    /// Check if this frame can be evicted (unpinned).
    ///
    /// A frame already being torn down by another eviction (`evicting`) is not
    /// a valid victim: a second concurrent eviction must skip it so it never
    /// flushes/repurposes a frame whose teardown is already in flight.
    ///
    /// PERF-0058: pin_count is read atomically. The eviction claim then re-checks
    /// it with a CAS(0 -> PIN_EVICTING), so even if a fast-path pin increments it
    /// between this scan and the claim, the claim fails and eviction aborts — this
    /// load only needs to be correct, not exclusive, so the atomic suffices.
    ///
    /// SONNY-6648: a held frame (`hold != .none`) is not evictable either.
    pub fn isEvictable(self: *const PageFrame) bool {
        return @atomicLoad(u32, &self.pin_count, .acquire) == 0 and
            self.valid and !self.loading and !self.evicting and self.hold == .none;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

test "PageFrame dataSlice returns correct length" {
    var buf: [4096]u8 = undefined;
    @memset(&buf, 0xAB);

    var frame = PageFrame{
        .file_id = .nodes,
        .page_id = 0,
        .data = &buf,
        .page_size = 4096,
    };

    const slice = frame.dataSlice();
    try testing.expectEqual(@as(usize, 4096), slice.len);
    try testing.expectEqual(@as(u8, 0xAB), slice[0]);
    try testing.expectEqual(@as(u8, 0xAB), slice[4095]);
}

test "PageFrame isEvictable returns true when unpinned and valid" {
    var buf: [4096]u8 = undefined;
    var frame = PageFrame{
        .file_id = .nodes,
        .page_id = 0,
        .data = &buf,
        .page_size = 4096,
        .pin_count = 0,
        .valid = true,
    };

    try testing.expect(frame.isEvictable());
}

test "PageFrame isEvictable returns false when pinned" {
    var buf: [4096]u8 = undefined;
    var frame = PageFrame{
        .file_id = .nodes,
        .page_id = 0,
        .data = &buf,
        .page_size = 4096,
        .pin_count = 1,
        .valid = true,
    };

    try testing.expect(!frame.isEvictable());
}

test "PageFrame isEvictable returns false when not valid" {
    var buf: [4096]u8 = undefined;
    var frame = PageFrame{
        .file_id = .nodes,
        .page_id = 0,
        .data = &buf,
        .page_size = 4096,
        .pin_count = 0,
        .valid = false,
    };

    try testing.expect(!frame.isEvictable());
}

test "PageFrame default values" {
    var buf: [4096]u8 = undefined;
    const frame = PageFrame{
        .file_id = .nodes,
        .page_id = 42,
        .data = &buf,
        .page_size = 4096,
    };

    try testing.expectEqual(@as(u32, 0), frame.pin_count);
    try testing.expect(!frame.dirty);
    try testing.expect(!frame.loading);
    try testing.expect(!frame.valid);
    try testing.expectEqual(@as(Lsn, 0), frame.lsn);
    try testing.expectEqual(@as(?u32, null), frame.lru_prev);
    try testing.expectEqual(@as(?u32, null), frame.lru_next);
}

test {
    std.testing.refAllDecls(@This());
}
