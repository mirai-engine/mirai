# Sync: the connection, backup, publish and pull

Kai uses Odin sockets and cryptography for repository traffic. The public HTTP API and native
Play have separate endpoints. Clients open TCP sessions on demand. See `kai/noise.odin`,
`kai/wire.odin`, `kai/chunks.odin`, `kai/remote/`, `kai/cache/`, `kai/hub/server.odin` and
`cook/kai/`.

## The connection

- Wave 5 uses Noise NNhfs (X25519 + ML-KEM-768, ChaChaPoly, SHA-256), prologue `kai/20`
  (`NOISE_PROLOGUE`) and banner `KAI0020` followed by LF (`WIRE_BANNER`, eight bytes).
  The banner precedes handshake message 1 so wire mismatches fail
  immediately with `Error.Version` ("update Mirai") on both ends.
- Mutual Ed25519 device-key authentication over the handshake hash; clients dial `host:port#<key>`
  (IPv6 in brackets) pinning the server's Ed25519 key (no CA/TLS needed). Ephemeral handshake keys
  are zeroed on return.
- Single TCP stream (`KAI_PORT` 7350, `TCP_NODELAY`, keepalive, 4 MiB buffers via
  `base.socket_option`, `DIAL_SECONDS` 5, `HANDSHAKE_SECONDS` 10, `SEND_SECONDS` 30,
  `REQUEST_SECONDS` 60). Post-handshake frames are `u32` LE length + ChaChaPoly-sealed payload
  (<= `FRAME_MAX`); malformed frames/lengths terminate the connection.
- `Session` (`kai/remote/session.odin`): non-refusal errors close the session (`Unreachable`;
  malformed answers -> `Corrupt`). Watching sessions buffer up to `EVENTS_HELD` (16) events
  arriving mid-request (overflow sets `lost`). `progress` tracks chunks/bytes atomically.

## Requests and refusals

Each request carries `(kind, u32 id, org, body)` and returns `Ok` or `Fail(Refusal, text)` (after
streaming `Chunks`/`Lack` for `Graph`/`Get`; `Put` is answered by `Put_End`). Zero repo id
(`kai.CACHE`) targets the org cache; address lists batch at `WANT_MAX` (4096) with `GET_WINDOW` (4)
in-flight pipelined batches. IPs cross the wire as 16-byte IPv6/IPv4-mapped addresses.

| Area | Requests |
| --- | --- |
| Org & access | `Org_Create`, `Org_Read`, `Member_Set`/`Remove`, `Repo_Set`/`Remove`, `Invite_Make`/`Redeem`/`Drop`, `Token_Make`/`Use`/`Drop`, `Audit_Read`, `Org_Policy` |
| History & objects | `Refs_Read`, `Graph`, `Missing` (returns quota room + missing), `Put`/`Put_End`, `Get`, `Head_Set`, `Bookmark_Move`, `Obliterate` |
| Holds & cache | `Hold_Set`, `Hold_Drop`, `Cache_Holds`, `Cache_Sources`, `Cache_Get`, `Cache_Put`, `Cache_Stats`, `Cache_Purge` |
| Watch, peers & live | `Watch`, `Note`, `Presence`, `Holds`, `Sources`, `Session_Echo_Token`, `Session_Open`/`Close`/`List`/`Join`/`Relay`/`Data` |

- `Refusal` codes map to `kai.Error`: `Invalid`, `Unauthorized`, `Missing`, `Exists`, `Expired`,
  `Moved`/`Diverged` -> `Stale`, `Locked` (includes holder key + path), `Busy` -> `Unreachable`,
  `Full` -> `No_Space`, `Failed`, `Gone` -> `Missing`, `Stale` (smart lock base mismatch).
- Chunks travel as `(address, codec, size, frame)` without re-encoding (`FRAME_FILL`), verified
  against address on receipt and batched into packs (`store.receive_chunk`).

## Push

