# Store internals: packs, locking, sweep, scrub and nodes

## Packs, frames and commits

- Chunks are 1..`CHUNK_MAX` bytes addressed by standard BLAKE3 of their uncompressed bytes. Put
  frames encode with MDC3 when smaller (recording the codec in the frame); nodes stay uncompressed
  so sweep walks them directly. Uncompressed frames return zero-copy slices of the mapped pack.
- Received frames (`chunk_put_frame`, `receive_begin`/`receive_chunk`/`receive_end`) are decoded
  and verified against their address before keeping; invalid frames are refused.
- Each writer appends exclusively to its own pack under an OS file lock (`flock` / `LockFileEx`
  past EOF) until sealing it (with a sorted chunk trailer) at its size limit or close. Threads
  reserve pack ranges under the mutex and write outside it; FastCDC cuts stay ordered on one thread
  while worker jobs hash/append, so single- and multi-threaded puts yield identical objects.
- A commit writes the batch's frames plus a commit frame and flushes once (durable on success).
  Readers stop at the last valid commit frame, ignoring torn tails. Refs are written after the
  chunks they reach; references to chunks in another writer's open pack flush that pack first.
- Duplicates are harmless; a lookup finding a copy older than `GRACE / 4` appends a Touch frame.

## Root locking, reads and open files

- The root `lock` file orders batches (shared lock from first put/ref/scrub/lease until commit)
  against sweeps (exclusive lock; non-blocking unless `Sweep_Options.wait`). Readers take no root
  lock; the shared lock is acquired outside the state mutex so readers never block on another
  process's sweep. Network filesystems are unsupported.
- `Store` state lives on the heap behind one mutex (safe from any thread; a `Put` or `Object` is
  single-threaded). `Store` rescans the root on misses and before `has`, `chunk_has`, `ref_get` and
  ref listing (re-listing packs only when folder mtime changes past `PACKS_SETTLED` or an active
  pack disappears).
- A `Store` caps open pack files at `FILES_MAX` (LRU eviction, never closing its own writer's pack;
  mappings outlive closed FDs; unmapped pack reads hold the mutex).
- On Windows, files open sharing delete and replace/remove use POSIX semantics with brief retries
  on sharing violations.

## Sweep, compaction, leases and scrub

- Only sweep writes a new index generation under the exclusive root lock. It marks live chunks from
  refs, leases, caller roots, and chunks written/touched within `GRACE` (or `Sweep_Options.since`),
  folds dead-writer packs up to their last commit, compacts sparse/small sealed packs into its own
  pack, writes and atomically renames the next generation into `index/`, then moves replaced packs
  to `tmp/gone-*` before deleting. Empty packs of the current generation are removed first so full
  volumes (`No_Space`) can recover. Active live-writer packs are never touched.
- `Sweep_Options.whole` aborts reclamation (`incomplete`) if any root chunk is missing or corrupt.
  `Sweep_Options.reclaim` compacts every sealed pack holding dead chunks immediately (keeping only
  explicitly named roots for its own writer while respecting other writers' `GRACE`).
- Leases (`leases/<id>`) stay OS-locked while the holder process runs regardless of clock/suspend;
  updates atomically rename a new locked file under the shared lock.
- Removed refs persist as tombstones in generations while any open pack might hold an older frame.
- Mappings handed to callers stay alive until the `Store` closes (sweep reports lent-but-deleted
  bytes as held; unlent gone packs close on the next generation read).
- Local reads do not re-hash; `scrub` checks sealed packs at a byte budget and writes Tombstone
  frames for damaged chunks (dropped on next sweep). `Scrub_Options.read_only` writes nothing and
  takes no lock; `unsealed` also checks committed ranges of open packs. Truncated packs error
  without reading past EOF.

## Caches

- Namespaces starting with `store.CACHE_PREFIX` (`cache-`) hold rebuildable results (cook caches,
  thumbnails, peer DDC, and the libraries and shader stages builds keep: `cook/cache.entry_put`,
  [machine caches](../../mirai-projects/references/build.md#machine-caches)). A ref's time is when
  it was set or last read: `cache_get` (and the batched touch of `cook/cache.lookup`) sets a hit
  again once it is `CACHE_TOUCH` (1 h) old.
- One policy (`Cache_Policy`, `cache_refs` oldest first, `cache_expiring`, `cache_forget` in one
  commit that skips refs set again since listing) serves the Kai hub and `asset.store_sweep`: refs
  older than `ttl` go, and once packs use `budget` bytes and the objects read as that much, the
  oldest go until the rest are `CACHE_LOW` (85%) of it.
- The machine sweep (`asset.store_sweep`, run by `mirai kai workspace prune`, `kai.workspace` prune,
  obliterate reclaims and, at most daily, a build closing its store through `cook/kai.sweep`)
  defaults to `asset.MACHINE_CACHE` (14 days, 20 GiB). The engine's machine file overrides it:
  `{"Cache_Settings": {"unused_days": 30, "budget_gib": 50}}` in `.mirai/settings.mirai`
  (`cook/cache.machine_policy`; 0 disables either rule).

## Chunking, nodes and hostile input

- External bytes cut with FastCDC 2020 normalized level 1 (`CHUNK_MIN`, `CHUNK_AVG`, `CHUNK_MAX`);
  the cut algorithm and gear table are fixed by `LAYOUT` and look ahead `CHUNK_MAX` bytes so any
  stream split produces identical chunks with zero per-chunk allocations. Native asset container
  chunks cut at writer boundaries (merging up to `CHUNK_MAX`, splitting larger pieces on
  `CHUNK_MAX` offsets).
- Objects are content-defined B-trees of `Node` chunks (root carries group runs and opaque meta;
  level bounded by `NODE_LEVEL_MAX`). Builders emit data chunks before parent nodes and root last.
  Opening an object with multi-level groups walks leaf nodes once to validate group starts.
- All hostile, truncated or corrupt packs, nodes and generations return `Error` without crashing
  (unreadable packs are skipped; unreadable generations fail open).
