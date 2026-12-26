# std/base

Package `base`. Each file documents its types; here is what they share.

- `x_init(&x,capacity,allocator)`, or `x_init_buffer` over memory of the caller, and `x_destroy`. A
  capacity of zero or absurd returns false. The counters of occupancy are `Usage`.

## What is used from `core` without wrapping

`[dynamic;N]T`, `small_array`, `core:slice` to sort and `core:log`. Not used, because they grow,
allocate per entry or compare through a pointer: `container/queue`, `priority_queue`, `slice/heap`,
`bit_array`, `lru` and `map`.

## Folder copies

`folder_create_new` claims a fresh directory in one operation. Use it before cleanup that assumes
ownership. `os.make_directory` and `os.make_directory_all` also succeed for existing directories.
`copy_directory_all` merges; with `skip_identical` it does not touch files with the same content.

## Listings of sources (`folders.odin`)

Every scan of sources or assets uses `source_list` or `source_walk`, which skip hidden names
(`.git`, the `._x` of macOS) and links. Listings of caches and workspaces see every name.

## Allocators (`alloc.odin`)

They work over a fixed block and count what fails. What a `Frame_Allocator` gives is valid until the
end of the next frame. Freeing a foreign pointer is an error, not a crash.

## Handles (`handle_pool.odin`)

Slots with a generation; a slot that ran out of them is retired. `Slot_Map` keeps its values dense:
removing moves the last, so pointers last until the next removal and the order changes.

## Containers

- `Spsc_Queue` is the only one for two threads: one that puts and one that takes.
- `Priority_Queue` gives the smallest: negate the key for the opposite.
- `Hash_Map` accepts every key; its pointers last until the next removal.
- `Region` reserves addresses and takes memory as it grows, without ever moving. Grow it before each
  `append`.
- Fixed texts are zero padded, so equal texts are equal bytes; one that did not fit is cut at a
  whole character and returns false.

## Hashing, identities and randomness

- `hash64` and `hash128` for content, `name_hash` for names and `hash_mix` to join values. No
  package writes its own.
- `asset_id_from_content` and `asset_id_named` always give the same: for generators. Imports have
  random ids that live in their files.
- `Rng` gives the same sequence on every platform; seed it, since a zeroed one starts with zeros.

## Radix sort (`sort.odin`)

Stable. With a `scratch` shorter than the items it does not sort.

## Profile zones (`profile.odin`)

The name of a zone is a literal, since it is not copied. Each thread writes its own ring;
`profile_read_since` can read one that goes on recording, with some broken zone.
`-define:MIRAI_PROFILE=false` removes them.
