# Sync: the connection, backup, publish and pull

Code: `kai/{noise,wire,udp,chunks}.odin`, `kai/eco/`, `kai/remote/`, `kai/cache/`,
`kai/hub/server.odin` and `kai/client/`. The public HTTP API and native Play are [Mirai's
services](server.md#extensions), with endpoints of their own.

## The connection

- Noise NNhfs (X25519 + ML-KEM-768, ChaChaPoly, SHA-256) over one TCP stream, prologue `kai/23`
  (`NOISE_PROLOGUE`). The banner `KAI0023` (`WIRE_BANNER`) precedes the handshake, so a version
  mismatch fails at once with `Error.Version` ("update Mirai") on both ends.
- Both ends sign the handshake hash with their Ed25519 device key. Clients dial `host:port#<key>`
  (IPv6 in brackets) and refuse another key: no CA or TLS. Ephemeral keys are zeroed on return.
- After the handshake each frame is a length and one sealed payload; a malformed one ends the
  connection. An error that is not a refusal closes the session (`Unreachable`, or `Corrupt` for a
  malformed answer).

## Over UDP

A connection goes over TCP unless the name of the server says otherwise, everywhere a name is given
(`--server`, `MIRAI_KAI_SERVER`, a team's link, Settings):

| Name | What carries it |
| --- | --- |
| `host:port#key`, `tcp://host:port#key` | TCP. |
| `eco://host:port#key` | UDP alone, on the same port and with the same key. |
| `auto://host:port#key` | UDP, and TCP when it brings no answer in 1.5 s (`UDP_FIRST`). |

`MIRAI_KAI_TRANSPORT` (`KAI_TRANSPORT` in the standalone `kai`) `=eco` or `auto` says it for the
names that have no scheme. A server always serves both.

- A `kai.Conn` over UDP is one stream of a link of `kai/eco`, with the same messages, requests and
  limits. The connections a large transfer opens (`remote.session_beside`) are streams of the link
  of the first: no other handshake, one congestion control, and none waits for another's losses.
- A link goes on when either end changes its address or port, and through a silence under 30 s
  (`UDP_SILENCE`). Past that the session ends and `event_wait` restores a watch within its grace.
- `kai.conn_send_datagram` is for what is worth nothing late, such as a place that moves at 60 Hz.
  Up to 1019 bytes go in one datagram of the link, which may be lost or come out of order and waits
  for no stream. What is longer, and all over TCP, goes as any message. A reader in the middle of a
  long message takes datagrams after it: send what is long on a session beside. The relay of
  [live sessions](#live-sessions) uses it at both ends.
- Keys: each end's X25519 key is its Ed25519 device key converted, and the client also signs with
  it. A server says nothing to who names another key, so `eco://` gives `Unreachable` where TCP
  gives `Unauthorized`; a server that is away takes the whole dial (5 s), as nothing refuses it.
- Choose UDP for networks that lose packets, change address or carry live sessions beside large
  transfers. On a fast clean network TCP moves more bytes for the same CPU.
- A member still meets another by TCP ([sources](#members-as-sources)), from the number of the UDP
  port: it works on a LAN, and behind a router that maps the two apart the server brings the files.

Run the tests of any package that has a server over UDP with `MIRAI_KAI_TRANSPORT=eco`. Some fail
that hold to TCP: those with a false server, which speaks nothing else, one that names another key,
and two that count connections before they ask anything, as a server knows of a stream by its first
bytes. Those that kill a server wait out its silence.

## Requests and refusals

The requests are the kinds of `kai/wire.odin`, and from `MSG_EXTENSION` on those of the server's
extension; a connection may have several under way and takes their answers as they come. The zero
repository (`kai.CACHE`) is the team's cache. Refusals become `kai.Error`; the ones that need
explaining:

- `Moved` and `Diverged` give `Stale`: pull and publish again.
- `Locked` names the holder and the path; `Stale` on a lock says main has another version.
- `Busy` gives `Unreachable`, `Full` gives `No_Space`, and `Gone` (obliterated) gives `Missing`.

Chunks travel as the store keeps them, without encoding again, and are checked against their address
on receipt.

## Push

The upload behind backups and publishes:

- It asks the server what it lacks and what room the quota leaves, so an oversized push sends
  nothing (`No_Space`); it resumes where it was cut.
- `Head_Set` adds a head, and ends those of its device
  [it stands in for](team.md#shared-branches-and-device-heads) in the same write, only when the
  whole closure is on the server and every new commit has a valid signature.
- Objects first, refs last: an upload needs no trust and only the last step needs the authority.

## Publish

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
- The two ends meet by a TCP simultaneous open from the port of their server connection, so nothing
  listens on a member's machine. The server introduces them, giving each the other's key for that
  meeting: a peer cannot check membership by itself, and a removed member is introduced to nobody.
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

- An open editor keeps one connection watching each team. A removed member stops receiving events at
  once. Presence lives in server memory.
- `remote.note` delivers a small bounded message to a member's open editors; it carries the
  invitations of [live sessions](../../mirai-editor/references/collaboration.md).

## Live sessions

`online/live.odin` carries them over the watch and relay of `kai/remote`.

- A session belongs to a repository and lives as long as the host's watching connection. The host
  needs `Writer`. Only members with a role in the repository see it, even if it is public.
- Joining exchanges session keys and UDP candidates; a UDP echo on the Kai port shows each end its
  own endpoint and never amplifies.
- Editing is direct. A server run with a `--relay-rate` relays once the direct attempts fail, and
  only sealed editor datagrams under the [server limits](server.md#limits-and-quotas). The guest
  drops the relay once an authenticated [direct
  path](../../mirai-networking/references/networking.md#connections) carries fresh data. Gameplay
  always uses direct UDP.

## The cache

- Order: local derived data (DDC), direct peers, the hosted DDC if the server has one, a
  local rebuild. An outage never prevents or delays an offline build; the client backs off.
- **Trust.** A writer can publish a wrong output for a key and no protocol fixes that. So writing is
  its own scope, the first output of a key stands (every machine gets the same bytes), the cache is
  per team, and an admin purges what was set since a date (`team cache --since`). A policy of tokens
  only requires a token even from writers.
- Clients verify chunks and the whole object, and accept only matching mesh and texture ids, kinds
  and versions: never executable or shader code. A rejected result is a miss.
- Keys hold the engine and format versions, never the host platform: meshes and textures cook to the
  same format everywhere. GPU block encoders may differ in bits; the first write wins.
- The hub introduces LAN peers first (same observed IP), then WAN if `MIRAI_DDC_WAN=1`.
  `MIRAI_DDC_METERED=1` or `MIRAI_DDC_NO_SERVE=1` stop serving. Producers must be members with
  writer rights or bear a valid cache-write token.

## With the server away

`status`, `diff`, `log`, `commit`, `switch` and `restore` of local revisions, `undo`, `redo`,
`resolve`, sandboxes, branches in other folders, `clean`, a cached `pull` and builds all work.
Backups, publishes, fresh pulls and clones, administration, locks and shared cache lookups need the
server.
