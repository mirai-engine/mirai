# Resident animation storage

Documents keep `Keyframe`s; `library_compress` makes from them what plays, when loading or cooking.
After it, no clip can be added. **A change in the bitstream must raise `COMPRESS_VERSION`**, which
invalidates the [caches](../../mirai-core/references/host.md#content).

With a `worker`, the clips are compressed at once on its job system, into the same bytes; clips
with a base come after the others. A load does so from its own job, whose wait never blocks the
other loads ([classes](jobs.md#classes)). The allocator of the library must allow several threads.

## Error

- `Compress_Config.precision` bounds the error in the space of the entity, of the bone and of a
  point around it (its skin), measured with the decoder that plays, also between samples.
- Give the `skeletons`: without them the bones that do not move have no rest.
- A clip can be stored as the difference from another with the same tracks (`bases`); it then costs
  sampling both.

## Sampling

At the interval of its keys. Steps, easing and keys off that grid stay as keys. A track equal to its
rest is stored as constant.

## Stream

Blocks of samples with their own range and number of bits per track. `stream_check` validates
whatever comes from a file.

- **By segments** (`segment_database_build`): the library keeps the ends of each one and the caller
  brings the pages. Only the tier `Full` gives the precision asked. Load and evict between jobs, not
  during them, and also those of the `clip_base`.

## Bit rates

As in ACL: the cheapest bits per bone that keep the error, and then those of its chain until the
farthest point keeps it too.

## Access & errors

`clip_evaluate` serves keys and streams alike. To walk a whole clip use `clip_reader`, in order. An
error when compressing leaves the library as it was.
