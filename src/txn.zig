// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

const std = @import("std");
const Allocator = std.mem.Allocator;
const wal_mod = @import("wal.zig");
const wal_record = @import("wal_record.zig");
const config_mod = @import("config.zig");
const txn_undo = @import("txn_undo.zig");
const WalManager = wal_mod.WalManager;
const WalRecord = wal_record.WalRecord;
const WalRecordType = wal_record.WalRecordType;
const SyncMode = config_mod.SyncMode;
pub const UndoJournal = txn_undo.UndoJournal;

/// State of a transaction.
pub const TxnState = enum {
    active,
    committed,
    aborted,
};

/// Tracks active transactions and coordinates WAL writes.
///
/// THREADING (SONNY-6558): single-writer. Every method here is reached only
/// from the engine's write paths, which the caller serializes (one writer
/// per engine, see `GraphEngine`). `active_txns`, `journals`,
/// `spare_journal` and the WAL batch and LSN state they drive are NOT
/// locked; `txn_id_mutex` guards only the id counter and does not make
/// `begin` / `commit` / `abort` / `logPageUpdate` safe to call from two
/// threads at once. A caller that needs concurrent writers must serialize
/// them above this type.
pub const TxnManager = struct {
    next_txn_id: u64,
    /// Guards `next_txn_id` only (see THREADING above).
    txn_id_mutex: std.Io.Mutex,
    /// Not locked: single-writer (see THREADING above).
    active_txns: std.AutoHashMap(u64, TxnState),
    wal: *WalManager,
    allocator: Allocator,
    /// Commit durability policy. DEFAULT (`sync_each_commit`) fsyncs the WAL
    /// on every commit; `deferred` skips the per-commit fsync (relaxed
    /// durability — see `config.SyncMode`). Wired from `GraphConfig.sync_mode`
    /// at engine init.
    sync_mode: SyncMode = .sync_each_commit,
    /// SONNY-6529: the undo journal of every active transaction (see
    /// txn_undo.zig). Created at `begin`, freed at `commit` / `abort`;
    /// `takeJournal` hands it to the engine's undoing abort.
    journals: std.AutoHashMapUnmanaged(u64, UndoJournal) = .empty,
    /// One emptied journal kept for the next `begin`, so a transaction's
    /// journaling allocates nothing in the steady state.
    spare_journal: ?UndoJournal = null,
    /// SONNY-6558: run by `commit` once the COMMIT record is written (and
    /// synced under `sync_each_commit`), with the transaction's journal,
    /// before the journal is dropped. The engine frees the overflow chains
    /// the transaction's property writes deferred.
    commit_hook: ?CommitHook = null,
    /// SONNY-6648: told when a transaction becomes active and when it stops
    /// being active (committed or aborted), so the engine's buffer pool keeps
    /// the pages of open transactions off disk (no-steal).
    txn_hook: ?TxnHook = null,

    pub const CommitHook = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, journal: *UndoJournal) void,
    };

    pub const TxnHook = struct {
        ctx: *anyopaque,
        began: *const fn (ctx: *anyopaque) void,
        ended: *const fn (ctx: *anyopaque, txn_id: u64) void,
    };

    fn notifyEnded(self: *TxnManager, txn_id: u64) void {
        if (self.txn_hook) |h| h.ended(h.ctx, txn_id);
    }

    /// Initialize the transaction manager. Defaults to `sync_each_commit`
    /// (per-commit fsync). Callers that opt into a relaxed policy should set
    /// `sync_mode` after init via `initWithSyncMode`.
    pub fn init(allocator: Allocator, wal: *WalManager, start_txn_id: u64) TxnManager {
        return initWithSyncMode(allocator, wal, start_txn_id, .sync_each_commit);
    }

    /// Initialize the transaction manager with an explicit commit sync policy.
    pub fn initWithSyncMode(
        allocator: Allocator,
        wal: *WalManager,
        start_txn_id: u64,
        sync_mode: SyncMode,
    ) TxnManager {
        return TxnManager{
            .next_txn_id = start_txn_id,
            .txn_id_mutex = std.Io.Mutex.init,
            .active_txns = std.AutoHashMap(u64, TxnState).init(allocator),
            .wal = wal,
            .allocator = allocator,
            .sync_mode = sync_mode,
        };
    }

    /// Clean up resources.
    pub fn deinit(self: *TxnManager) void {
        var it = self.journals.valueIterator();
        while (it.next()) |j| j.deinit(self.allocator);
        self.journals.deinit(self.allocator);
        if (self.spare_journal) |*j| j.deinit(self.allocator);
        self.spare_journal = null;
        self.active_txns.deinit();
    }

    /// SONNY-6529: the undo journal of active transaction `txn_id`, or null
    /// when it is not active.
    pub fn journal(self: *TxnManager, txn_id: u64) ?*UndoJournal {
        return self.journals.getPtr(txn_id);
    }

    /// SONNY-6529: remove and return `txn_id`'s journal (the caller owns it
    /// and must `deinit` it). The transaction stays active.
    pub fn takeJournal(self: *TxnManager, txn_id: u64) ?UndoJournal {
        const kv = self.journals.fetchRemove(txn_id) orelse return null;
        return kv.value;
    }

    fn dropJournal(self: *TxnManager, txn_id: u64) void {
        if (self.journals.fetchRemove(txn_id)) |kv| self.recycleJournal(kv.value);
    }

    /// SONNY-6529: give back a journal taken with `takeJournal` (or ended);
    /// it is emptied and kept for the next `begin`, or freed.
    pub fn recycleJournal(self: *TxnManager, journal_in: UndoJournal) void {
        var j = journal_in;
        if (self.spare_journal == null and !j.oversized()) {
            j.reset(self.allocator);
            self.spare_journal = j;
        } else {
            j.deinit(self.allocator);
        }
    }

    /// Begin a new transaction. Writes a BEGIN record to the WAL.
    /// Returns the new transaction ID.
    pub fn begin(self: *TxnManager) !u64 {
        self.txn_id_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        const txn_id = self.next_txn_id;
        self.next_txn_id += 1;
        self.txn_id_mutex.unlock(std.Io.Threaded.global_single_threaded.io());

        var rec = WalRecord{
            .lsn = 0,
            .txn_id = txn_id,
            .record_type = .begin_txn,
            .file_id = 0,
            .page_id = 0,
            .payload = &[_]u8{},
            .checksum = 0,
        };
        _ = try self.wal.appendRecord(&rec);

        // GAP-0900: open a WAL record batch for this txn AFTER its begin_txn
        // record is written. Subsequent page-update records for this txn are
        // collected and flushed in one syscall at commit (see `commit`),
        // preserving this txn's own order: begin_txn, page_update*, commit_txn.
        //
        // The WalManager carries a single batch buffer, so only ONE txn can
        // batch at a time. If another txn already holds the batch (concurrent
        // or spanning txns on the same engine), this txn uses the per-record
        // write path. Its records are then written BEFORE the batched txn's
        // earlier-numbered ones, so the log is not in LSN order across the two
        // txns; recovery orders page images by LSN (SONNY-6473), which keeps
        // the overlap durable.
        self.wal.beginBatch(txn_id) catch |err| switch (err) {
            error.BatchAlreadyOpen => {},
        };
        errdefer self.wal.abortBatchFor(txn_id);

        var fresh = self.spare_journal orelse UndoJournal{};
        self.spare_journal = null;
        // SONNY-6657: this transaction and every one still open overlap.
        if (self.journals.count() != 0) {
            fresh.overlapped = true;
            var it = self.journals.valueIterator();
            while (it.next()) |j| j.overlapped = true;
        }
        self.journals.put(self.allocator, txn_id, fresh) catch |err| {
            self.spare_journal = fresh;
            return err;
        };
        errdefer if (self.journals.fetchRemove(txn_id)) |kv| self.recycleJournal(kv.value);
        try self.active_txns.put(txn_id, .active);
        if (self.txn_hook) |h| h.began(h.ctx);
        return txn_id;
    }

    /// Commit a transaction. Writes a COMMIT record to the WAL.
    ///
    /// Durability depends on `sync_mode`:
    ///   - `sync_each_commit` (DEFAULT): fsync the WAL before returning, so an
    ///     acknowledged commit is crash-durable when this returns
    ///     (NFR-SEC-003 — unchanged behavior).
    ///   - `deferred`: skip the per-commit fsync (relaxed durability). The
    ///     COMMIT record is appended but only reaches stable storage at the
    ///     next durability barrier (checkpoint / clean close); commits since
    ///     the last barrier may be lost on an unclean shutdown. See
    ///     `config.SyncMode.deferred`.
    ///
    /// `error.CommitOutcomeUnknown`: the COMMIT record was written, but its
    /// sync failed. The next open finds the transaction committed or not at
    /// all; until then the log takes nothing more (SONNY-8470). After any
    /// other error it is not committed.
    pub fn commit(self: *TxnManager, txn_id: u64) !void {
        const state = self.active_txns.get(txn_id) orelse return error.TxnNotFound;
        if (state == .committed) return error.TxnAlreadyCommitted;
        if (state == .aborted) return error.TxnAlreadyAborted;
        // SONNY-6659: a refused write left unlogged bytes in memory; only
        // an abort may end this transaction.
        if (self.journals.getPtr(txn_id)) |j| {
            if (j.conflict) return error.WriteConflict;
        }

        // GAP-0900: flush this txn's batched page-update records to the log
        // (one syscall) BEFORE the commit record, preserving on-disk order
        // begin_txn, page_update*, commit_txn. After flush all records are in
        // the OS page cache; the commit record + sync decision below give the
        // same durability as the per-record path. A flush error aborts the
        // commit (the inner log already truncated any partial write).
        try self.wal.flushBatchFor(txn_id);

        var rec = WalRecord{
            .lsn = 0,
            .txn_id = txn_id,
            .record_type = .commit_txn,
            .file_id = 0,
            .page_id = 0,
            .payload = &[_]u8{},
            .checksum = 0,
        };
        _ = try self.wal.appendRecord(&rec);
        switch (self.sync_mode) {
            .sync_each_commit => self.wal.sync() catch |err| {
                std.log.warn("graph-storage: syncing the commit of transaction {d} failed ({s}); its outcome is known after the store is reopened (SONNY-8470)", .{ txn_id, @errorName(err) });
                return error.CommitOutcomeUnknown;
            },
            .deferred => {},
        }

        if (self.commit_hook) |hook| {
            if (self.journals.getPtr(txn_id)) |j| hook.run(hook.ctx, j);
        }
        _ = self.active_txns.remove(txn_id);
        self.dropJournal(txn_id);
        self.notifyEnded(txn_id);
    }

    /// Abort a transaction. Writes an ABORT record to the WAL.
    ///
    /// This only discards the transaction's WAL records; the pages it wrote
    /// stay as they are. `GraphEngine.abortTxn` undoes them first (SONNY-6529)
    /// — engine code ends a transaction that wrote through the engine with
    /// that, not with this.
    pub fn abort(self: *TxnManager, txn_id: u64) !void {
        const state = self.active_txns.get(txn_id) orelse return error.TxnNotFound;
        if (state == .committed) return error.TxnAlreadyCommitted;
        if (state == .aborted) return error.TxnAlreadyAborted;

        // GAP-0900: discard this txn's batched page-update records — a
        // rolled-back txn must leave none of them in the log.
        self.wal.abortBatchFor(txn_id);

        var rec = WalRecord{
            .lsn = 0,
            .txn_id = txn_id,
            .record_type = .abort_txn,
            .file_id = 0,
            .page_id = 0,
            .payload = &[_]u8{},
            .checksum = 0,
        };
        _ = try self.wal.appendRecord(&rec);

        _ = self.active_txns.remove(txn_id);
        self.dropJournal(txn_id);
        self.notifyEnded(txn_id);
    }

    /// `abort` for a transaction whose writes are undone or never were in the
    /// log as committed. If its ABORT record cannot be written, for example
    /// because the disk is full, the transaction ends all the same: recovery
    /// discards one without a COMMIT. Left open, it would keep every later
    /// checkpoint from running. After a failed log sync nothing ends any more
    /// (SONNY-8470).
    pub fn abortUndone(self: *TxnManager, txn_id: u64) !void {
        self.abort(txn_id) catch |err| {
            if (self.wal.failed or !self.isActive(txn_id)) return err;
            std.log.warn("graph-storage: the ABORT record of transaction {d} could not be written ({s}); it ends without one (SONNY-8470)", .{ txn_id, @errorName(err) });
            _ = self.active_txns.remove(txn_id);
            self.dropJournal(txn_id);
            self.notifyEnded(txn_id);
        };
    }

    /// SONNY-6648: transactions that have begun and not ended.
    pub fn activeCount(self: *const TxnManager) usize {
        return self.active_txns.count();
    }

    /// Check if a transaction is currently active.
    pub fn isActive(self: *const TxnManager, txn_id: u64) bool {
        const state = self.active_txns.get(txn_id) orelse return false;
        return state == .active;
    }

    /// Log a page update for an active transaction.
    /// Returns the LSN assigned to this record.
    pub fn logPageUpdate(
        self: *TxnManager,
        txn_id: u64,
        file_id: u8,
        page_id: u64,
        page_data: []const u8,
    ) !u64 {
        const state = self.active_txns.get(txn_id) orelse return error.TxnNotFound;
        if (state != .active) return error.TxnAlreadyCommitted;

        var rec = WalRecord{
            .lsn = 0,
            .txn_id = txn_id,
            .record_type = .page_update,
            .file_id = file_id,
            .page_id = page_id,
            .payload = page_data,
            .checksum = 0,
        };
        return try self.wal.appendRecord(&rec);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

fn setupTestWal(allocator: Allocator, tmp_dir: *std.testing.TmpDir) !WalManager {
    const uuid = [_]u8{0xEE} ** 16;
    return try WalManager.init(allocator, tmp_dir.dir, uuid, 0, .{});
}

test "begin returns incrementing IDs" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var wal = try setupTestWal(allocator, &tmp_dir);
    defer wal.deinit();

    var txn_mgr = TxnManager.init(allocator, &wal, 1);
    defer txn_mgr.deinit();

    const id1 = try txn_mgr.begin();
    const id2 = try txn_mgr.begin();
    const id3 = try txn_mgr.begin();

    try std.testing.expectEqual(@as(u64, 1), id1);
    try std.testing.expectEqual(@as(u64, 2), id2);
    try std.testing.expectEqual(@as(u64, 3), id3);
}

