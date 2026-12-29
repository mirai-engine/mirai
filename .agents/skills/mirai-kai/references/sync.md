# Sync: the connection, backup, push and pull

Code: `kai/{link,wire,chunks}.odin`, `kai/remote/`, `kai/cache/`, `kai/hub/server.odin` and
`kai/client/`. The public HTTP API and native Play are [Mirai's
services](server.md#extensions), with endpoints of their own.

## The connection

- UDP, by the [transport](../../../../transport/README.md) of the engine, with the protocol `kai/31`
  (`PROTOCOL`): a mismatch fails at once with `Error.Version` ("update Mirai").
- A `Link` is one socket with its thread, and each `Conn` a stream of it. The connections between
  two machines share one handshake and one rate, none waits for another's losses, and they go on
  when a machine changes its address.
- Clients dial `host:port#<key>` (IPv6 in brackets) and reach nobody without that Ed25519 key: no CA
  or TLS. The link of a machine has a key of its own, its **node**, which its device key signs.
- Nothing refuses a datagram: a server that does not answer within `DIAL_SECONDS` (2) is away, and a
  machine silent for `LINK_SILENCE` (8 s) is gone.
- Each message is a length and its bytes; a malformed one ends the connection. An error that is not
  a refusal closes the session (`Unreachable`, or `Corrupt` for a malformed answer).

- A server's name resolves through `transport.address_resolve`. On macOS it asks the system
  (`getaddrinfo`), which knows `.local` names and those of a VPN.

## Requests and refusals

The requests are the kinds of `kai/wire.odin`, and from `MSG_EXTENSION` on those of the server's
extension; a connection may have several under way and takes their answers as they come. The zero
repository (`kai.CACHE`) is the team's cache. Refusals become `kai.Error`; the ones that need
explaining:

- `Moved` and `Diverged` give `Stale`: pull and push again.
- `Locked` names the holder and the path; `Stale` on a lock says main has another version.
- `Busy` gives `Unreachable`, `Full` gives `No_Space`, and `Gone` (obliterated) gives `Missing`.

Chunks travel as the store keeps them, without encoding again, and are checked against their address
on receipt.

### Account watches

Subscribe with `online.account_watch` before reading the account, friends and invitations on
one session. Read them again when `remote.event_wait` returns an `Account` event or `lost`.
The first and last watch of an account change its presence for accepted friends when enabled.
A device of no account watches nothing: `remote.pair_start` hears of its own approval by itself.
A watch refused as `Busy` leaves the session usable: read without it and subscribe again later.

`account.me` includes the newest joinable hosted match, or the newest active one when full or
closed to joining. Only the host account can send `friends.invite` with `user_id` and `match_id`.
The server supplies the token to the addressed friend through `friends.invites`, and drops the
invitations of a match, telling those friends, when it closes or its lease expires. The CLI takes
`mirai friends invite USER_ID --match MATCH_ID`. A game that runs asks both over Play
([net/play.odin](../../../../net/play.odin)), which answers with the same code.

## Uploads

Device backups and branch pushes share the same upload steps.

- It asks the server what it lacks and what room the quota leaves, so an oversized push sends
  nothing (`No_Space`); it resumes where it was cut.
- `Head_Set` adds a head, and ends those of its device
  [it stands in for](team.md#shared-branches-and-device-heads) in the same write, only when the
  whole closure is on the server and every new commit has a valid signature.
- Objects first, refs last: an upload needs no trust and only the last step needs the authority.

## Push

- Without a name it publishes the branch the workspace is on, and refuses on
  [no branch](model.md#branches).
- The closed commit is written to the store alone, uploaded as a device head, and then the
  branch moves by compare-and-swap. Any failure leaves the operation log and `@` untouched; a lost
  race keeps what it uploaded.
- If the process dies between the server's move and the local operation, the next `pull` closes `@`
  without a conflict. `--retry` pulls first and aborts if conflicts appear.

## Pull

- A machine keeps the whole history of commits and folders of what it pulled, so `log`, `status` and
  merge bases work offline. File bodies come when needed: `switch`, `restore`, content `diff`; a
  partial workspace fetches only its paths.
- `pull [branch|person@device]` fetches the files of the target (by default the team's branch of the
  one the workspace is on, or main when the team has none) and of the merge bases, then
  merges local work into a new working commit. An offline pull integrates what an earlier one
  brought.

## Members as sources

- Large downloads take chunks from the server and, at once, from members whose open editor holds the
  same revision of `main`. It is an accelerator, never on the path of correctness: what a peer lacks
  or a meeting that fails (symmetric NAT) comes from the server. There is no relay for chunks,
  because the server already holds everything a branch reaches.
- The server introduces the two by node, and each opens its NAT to the other from the socket it
  already has: a member's machine lets in only the node it was told of. A peer cannot check
  membership by itself, and a removed member is introduced to nobody.
  Outsiders of a public repository are never introduced.
- A peer serves only chunks in the closure of the introduced revision, never refs or cache keys.
- `kai.status` reports `members_met` and `members_sent`.

## Locks

- A **lock** is a writer's, on a path or folder, with no expiry. It is `Stale` if the file is
  behind `main` and `Locked` if another has it (`--force` for admins). Publishing those paths or
  `lock --release` ends it.
- A **protected path** is an admin's (`team repo protect`): only the members it names, or a least
  role, change it. It persists across publishes.
- Both block the move of a branch on the server, never a local commit or backup. The editor locks
  a file no driver merges (or over 64 MiB) once, on its first edit.

## Watch and notes

- The editor watches the active team or repository. Team watches receive notes.
  Presence lives in server memory.
- `kai watch` does the same from a terminal and takes no workspace lock, so it runs beside an
  editor. It names the branch or backup that moved, and after an outage says `reconnected` and what
  moved meanwhile (`kai/client/watch.odin`).
- `remote.note` delivers a small bounded message to a member's open editors; it carries the
  invitations of [live sessions](../../mirai-editor/references/collaboration.md).

## Live sessions

The server introduces the ends (`kai/hub/sessions.odin`) and `mirai:net` carries the session.

- A session belongs to a repository and lives as long as the host's watching connection. The host
  needs `Writer`. Only members with a role in the repository see it, even if it is public.
- Joining (`live_join`) tells each end the node of the other. Both keep a connection of the session
  to the Kai port, their coordinator, which tells each where the other is.
- Editing is direct. A server run with a `--relay-rate` also passes on their sealed datagrams while
  nothing gets through between them, under the [server limits](server.md#limits-and-quotas). The two
  go on looking for a [direct path](../../mirai-networking/references/networking.md#connections),
  which takes over once it is proven. Gameplay always goes directly.

## The cache

- Order: local derived data (DDC), direct peers, the hosted DDC if the server has one, a
  local rebuild. An outage never prevents or delays an offline build; the client backs off.
- **Trust.** A writer can publish a wrong output for a key and no protocol fixes that. So writing is
  its own scope, the first output of a key stands (every machine gets the same bytes), the cache is
  per team, and an admin purges what was set since a date (`team cache --since`). A policy of tokens
  only requires a token even from writers.
- Clients verify chunks and the whole object, and accept only matching mesh and texture ids, kinds
  and versions, from a peer or from the server. A rejected result is a miss.
- **Spaces.** The namespace says what its results may be (`space_of`, `kai/cache/space.odin`), and
  the client holds what it gives and takes to that, by the header of the bytes:

  | Space | Namespaces | Code it takes | Travels |
  | --- | --- | --- | --- |
  | `Data` | `cache-meshes`, `cache-textures`, `cache-nxc-ir` | none | peers and hosted |
  | `Shader` | `cache-shaders`, `cache-nxc-spirv` | shaders | hosted, trusted writers |
  | `Stage` | `cache-stages` | any | hosted, trusted writers |
  | `Native` | `cache-nxc-amd64`, `cache-nxc-arm64`, `cache-native-tools` | any | the same, with `target_key` |
  | `Device` | any other | | never |

  The list is closed and names are whole: a new family stays on the machine until `SPACES` has it,
  here and in Nexus, which shares these rules and the
  [bytes of the key](../../../../docs/KAI_FORMAT.md#keys-of-derived-data). A `VkPipelineCache` is
  refused in all of them, and bare SPIR-V in `Data`. Trusted writers are admins and build tokens.
- Keys hold the engine and format versions, and the host only in `Native` (`target_key`: arch, OS,
  ABI and compiler flags). Meshes and textures cook to the same format everywhere. GPU block
  encoders may differ in bits; the first write wins.
- The hub introduces LAN peers first (same observed IP), then WAN if `KAI_DDC_WAN=1`.
  `KAI_DDC_METERED=1` or `KAI_DDC_NO_SERVE=1` stop serving. Producers must be members with
  writer rights or bear a valid cache-write token.

## With the server away

`status`, `diff`, `log`, `commit`, `switch` and `restore` of local revisions, `undo`, `redo`,
`resolve`, sandboxes, branches in other folders, `clean`, a cached `pull` and builds all work.
Backups, publishes, fresh pulls and clones, administration, locks and shared cache lookups need the
server.