Internal upload for commit backups and publishes (`remote.push` + `push_head`):
- Uses `Span` against server refs to ask `Missing` (files -> folders -> changes), checks quota
  room before sending (`No_Space` if oversized), then streams `Put`/`Put_End` (resumable on retry).
- `Head_Set` verifies full closure and change signatures (`history_lacking`, `Unauthorized` on
  unsigned changes) and commits the store before moving the head; retries once with `deep` if
  another machine's interrupted upload left a hole.
- `cook/kai` `backup` sends `backup_pending` without locking the working tree (`mirai kai commit`
  waits `BACKUP_WAIT` = 2 s for dial/handshake before returning locally).

## Publish

- Validates conflicts, unpushed git plugin pins, role, public secret guard, and bookmark ancestry
  (`publish_descends`) while `@` stays open.
- Writes the closed change to the store alone (`vcs.change_close`), uploads it as device head, and
  CAS-moves the bookmark (`Bookmark_Move` checking closure, forward ancestry, and holds). Any
  failure leaves the op log and `@` untouched (uploaded chunks stay on the server head).
- Once the server moves the bookmark, one local op closes `@` (`close_as`) without rewriting files;
  if killed between server move and local op, the next `pull` closes `@` cleanly with no conflict.
  `--retry` pulls first and aborts if conflicts appear.

## Pull

- Machines always keep full change/folder history of pulled refs (so `log`, `status`, merge bases,
  and name diffs work offline) and fetch file bodies lazily (`files_ensure` on `switch`/`restore`/
  content `diff`; partial workspaces fetch only `only` paths).
- `team_refs_sync` fetches `Refs_Read` + `pull_graph` (`Graph` with `have`) into `Told`.
- `cook/kai` `pull [bookmark|person@device]` syncs refs, fetches target + merge-base files, and
  runs `integrate` (merging local work into a new working change; conflicts become tree values).
  Offline pulls integrate whatever an earlier sync brought (`Pulled.offline`).
- `export_revision` (temporary checkouts) passes prior revision as hint, retries without hint if
  swept, exports from clones/local store, and fetches only missing chunks in one `fetch_objects`.
- `project_clone_folder` initializes an empty/new folder and pulls `main`; `project_sync_state`
  classifies `Unlinked`/`Unpublished`/`Synced`/`Ahead`/`Behind`/`Diverged` without locking/hashing.

## Members as sources

For large downloads (`>= SHARE_MIN` leaf chunks), `fetch_objects` pulls concurrently from the
server (`STREAMS` connections) and up to `SOURCES_MAX` online repo peers (`Sources` -> `Meet`
events) via TCP simultaneous open (`conn_meet` reusing the watch socket's port with `SO_REUSEADDR`/
`SO_REUSEPORT`, mutual Ed25519 pinning).
- Open editors advertise held `main` checkouts (`Holds`, <= `PEER_CHUNKS_MAX` = 1 MiB entries).
  Public-repo outsiders are never introduced.
- Peers serve only `Get` for chunks in the introduced revision's closure (max `PEER_SERVES`
  concurrent); hostile frames close the meeting. Stalled/unreachable peers (e.g., symmetric NAT)
  fall back seamlessly to the server. `kai.status` reports `members_met` and `members_sent`.

## Locks

- Server-enforced holds in `Refs` (`authority.Hold`, no TTL):
  - `Lock`: writer-acquired on a path/folder; checks `base` against `main` (`Stale` if behind),
    refuses `Locked` if held by another (`--force` admin override), auto-releases on publish of
    those exact paths or via `lock --release`.
  - `Rule`: admin standing write rule (`org repo hold`) allowing named holders or `>= min_role`;
    persists across publishes until dropped.
- Holds block `Bookmark_Move` on the server (never local commit/backup). The editor auto-locks
  unmergeable files (`ka.unmergeable`, or `> MERGEABLE_BYTES_MAX` = 64 MiB) once on edit.

## Watch and notes