test "commit writes COMMIT record" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var wal = try setupTestWal(allocator, &tmp_dir);
    defer wal.deinit();

    var txn_mgr = TxnManager.init(allocator, &wal, 1);
    defer txn_mgr.deinit();

    const txn_id = try txn_mgr.begin();
    try txn_mgr.commit(txn_id);

    // Read WAL to verify commit record was written
    const records = try wal.readFrom(1, allocator);
    defer {
        for (records) |*r| r.deinit(allocator);
        allocator.free(records);
    }

    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(WalRecordType.begin_txn, records[0].record_type);
    try std.testing.expectEqual(WalRecordType.commit_txn, records[1].record_type);
    try std.testing.expectEqual(txn_id, records[1].txn_id);
}

test "abort writes ABORT record" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var wal = try setupTestWal(allocator, &tmp_dir);
    defer wal.deinit();

    var txn_mgr = TxnManager.init(allocator, &wal, 1);
    defer txn_mgr.deinit();

    const txn_id = try txn_mgr.begin();
    try txn_mgr.abort(txn_id);

    // Read WAL to verify abort record was written
    const records = try wal.readFrom(1, allocator);
    defer {
        for (records) |*r| r.deinit(allocator);
        allocator.free(records);
    }

    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(WalRecordType.begin_txn, records[0].record_type);
    try std.testing.expectEqual(WalRecordType.abort_txn, records[1].record_type);
    try std.testing.expectEqual(txn_id, records[1].txn_id);
}

