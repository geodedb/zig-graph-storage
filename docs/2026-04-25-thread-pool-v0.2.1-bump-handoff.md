# Handoff — bump thread_pool dep to v0.2.1, revert submitter-queue workaround

**Date:** 2026-04-25
**Origin:** thread-pool v0.2.1 release notify (commit `3a06f01`)
**Companion:** `2026-04-25-shared-engine-thread-pool.md` (Phase 1 design — already implemented at HEAD `5ead31b`)
**Status:** ACTIONABLE — single bump + single test edit + a verification run

---

## Context

thread-pool v0.2.1 was released with the fix:

> `fix(submitter): special-case max_submitter_queues=64 in free-mask init`
> commit `3a06f01`, plus 3 regression tests, version bump 0.2.0 → 0.2.1.

The 64-slot edge case was the reason graph-storage Phase 1 Task 5
sized the test pool at `max_submitter_queues = 32` (in
`src/sharded_engine_test.zig:381`) instead of the documented maximum
`64`. With v0.2.1 in, the workaround can revert.

`SHARD_COUNT` is `16` so production code paths in
`src/sharded_engine.zig:125` and `:187` already pass
`max_submitter_queues = SHARD_COUNT = 16` — they were never affected
by the 64-slot bug. This is purely a test-side cleanup.

---

## Action checklist

### 1. Bump `thread_pool` dep

In `build.zig.zon` (currently pinned at `ee8440f6...`):

```diff
 .thread_pool = .{
-    .url = "git+https://gitlab.com/devnw/zig/thread-pool.git#ee8440f69012cad49fa1d5f22fe18c68f944d9ab",
-    .hash = "thread_pool-0.2.0-11B1Bj_edQCU0Y_-zzOoXuytAgqEkDkfuw2nB-YxUmEL",
+    .url = "git+https://gitlab.com/devnw/zig/thread-pool.git#3a06f01<full-hash-when-bumped>",
+    .hash = "<recompute via zig fetch>",
 },
```

Easiest path:

```bash
zig fetch --save=thread_pool 'git+https://gitlab.com/devnw/zig/thread-pool.git#3a06f01<full>'
```

(Use the full commit hash from the v0.2.1 tag in
`gitlab.com/devnw/zig/thread-pool` — locally available at
`~/src/devnw/zig/thread-pool` HEAD if the sibling clone is up-to-date.)

### 2. Revert the test workaround

`src/sharded_engine_test.zig:381` — change `32` back to the documented
maximum `64`:

```diff
     var caller_pool = try tp.ThreadPool.init(testing.allocator, .{
         .scheduler_variant = .work_stealing,
-        .max_submitter_queues = 32,
+        .max_submitter_queues = 64,
         .max_threads = 4,
     });
```

The test exists to lock the `external_thread_pool` propagation contract
(see commit `390f336`); the queue-count is incidental. `64` matches
the published cap (`zig-pkg/thread_pool-0.2.0-.../src/types.zig:230`,
`pool.zig:496-501`) and exercises the fixed code path — keeping it at
`32` would leave the new fix unexercised.

### 3. Verify

```bash
zig build test --summary all 2>&1 | tee /tmp/gs-test-after-bump.log
```

Pass criteria:

- `engine_test.zig` — all tests including the borrowed-pool lifecycle
  tests added in commit `c2ad1e6` (Phase 1 Task 4)
- `sharded_engine_test.zig` — including the propagation contract test
  at line 373 with the reverted `64` queue count
- The 16-shard concurrent-checkpoint stress test from commit `5ead31b`

If a test now fails on `64` that previously passed at `32`, the v0.2.1
fix did not actually land in the resolved hash — re-check the dep URL.

### 4. CHANGELOG entry (graph-storage)

Suggested:

```markdown
## [0.2.x] — 2026-04-25

### Changed
- Bumped `thread_pool` dep from 0.2.0 to 0.2.1 (commit `3a06f01`),
  picking up the `max_submitter_queues=64` free-mask init fix.
- Reverted the `sharded_engine_test.zig` `max_submitter_queues = 32`
  workaround back to the documented maximum `64`. The test now
  exercises the fixed code path.
```

### 5. Commit

One commit, scoped to the dep bump + test revert + CHANGELOG line.

```bash
git add build.zig.zon src/sharded_engine_test.zig CHANGELOG.md
git commit -m "deps(thread_pool): bump 0.2.0 → 0.2.1; revert 32→64 test workaround

Picks up the max_submitter_queues=64 free-mask init fix from
thread-pool 3a06f01. Reverts the sharded_engine_test.zig workaround
that capped queue count at 32 to dodge the bug.

Production code paths (src/sharded_engine.zig:125, :187) use
max_submitter_queues = SHARD_COUNT = 16 and were never affected.
This is test-only cleanup that exercises the fixed code path."
```

---

## Origin context

Source notify (verbatim from upstream pipeline summary 2479802566 on
`01b5a80`, 2026-04-25):

> Downstream notify: devnw/zig/graph-storage Phase 1 Task 5 can now
> revert its `max_submitter_queues = 32` workaround back to the
> documented `64` once it bumps the thread_pool dep hash to v0.2.1.

The thread-pool v0.2.1 release passed 22 jobs / 0 hard failures in CI
(TSan + cross-platform unit/stress + benchmark-regression all green;
soft failures isolated to a separate Windows runner $env:TEMP race in
`devnw/ci-catalog`).

## Out of scope

- The geode side of this chain. Geode currently consumes graph-storage
  via `build.zig.zon#5ead31b` and does not directly pin thread_pool
  in a way that bypasses graph-storage's transitive resolution. After
  graph-storage commits this bump, geode picks it up the next time it
  bumps graph-storage. No geode-side action required for the v0.2.1
  fix specifically.
- Geode's own `external_thread_pool` adoption (single server-lifetime
  pool injected into every `ShardedGraphEngine.create/open` call site)
  remains a separate, optional follow-up — see
  `2026-04-25-shared-engine-thread-pool.md` §6 and the geode-side
  `docs/performance/2026-04-25-shared-stream-pool/upstream-handoff.md`.