- `remote.watch` subscribes one connection to an org for `Refs`, `Org`, `Note`, `Presence`, `Meet`,
  `Sessions`, `Session_Meet` and `Session_Data` events; removed members immediately stop receiving
  events.
- `remote.note` delivers up to `NOTE_MAX` (1024) bytes to all watching connections of a peer
  (`member_knows` enforced; carries editor live-session invites ->
  [collaboration](../../mirai-editor/references/collaboration.md)).
- Presence is ephemeral in server memory (online while >= 1 watching connection exists);
  `remote.presence(org, repo)` lists peers with connection counts.

## Live sessions

- Hosted on the host's watching connection (`Session_Open` requires `Writer`+ in repo; closes on
  `Session_Close`, disconnect, new watch, or lost role -> `Event(.Sessions)`). Visible only to
  repo peers (`org_repo_peer`), even on `Public` repos.
- `Session_Join` exchanges host/guest public session keys and UDP candidates
  (`Event(.Session_Meet)`). UDP echo (`Session_Echo_Token` on UDP 7350) discovers observed endpoints
  (rate-limited, never amplifies).
- Both plans allow direct editing. After a failed UDP retry on a new guest port, only a
  [Pro org](server.md#org-plans-and-billing) with relay budget can use `Session_Relay`.
  `Session_Data` carries sealed editor datagrams over the Noise TCP watch under the
  [server limits](server.md#limits-and-quotas). Gameplay always uses direct UDP.
  The guest drops the relay once an authenticated
  [direct UDP path](../../mirai-networking/references/networking.md#connections) carries fresh data.

## The cache

- Local derived data cache (DDC) first, then direct peers on either plan, then persistent
  hosted DDC for Pro, then a local rebuild. A cache outage never prevents an offline build.
- `Cache_Holds` advertises a producer on an org watch. `Cache_Sources` checks access again,
  prunes revoked producers and matches toolchains. Producers must be members with writer
  rights or a valid cache-write token. Tokens-only policy requires the token even for writers.
- The hub introduces LAN peers first (same observed IP), then WAN if `MIRAI_DDC_WAN=1`.
  Set `MIRAI_DDC_METERED=1` or `MIRAI_DDC_NO_SERVE=1` to disable serving. Direct TCP uses
  pinned keys, a 1.5 s peer lookup and transfer budget, and a 64 MiB limit per peer session.
- Keys hold the engine and format versions, never the host platform: meshes and textures cook to
  the same format on every host (GPU block encoders may differ in bits; the first write wins), so
  macOS and Linux machines share results.
- Verify chunks and the full object before installing a cache ref. Reject executable headers.
  `cook/kai/shared.odin` accepts only matching mesh and texture IDs, kinds and versions,
  and rejects code and shader chunks. Treat rejected results as misses.
- The hosted store maps 32-byte keys to immutable first-write-wins objects per org. Ref
  timestamps update at most hourly (`store.CACHE_TOUCH`) for TTL/LRU eviction. Member and token
  permissions still apply within the [plan limits](server.md#org-plans-and-billing).
- `kai/cache` (`Client`) keeps separate read/write sessions (`GIVE_QUEUE` 256, `drain` on close)
  and backs off exponentially (`BACKOFF_MIN` 1 s .. `BACKOFF_MAX` 2 min) during outages so local
  builds proceed uninterrupted. `cook/kai/shared.odin` plugs into `cook/cache.Source` (using org
  membership or `MIRAI_KAI_TOKEN` for CI).

## With the server away

Offline (`Unreachable` after `DIAL_SECONDS`): `status`, `diff`, `log`, `commit` (amend/split),
`switch`/`restore` of local revisions, `undo`/`redo`, `resolve`, sandboxes, sibling workspaces,
`prune`, cached `pull`, local `Told` views, and local builds all work. Server-only operations
(`backup`, `publish`, fresh `pull`/`clone`, peer sources, org/member/repo/invite/token admin,
locks, shared cache lookups) require the hub. Local cache hits remain available.