test "isActive returns true for active, false for committed/aborted" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var wal = try setupTestWal(allocator, &tmp_dir);
    defer wal.deinit();

    var txn_mgr = TxnManager.init(allocator, &wal, 1);
    defer txn_mgr.deinit();

    const txn1 = try txn_mgr.begin();
    const txn2 = try txn_mgr.begin();
    const txn3 = try txn_mgr.begin();

    // All active initially
    try std.testing.expect(txn_mgr.isActive(txn1));
    try std.testing.expect(txn_mgr.isActive(txn2));
    try std.testing.expect(txn_mgr.isActive(txn3));

    // Commit txn1
    try txn_mgr.commit(txn1);
    try std.testing.expect(!txn_mgr.isActive(txn1));
    try std.testing.expect(txn_mgr.isActive(txn2));

    // Abort txn2
    try txn_mgr.abort(txn2);
    try std.testing.expect(!txn_mgr.isActive(txn2));
    try std.testing.expect(txn_mgr.isActive(txn3));

    // Unknown txn
    try std.testing.expect(!txn_mgr.isActive(999));
}

test "logPageUpdate appends page_update record with correct txn_id" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    var wal = try setupTestWal(allocator, &tmp_dir);
    defer wal.deinit();

    var txn_mgr = TxnManager.init(allocator, &wal, 1);
    defer txn_mgr.deinit();

    const txn_id = try txn_mgr.begin();
    const page_data = "page after-image data here";
    const lsn = try txn_mgr.logPageUpdate(txn_id, 3, 42, page_data);

    try std.testing.expect(lsn > 0);

    // GAP-0900: page-update records are batched and become durable at commit.
    // Commit flushes them (preserving order begin_txn, page_update, commit_txn)
    // before reading the WAL back.
    try txn_mgr.commit(txn_id);

    // Read WAL records and verify
    const records = try wal.readFrom(1, allocator);
    defer {
        for (records) |*r| r.deinit(allocator);
        allocator.free(records);
    }

    try std.testing.expectEqual(@as(usize, 3), records.len);
    // First record is BEGIN
    try std.testing.expectEqual(WalRecordType.begin_txn, records[0].record_type);
    // Second record is page_update
    try std.testing.expectEqual(WalRecordType.page_update, records[1].record_type);
    try std.testing.expectEqual(txn_id, records[1].txn_id);
    try std.testing.expectEqual(@as(u8, 3), records[1].file_id);
    try std.testing.expectEqual(@as(u64, 42), records[1].page_id);
    try std.testing.expectEqualStrings(page_data, records[1].payload);
    // Third record is COMMIT
    try std.testing.expectEqual(WalRecordType.commit_txn, records[2].record_type);
}

test {
    std.testing.refAllDecls(@This());
}
