# Kai formats and compatibility

What Kai v1.0 writes, and what every later version owes to it. The
[mirai-kai](../.agents/skills/mirai-kai/SKILL.md) and
[mirai-store](../.agents/skills/mirai-store/SKILL.md) skills say how Kai works; the code is `kai/`
and `store/`.

## The contract

| What | From v1.0 on |
| --- | --- |
| Records and store layout | A newer Kai **always reads** every older record and layout, from v1.0. |
| Wire | Strict: both ends speak the same version, or the connection is refused saying so. |
| Workspace state and server documents | Not covered: neither is signed or shared as history. |

- **Records are never migrated in place.** A commit's signature covers its bytes, and its address
  covers them too: rewriting one breaks the signature, its revision and every commit after it. So
  old records stay as they are, and the reader is what grows.
- **Reading is one way.** An older Kai refuses a record or a layout newer than itself. It never
  guesses, and never writes over what it does not read.
- **Formats before v1.0 are not covered**: other versions of a kind and layouts other than 6 are
  refused.
- `kai/format_v1_test.odin` and `store/format_v1_test.odin` hold v1.0 as literal bytes, with their
  addresses and a signature. When one fails, the change broke the contract: fix the change, not
  the vector.

### Change a format

1. Give the kind its next number in `VERSIONS` (`kai/types.odin`) and write only that one.
2. Keep the reader of every number since v1.0, chosen by the version in the meta. What an old record
   lacks gets a value its reader states.
3. Add vectors of the new version in a file of their own. Of the old ones only the half that writes
   goes.
4. A change of the store's layout moves `LAYOUT_VERSION`, and `store.open` goes on reading the old
   ones. The cuts, the node and BLAKE3 are what addresses rest on: changing them for new objects
   leaves old objects readable, but the same file then has two addresses.

Today there is one version of each, so the readers compare for equality; the first change adds the
choice.

## Store layout 6

Integers are little endian and structures have no padding. The root's file `LAYOUT` holds
`mirai store 6` and a line feed.

- **Address:** BLAKE3, 32 bytes, of the uncompressed bytes of a chunk. An object's is that of its
  root node.
- **Cuts:** FastCDC 2020, normalized level 1, over chunks of 32 KiB at least, 64 KiB as the target
  and 256 KiB at most. The gear table is splitmix64 from the seed `0x6d69726169`; the masks are
  `0x924924a492490000` before the target and `0x9124489224890000` after it.
- **Node** (24 bytes): `MNOD`, version 2, level, 2 zero bytes, entries `u32`, groups `u16`, meta
  bytes `u16`, total `u64`. Then its entries (address, size `u64`) and, in the root, its groups (32
  bytes each) and its meta.
- **Pack:** `packs/<writer hex>-<number hex>.pack`. A head (`MIRPACK3`, writer, time made), frames,
  and once sealed a trailer and a footer.
- **Frame:** a head of 48 bytes (kind, codec, log2 of the alignment, a zero, stored `u32`, raw
  `u32`, address, CRC-32 of the 44 bytes before it), then its data, aligned. Kinds: 1 chunk, 2 ref,
  3 touch, 4 tombstone, 5 commit. Codecs: 0 as it is, 6 MDC3. Only what a commit frame closes is
  read.
- **Trailer:** the addresses in order, their locations (30 bytes each), 256 counts by first byte,
  the other frames, and a footer of 48 bytes that ends in `MIRSEAL3`.
- **Index:** `index/` holds the generation a sweep last folded the sealed packs into.

No address covers how MDC3 packs a chunk, so its encoder may change. Its decoder reads every frame
ever written.

## Records

Each is one object. Its root's meta is `KAI1`, the kind `u8`, a zero byte and the version `u16`; a
folder adds its totals (files `u32`, conflicts `u32`, bytes `u64`). Reserved bytes are zero, and
bytes that break a rule are `Corrupt`.

| Kind | Number | Version | Bytes |
| --- | --- | --- | --- |
| Folder | 1 | 3 | Entries by name: kind, name length `u8`, name, address, size `u64`, files `u32`, conflicts `u32`, `File_Id`. |
| Conflict | 2 | 3 | Head, then side, base, side...: address, size `u64`, kind, path length `u16`, path. |
| Commit | 3 | 2 | Head, parents, coauthors, attachments, description, signature. |
| View | 4 | 2 | Head, heads, workspaces, branches (a flag says `protected`), their terms, names. |
| Operation | 5 | 3 | Head, parents, rewrites, description. |
| Stat index | 6 | 1 | Head, a row per file by path, paths. |
| Note | 7 | 1 | A count `u8`, then texts, each after its length `u8`. |
| Told | 8 | 1 | A count `u32`, revisions, and a document of the server as it came. |

- **`File_Id`** is 16 bytes, zero only for a folder.
- **Signature:** Ed25519 (RFC 8032) of the author's key over every byte of the commit before it. The
  meta is not signed, but the address covers it.
- The fields of each head are the `#packed` structures of `kai/`, in their order.

## Wire

- One TCP stream. In the clear, first, the banner `KAI0023` and a line feed; then Noise NNhfs with
  the prologue `kai/23`.
- Or, on the same port, a link of [eco](../THIRD_PARTY_NOTICES.md#adapted-code) over UDP with the
  protocol name `kai/23 eco 1`. Each connection is a stream of it, whose messages are a `u32` length
  and the bytes that TCP seals, and a datagram is the `u32` number of its stream and one message.
- An end that reads another banner stops there with `Error.Version`, which says to update. There is
  no second version to fall back to: every change of a message moves both numbers.
- History outlives that refusal: records are the same whatever wire brought them.
- The default server is `kai.mirai.net.ar`, port 7350, with its key pinned. `KAI_SERVER`
  (`MIRAI_KAI_SERVER` in Mirai) names another.

## On disk

- A workspace keeps its state in `.kai` at its root: `workspace`, `lock`, and `sandbox` or `closing`
  while they last. No tree holds a `.kai`, at any depth and in any case: snapshots leave it out, and
  checkouts and exports never write one.
- A Mirai project also has `.mirai`, the engine's caches, left out at the root in the same way.
- The standalone `kai` keeps its store in `~/.kai/store` (`KAI_HOME`).
