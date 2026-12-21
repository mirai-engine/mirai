---
name: mirai-store
description: Mirai machine-wide content-addressed store (the `store` package) - chunks in
  append-only packs, objects as trees of chunks read by group and offset, refs, commits and
  batches, index generations, the root's lock between batches and the sweep that compacts packs,
  the scrub, leases, open pack files and the default root. Use when storing or sharing heavy
  content between projects, building a derived data cache or version control on top of it, or
  diagnosing a corrupt, missing, slow or growing store.
---

# Mirai store

`store` (layer 1) imports only `base`, `core` and `std` (including `std/compressor/data`), so game
binaries may link it. It stores BLAKE3-addressed chunks, object trees and refs without interpreting
their payloads; higher layers (Kai, caches, transport) define ref meaning and liveness.

## Map

- Store internals: [packs & commits](references/store.md#packs-frames-and-commits),
  [locking & reads](references/store.md#root-locking-reads-and-open-files),
  [sweep, leases & scrub](references/store.md#sweep-compaction-leases-and-scrub),
  [cache expiry](references/store.md#caches), and
  [chunking & nodes](references/store.md#chunking-nodes-and-hostile-input).
- Source files: `store/store.odin` (root/layout/errors), `store/system_*.odin` (OS locks/mmap),
  `store/chunk.odin` + `store/node.odin` (chunking/trees), `store/pack.odin` (packs/commits),
  `store/index.odin` (generations/FDs), `store/object.odin` + `store/refs.odin` + `store/codec.odin`
  (I/O/MDC3), `store/sweep.odin` + `store/leases.odin` (GC/scrub/leases), `store/cache.odin`
  (cache refs: touch, TTL/budget expiry).
- Asset GC wrapper (`asset.store_sweep`), MDC3 codec, and network transport:
  `asset/collect.odin`, [assets compression](../mirai-assets/references/formats.md#compression),
  [Kai sync](../mirai-kai/references/sync.md#push) and
  [editor live collaboration](../mirai-editor/references/collaboration.md#what-travels).
- Version control, org server and build cache on top of `store`: [Kai](../mirai-kai/SKILL.md).

## Workflow

1. Open one `Store` per process and share `^Store` across threads (individual `Put` and `Object`
   handles are single-threaded).
2. Writers put objects (plain bytes or native asset container groups) and refs in a batch, then
   commit once; large streams parallelize hashing/appending on worker jobs.
3. Readers open objects by root address and read by group/offset (`read_index` borrows the index
   for bulk passes; `Object_Scratch` reuses `CHUNK_MAX` read buffers across sequential opens).
4. Long-running owners run `sweep` (passing live roots; `busy` if a batch or sweep is active unless
   `Sweep_Options.wait`) and budgeted `scrub`. Holders of unreferenced addresses past `GRACE` keep
   them alive with leases.

## Invariants

- **Layout & versioning:** `LAYOUT` fixes pack/frame/generation/node/FastCDC formats; incompatible
  roots are refused. If the default `Mirai/store` has another layout, `default_root` selects
  `Mirai/store/v<layout>` for new packs and refs. The original packs and refs stay in place.
  `machine_root` keeps non-pack machine files at the shared root across layouts. Explicit
  `--store` paths use the requested layout directly.
  Project-local `.mirai/store` caches auto-rotate incompatible layouts to a
  sibling `store.incompatible-*` directory and initialize fresh.
- **Durability & isolation:** commits write frames + commit frame and flush once; torn tails are
  ignored. Shared batch locks and exclusive sweep locks on the root `lock` file prevent GC from
  reclaiming chunks between lookup and commit while never blocking readers.
- **Read buffers & borrowing:** `read_index` shares the owner's index for bulk lookups and must end
  before close; `Object_Scratch` lends reusable `CHUNK_MAX` root/leaf buffers to `object_open`
  until `object_close`.
- **Liveness:** `store` never invents liveness; only refs, OS-locked leases, caller roots and
  `GRACE` keep chunks alive. Ref namespaces/names are lowercase ASCII (`a-z0-9._-`).
- **Safety:** hostile, truncated or corrupt packs, frames, nodes and generations return `Error`
  without crashing; full volumes report `No_Space`.

## Verification

- `mirai check store` (runs the allocation lint) and `mirai test store --no-gpu`.
