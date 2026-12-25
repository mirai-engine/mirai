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
- **Names:** no entry is called `.git`, `git~1`, `.kai`, `.kai-part`, `.hg`, `.svn` or `.jj`, in any
  case: written to a disk it would change what another program runs there (`part_valid`).
- **Signature:** Ed25519 (RFC 8032) of the author's key over every byte of the commit before it. The
  meta is not signed, but the address covers it.
- The fields of each head are the `#packed` structures of `kai/`, in their order.
- **Attachments** of a commit are a type (four ASCII letters as a `u32`) and an object. These two
  mean something to Kai, and so does any other whose object is a folder or a conflict: what it names
  is checked, sent and kept with it. The object of the rest is bytes.

  | Type | Object |
  | --- | --- |
  | `NXAS` | The code of a Nexus change: a folder with a folder for each module. A commit has one. |
  | `KWIP` | The bytes `kai-1/wip` and a line feed: the commit is a working copy nobody committed. |

## Keys of derived data

A result of the cache has the key
`BLAKE3("kai-1/ddc-cache" || toolchain || namespace || 0 || name)`, `toolchain` being 32 bytes. In a
namespace whose results run on one system (`space_of`, `kai/cache/space.odin`) that key goes with
its target into another. The namespaces that leave a machine are a closed list
([spaces](../.agents/skills/mirai-kai/references/sync.md#the-cache)):

```text
text(s) = u32le(bytes of s) || s
BLAKE3(text("kai-1/ddc-target") || key || text(arch) || text(os) || text(abi)
       || u32le(count of flags) || text(flag)...)
```

For the toolchain `00..1f`, the namespace `cache-native-tools` and the name `n`, the first key is
`e547697b99022ad9ff89fe7d0b3e7e2dda4e4dec1ec902183e67b08e72189599`, and with a target:

| Target | Key |
| --- | --- |
| `amd64`, `linux`, `gnu`, `-O2` `-g` | `95515a0654ce0de2390c1378cfb09cea85afb5cae3aa1de10f78606affea92ea` |
| `amd64`, `linux`, `gnu`, no flags | `51d31b2fe1b40d01249a77dca60464a734545ae1ca1030c4a5b03eb209eea838` |
| `arm64`, `darwin`, no ABI, no flags | `a95ec527241625cfa6f16906e1689e4a35d2dcf4f10ba77f81aaffe7130b23a7` |

## Wire

- UDP, by the [transport](../transport/README.md) of the engine, whose handshake names the protocol
  `kai/25` (`PROTOCOL`, `kai/link.odin`). Each connection is a stream of it: a message is its length
  (`u32`) and that many bytes, its kind first.
- An end that asks for another protocol is refused with `Error.Version`, which says to update. There
  is no second version to fall back to: every change of a message moves the number.
- History outlives that refusal: records are the same whatever wire brought them.
- The default server is `kai.mirai.net.ar`, UDP port 7350, with its key pinned. `KAI_SERVER`
  (`MIRAI_KAI_SERVER` in Mirai) names another.

## On disk

- A workspace keeps its state in `.kai` at its root: `workspace`, `lock`, and `sandbox` or `closing`
  while they last. No tree holds a `.kai`, at any depth and in any case: snapshots leave it out, and
  checkouts and exports never write one.
- A Mirai project also has `.mirai`, the engine's caches, left out at the root in the same way.
- The standalone `kai` keeps its store in `~/.kai/store` (`KAI_HOME`).
