# Store contracts

## Packs, frames and commits

- A chunk is addressed by the BLAKE3 of its uncompressed bytes. Data chunks are kept in MDC3 when
  smaller; nodes stay uncompressed so the sweep walks them directly.
- Received frames are decoded and checked against their address before being kept.
- Each writer appends to its own pack under an OS file lock until it seals it. Threads write
  outside the mutex, but cuts stay ordered on one thread, so single- and multi-threaded puts yield
  identical objects.
- Readers stop at the last valid commit frame. Refs are written after the chunks they reach; a
  reference to chunks in another writer's open pack flushes that pack first.
- Duplicates are harmless. A lookup that finds an old copy (`GRACE / 4`) records a touch, which
  renews its grace.

## Root locking, reads and open files

- The root `lock` file orders batches (shared, from the first put, ref, scrub or lease until the
  commit) against sweeps (exclusive; `busy` unless `Sweep_Options.wait`): the sweep cannot reclaim
  a chunk between its lookup and its commit. Readers take no root lock and never block on another
  process's sweep. Network filesystems are unsupported.
- `Store` is safe from any thread. It rescans the root on a miss and before asking for refs or
  presence, so it sees what other processes committed.
- Open pack files are capped (`FILES_MAX`, LRU); mappings outlive closed descriptors.
- On Windows, files open with shared delete and are replaced with POSIX semantics, retrying
  briefly on sharing violations.

## Sweep, compaction, leases and scrub

- Only the sweep writes an index generation, replaced by an atomic rename. It marks from refs,
  leases, caller roots and what was written or touched within `GRACE` (or since
  `Sweep_Options.since`), and compacts sparse and small sealed packs. Packs of a live writer are
  never touched. Empty packs go first, so a full volume can recover.
- `Sweep_Options.dead` names chunks no age, writer or `since` keeps: only a root that reaches them.
- `Sweep_Options.whole` reclaims nothing (`incomplete`) if any root chunk is missing or corrupt.
  `Sweep_Options.reclaim` compacts every sealed pack with dead chunks at once and ignores `GRACE`
  for its own writer, not for others.
- A lease is held by an OS lock while its process runs, whatever the clock or a suspend do.
- Removed refs persist as tombstones while an open pack might hold an older frame.
- Mappings handed to callers stay alive until the `Store` closes; the sweep reports those bytes as
  held.
- Local reads do not re-hash: only `scrub` finds bit rot. It checks sealed packs within a byte
  budget and drops damaged chunks at the next sweep. `Scrub_Options.read_only` writes nothing and
  takes no lock; `unsealed` also checks the committed ranges of open packs.

## Caches

- Namespaces starting with `store.CACHE_PREFIX` (`cache-`) hold rebuildable results: cook caches,
  thumbnails, peer DDC, and the libraries and shader stages that builds keep
  ([machine caches](../../mirai-projects/references/build.md#machine-caches)). A ref's time is when
  it was set or last read (refreshed at most every `CACHE_TOUCH`).
- One policy (`Cache_Policy`) serves the Kai hub and `asset.store_sweep`: refs older than `ttl` go;
  over `budget` bytes, the oldest go until a margin below it is free.
- The machine sweep runs in `mirai kai clean`, in `kai.clean`, when
  obliterate reclaims and, at most daily, in a build closing its store. It defaults to 14 days and
  20 GiB (`asset.MACHINE_CACHE`). The engine's `.mirai/settings.mirai` overrides it:
  `{"Cache_Settings": {"unused_days": 30, "budget_gib": 50}}` (0 disables either rule).

## Chunking, nodes and hostile input

- External bytes are cut with FastCDC 2020 (normalized level 1); the algorithm and its gear table
  are part of `LAYOUT`, and any split of the input stream gives the same chunks. Native asset
  containers cut at the boundaries their writer gives.
- An object is a content-defined B-tree of `Node` chunks; the root carries the group runs and the
  opaque meta. Builders emit data before parents and the root last.
- Unreadable packs are skipped and an unreadable generation fails open; everything else returns
  `Error`.
