---
name: mirai-store
description: Content-addressed store of Mirai (package `store`) - chunks, packs, objects, refs,
  commits, sweep, scrub, leases, machine caches. Use when storing or sharing heavy content, building
  a cache or version control on it, or when the store is corrupt, missing data, slow or growing.
---

# Mirai store

`store` (layer 1) imports only `base`, `core` and `std` (including `std/compressor/data`), so game
binaries may link it. It stores BLAKE3-addressed chunks, object trees and refs without interpreting
their payloads; higher layers (Kai, caches, transport) define ref meaning and liveness.

## Map

- Store contracts: [packs & commits](references/store.md#packs-frames-and-commits),
  [locking & reads](references/store.md#root-locking-reads-and-open-files),
  [sweep, leases & scrub](references/store.md#sweep-compaction-leases-and-scrub),
  [cache expiry](references/store.md#caches), and
  [chunking & nodes](references/store.md#chunking-nodes-and-hostile-input).
- Code: one file per topic in `store/`; OS locks and mmap in `store/system_*.odin`. The sweep of
  a machine's store, with its caches, is `store/machine.odin`.
- Users of the store: [asset containers](../mirai-assets/references/formats.md#compression),
  [Kai sync](../mirai-kai/references/sync.md#push),
  [live collaboration](../mirai-editor/references/collaboration.md#what-travels) and
  [Kai](../mirai-kai/SKILL.md) (version control, team server).

## Workflow

1. Open one `Store` per process and share `^Store` across threads (each `Put` and `Object` handle
   is single-threaded).
2. Writers put objects and refs in a batch, then commit once; large streams hash and append on
   worker jobs.
3. Readers open objects by root address and read by group and offset; use `read_index` for bulk
   lookups and an `Object_Scratch` for sequential opens.
4. Long-running owners run `sweep` with their live roots and a budgeted `scrub`; the machine's store
   goes through `machine_sweep`, and programs that open or close it call
   `cook/kai.cache_upkeep`, which expires caches only when that is due (`cache_maintain`; sooner
   with the disk low, never with `MIRAI_CACHE_SWEEP=0`). Holders of
   unreferenced addresses past `GRACE` keep them alive with leases.

## Invariants

- **Layout.** `LAYOUT` fixes the pack, frame, generation, node and FastCDC formats. From Kai v1.0
  (layout 6) a newer store reads every older layout
  ([contract](../../../docs/KAI_FORMAT.md#the-contract)); any other is refused. The store
  of the machine, one for Mirai and the standalone kai, is `$KAI_HOME/store` when set, otherwise
  `~/.kai/store`. If it has another layout, `default_root` selects its `v<layout>` folder and
  leaves the original in place; `machine_root` keeps the machine files that are not packs at the
  shared root. The folder that holds the store is made for its user alone (0700); one that is there
  keeps its permissions.
  An explicit `--store` path is used as is. A project's `.mirai/store` cache rotates to a sibling
  `store.incompatible-*` and starts fresh.
- **Durability.** A commit is durable on success and flushes once; torn tails are ignored.
- **Borrowing.** `read_index` ends before the store closes; an `Object_Scratch` is lent from
  `object_open` until `object_close`.
- **Liveness.** `store` never invents liveness: only refs, OS-locked leases, caller roots and
  `GRACE` keep chunks alive. Ref namespaces and names are lowercase ASCII (`a-z0-9._-`).
- **Lending.** `lender_set` has a store keep the bytes of its chunks of 1 KB or more elsewhere, once
  for several stores (`store.lender_of`), while it still says alone what it holds. Whoever sweeps
  the lender passes what each store has lent (`store.lent`, `Sweep_Options.chunks`).
- **Reserve.** `Sweep_Options.reserve` keeps a file `reserve` that only takes room (`RESERVE`,
  64 MiB, for a machine), which a sweep gives up to compact a full volume.
- **What a sweep did.** `Sweep_Result` counts the bytes that live and those freed, the packs
  compacted and the time, and says why anything stayed (`incomplete_reason`, `skipped`, `busy`).
- **Safety.** Hostile, truncated or corrupt data returns `Error` without crashing; a full volume
  reports `No_Space`.

## Verification

- `store/` is a copy of mirai-engine/kai:
  [change and test it there](../mirai-kai/SKILL.md#change-kai) (`scripts/test.sh store`), then
  `mirai check store` (runs the allocation lint) here.
