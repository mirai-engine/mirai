# Plan: Kai as a platform with a server authority

Redesign of Kai's sync: the server becomes the authority of the control plane, publish and pull
become negotiated transfers, the resident peer-to-peer agent goes, and derived data becomes one
client of a generic cache. It replaces sections 6, 7 and 10 of [PLAN_KAI.md](PLAN_KAI.md); the
local model (changes, trees, conflicts as values, operations, workspaces, drivers) stays as it is.

**No backward compatibility.** The wire, the store layout of shared records and the record
formats break freely: no migration, no coexistence on the wire, no old protocol. Existing orgs
and server stores are pushed again.

**Status.** Section 1 is the review of the plan as it was decided. Sections 2 to 6 are the target.
Section 7 is the order of work and what each increment touches; increment 0 (this document and
`kai/authority`) is built, the rest is not. Section 8 is the test plan, section 9 what the owner
still has to decide.

---

## 1. Review of the plan

**Verdict: sound, with the amendments below.** The plan removes the three things the audits trace
most defects to (a replicated signed org record, a pull that the receiving end drives, and a
resident mesh) instead of repairing them, and what it keeps (store, workspaces, operations,
conflicts as values, drivers, sandboxes, Noise, per-device heads) is the part of Kai that is
ahead of Git-shaped systems for multi-gigabyte binary projects. Nothing in it is impossible. Two
parts cannot work as written (relay, peer authentication), one part is weaker than it reads (hole
punching over TCP), and the order should change.

### 1.1 What holds, checked against the code

- **Server authority deletes more than it adds.** The org chain and its walk
  (`kai/org.odin`: `org_accept`, `org_effective_head`, `ORG_CHAIN_MAX`), offline grants and
  admissions, the tie-break by address, `Repo_Refs.seq`, and the role read from a store on every
  request all exist because no machine is the authority. With one, membership is a lookup and a
  bookmark is one compare and swap.
- **Objects first, refs last.** The store is content-addressed and its chunks check themselves,
  so an upload needs no trust and can be cut and resumed; only the last step (a ref) needs the
  authority. A publish that loses the race keeps what it uploaded.
- **Negotiated transfer removes the hang by construction.** Today's publish announces heads and
  waits for the server to pull them back (`kai/publish.odin`, `peer_pull_run`), behind whatever
  else that connection was told. A push names one target and ends with one answer.
- **A generic cache is the right cut for derived data.** `cook/cache.Source` is already the
  boundary; nothing of derived data depends on changes, bookmarks or operations
  (coupling analysis). The mapping key to output is mutable and needs an authority; the output's
  chunks do not.

### 1.2 Amendments

**A1. Steps 1 to 3 are one cut-over, not three rewrites.** The `Hello`/`Tell` protocol of
`kai/agent.odin` *is* the replicated org record plus the reverse pull: heads are org records,
admissions and `Repo_Refs`, and every request reads its role from the record the receiver holds.
Putting server authority under that protocol rewires most of its 2,800 lines, which steps 2 and 3
then delete. Deleting everything first is no better: `main` would have no collaboration until
the new path exists. So the new path is built beside the old one, unwired, package by package
(`kai/authority`, then the server and client of the new wire, then push and pull), and one
increment switches the commands and the editor and deletes the old path in the same change. No
binary ever speaks both protocols. Only the discovery machinery (beacon, gossip, port mapping)
has no successor and nothing new depends on it, so it is deleted ahead.

**A2. No relay for chunks.** By the plan's own invariant the server holds every object a bookmark
or a pushed head reaches, and the cache accepts a key only once it holds the output. So anything
a member could want from a peer is on the server. When two members cannot reach each other the
fallback is the server itself; a relay would spend the same server bandwidth with more code and a
second trust path. Relay is removed from the plan. (The editor's live session traffic is another
transport and out of scope here.)

**A3. Hole punching over TCP is the weak leg; measure before building.** Kai's transport is TCP
because it runs at link speed (`sync.md`: about 180 MB/s on loopback where the UDP mesh it
replaced moved about 1.5 MB/s). TCP hole punching needs a simultaneous open from the port each
end's server connection used, and fewer routers allow it than UDP punching: Ford, Srisuresh and
Kegel measured about 82% of NATs for UDP and about 64% for TCP
([USENIX
2005](https://www.usenix.org/legacy/event/usenix05/tech/general/full_papers/ford/ford_html/index.html));
symmetric and carrier-grade NATs fail both. Consequences:
- Peer-to-peer is an accelerator that is never on the path of correctness. Every flow completes
  against the server alone, and nothing before the last increment depends on peers.
- The most valuable case is two machines on one LAN (the server sees one public address for
  both and hands each the other's private addresses). It still needs both ends to connect at
  once, since no member listens; whether the system firewall of each platform lets that through
  is measured first.
- The increment starts with that measurement on the owner's real machines. If it fails there,
  the increment stops and the plan loses nothing else.

**A4. A peer cannot check a member key by itself any more.** With membership as server state, "a
member key in the handshake" proves a key, not a membership. The server introduces the two ends
instead: over the connection each already holds to it, it gives each the other's device key and
addresses for this one meeting, and each end's handshake expects that key. No ticket, no clock
and nothing to revoke: a removed member is introduced to nobody. A serving peer answers only for
addresses in the closure of what it checked out of that org's repositories, never for anything
else its machine-wide store holds, and serves chunks alone, never refs or cache keys.

**A5. The first contact with a server needs its key and a gate.** A client names a server as
`host:port` plus the server's key, so the handshake is authenticated from the first connection;
making an org on a server takes a credential of its operator (or an open server, the operator's
choice); each org has a quota counted when it writes, not swept later.

**A6. Compare and swap with offline commits: publish is push, then one swap.** Commits are local
and never wait. `push` moves this device's own head, which only this device moves, so it never
races and it makes the objects reachable (retention cannot collect a publish midway, and no
lease is needed). `publish` is a push and then `bookmark_move(expect = where this workspace last
took main, next = the head)`. `Moved` means another publish landed: `update` merges locally
(conflicts are values), then publish again; the first upload is not repeated. The server moves a
ref only when everything it reaches is there, checked from the new head back to changes already
marked whole, so the cost is the new changes and not the history. Each change new to the server
has its signature checked on arrival.

**A7. Partial clone holds if "whole" splits in two.** Merge bases need only changes and tree
merges only folders, and both are always fetched. File contents are needed only where both sides
changed a file *and* a driver merges it; a binary with no driver conflicts by address. So:
- `pull` (online by definition) fetches the new checkout's files and the three sides of every
  file a merge driver will read, so `update` after a pull never needs the network.
- Checking out a revision whose files were never fetched is an online operation that says so
  ("N files are not on this machine and the server does not answer"), never a wait.
- Today's one invariant (`object_whole` over everything reachable) becomes two: the graph
  (changes and trees) is whole, and a checkout is whole. Local sweeps keep what the operation
  log reaches, as today.

**A8. The cache's trust model, stated.** A writer can still publish a wrong output for a key; no
protocol fixes that. What the design gives: writing is its own scope (`Cache_Write`), so an org
can let only its build machines write; the first output accepted for a key stands, with who and
when as the server saw them, so every machine gets the same bytes; an admin drops what a
publisher wrote since a date; the cache is per org, so no org learns what another holds. The
adapters for tools that speak HTTP (sccache, Bazel remote cache) are a proxy on loopback of the
developer's machine that speaks Noise to the server: with no TLS, a bearer token must not cross
a network in the clear. Hand-raised version constants in keys stay a cook-side problem.

**A9. Pieces the plan does not name.**
- **Session invitations.** `kai/share.odin` sends an editor's session offer over the
  member-to-member connection that goes away. It becomes a bounded note the server passes to the
  member's open editor.
- **Notifications.** A moved bookmark, a lock taken and a note reach an open editor over its one
  connection; without one, a client asks.
- **Who holds what.** The server knows only that a member took a revision's checkout whole (it
  is told after a pull). That picks candidate peers; a chunk a peer lacks is answered `Lack` and
  comes from the server.
- **An org needs a server.** Two machines with no server run `mirai kai serve` on one of them.
  Orgs between machines with no server at all, and derived data shared that way, are lost
  function, accepted.
- **Retention.** Nothing a bookmark reaches is ever dropped by default; a device's head ends
  after a time unmoved; the quota refuses writes; the cache evicts by last use.
- **Names.** No two repositories of an org share a name, whatever its case (the authority
  refuses it), and `Role.Node` goes: a server is no member.
- **`mirai share`/`join`** (`cook/share` over `exchange`) is another feature and stays. It is a
  second mover of chunks; folding it onto the core's chunk messages is a candidate for the split,
  not planned here.

**A10. Hosting: one small process, durable state in a bucket.** The hosting study
(read after the first draft) reaches the same shape and fixes its
details. One `kai serve` on a small disposable machine ends Noise over raw TCP, since the engine
has no HTTP or TLS client and functions-as-a-service take no raw TCP; everything durable lives in
object storage, so a machine that disappears is replaced by one pointed at the same bucket. What
this plan takes from it:
- **Two seams under the server** (section 3): small mutable records with a conditional write on
  one key (`authority.Backing`, the study's `Meta_Store`), and immutable blobs (`Blob_Store`).
  The arbiter of a compare and swap is the bucket's conditional write, never the process's
  memory, so two servers over one bucket lose nothing
  (`a_write_that_lost_a_race_is_made_again_on_what_won`).
- **Never one remote object per chunk.** The remote object is a sealed pack of 32 to 64 MiB named
  by its content and read by range; changes and folders go in packs of their own so a clone
  without file contents touches few objects. Today's `<writer>-<seq>.pack` name cannot be the
  remote key.
- **What needs the process to stay up**: the notification connection of open editors and the
  meeting of two members that are online at once. Nothing else: every other request is served by
  any instance.
- **The session is written without I/O** (bytes in, messages and effects out) over a transport
  that is an ordered stream, so it is tested with no socket and could ride another stream later.

Where this plan differs from the study, on purpose: one document per org rather than a record
per member, invite and token, because the rules that span records (an org keeps an admin, an
invite and its member change together, no two repositories share a name) cannot hold under a
conditional write of one key otherwise, and one read answers a whole question; the first output
of a cache key stands rather than the last (A8); peers are introduced, not given signed grants
(A4); and whether the peer leg is TCP or UDP is what A3's measurement decides.

### 1.3 Risks

- **The switch is large.** Commands, editor panels (Team, launcher, transfers) and tests move in
  one change. It is kept reviewable by landing everything it needs before it, unwired and
  tested.
- **Partial clone touches an invariant many procedures lean on** (`walk_missing`, checkout,
  sweeps, `clone_checkout`). It goes in with the pull that needs it, behind its own tests.
- **The server is trusted with refs** as a Git host is. Device-signed heads stay, so a client
  can tell whose head a bookmark was moved to; that is evidence, not prevention.
- **Peer-to-peer may not pay.** See A3; it is last and optional.

---

## 2. Target architecture

| Package | Layer | Holds |
| --- | --- | --- |
| `kai` | 4 | The core: device identity, Noise handshake, frames, the session (requests and answers), chunk messages. |
| `kai/vcs` | 4 | Changes, trees, conflicts, operations, workspaces, drivers; push, pull, clone, update over the core. |
| `kai/cache` | 4 | The generic cache client: keys, lookups in batch, an outbox, a `cook/cache.Source`. |
| `kai/authority` | 5 | The server's control plane as documents with conditional writes (built). |
| `kai/hub` | 5 | The server: accept loop and limits, authority over a backing, chunk and cache service, web view. |
| `cook/kai` | 7 | What Kai knows of Mirai: drivers, filter, workspace operations, the derived data source. |

- **Identity** is the device's Ed25519 key, proved in the handshake. **Authorization** is the
  server's state. **Tokens** are for bearers with no membership (a build machine, the cache
  proxy): a secret the server keeps only the hash of, with scopes and an end.
- **No process stays resident for Kai.** A command connects, asks and ends. An open editor keeps
  one outbound connection to the server of each org it shows. Nothing listens on a member's
  machine.

What works without the server:

| Works offline | Needs the server |
| --- | --- |
| status, commit, describe, split, new, undo, log, diff | push, publish, pull, clone |
| update onto a main already pulled, merge, conflicts | org, members, roles, invites, tokens |
| sandboxes, sibling workspaces, prune | locks (taken, released, listed) |
| the local cache of derived data | shared cache lookups (a miss builds locally) |

A command that needs the server and cannot reach it fails at once with what to do; an editor
shows the last state it read, marked as such.

---

## 3. Server state and storage

### 3.1 Documents (`kai/authority`, built)

Three kinds of small documents, each read whole, changed in memory and written back only if
nobody wrote it meanwhile, then tried again (`UPDATE_TRIES`):

| Document | Name | Holds |
| --- | --- | --- |
| Org | `org/<org>` | name, members (key, role, person, device), repositories (id, name, public), invites and tokens as hashes |
| Refs | `refs/<org>/<repo>` | bookmarks (name to revision), the head each device pushed |
| Locks | `locks/<org>/<repo>` | path, holder, expiry |

`Backing` is the one interface under them: `get(name) -> bytes, version` and
`put(name, bytes, expect) -> version | Conflict`. A folder of files under a mutex, a ref of a
`store`, and an object of a bucket with a conditional write all implement it; the hub's first
backing is a folder. The authority reads no clock and draws no secret: the caller passes who
acts (the key its handshake proved), the time and the random bytes.

Rules it enforces (each has a test, section 8): a change is its role's; an org keeps an admin and
never lists the server; repository names are one per org; an invite is one device, one time,
within its time, and ends with the admin that made it; a bookmark moves only from where its mover
saw it; a device's head is moved by that device; a lock holds until released, expired or taken
over by an admin, and refuses nothing but another lock.

Why one document per org and per repository rather than a record per item: section 1.2, A10. A
bucket bounds writes per key (about one a second on R2), which bookmarks, heads and locks of one
repository stay far under; a backing answers a throttled write by waiting, not with `Conflict`.
If a repository's refs ever contend, its bookmarks split into a key each with no change above
`refs.odin`.

### 3.2 Chunks and packs

The wire moves chunks (which of these addresses are missing, put these, get these); packs are the
server's business. The server checks every chunk against its address as it arrives, as today, and
keeps it through `Blob_Store`, the second seam:

| Procedure | Does |
| --- | --- |
| `put(key, bytes)` | creates the blob only if it is not there (idempotent: the key is the content's hash) |
| `get(key, offset, length)` | a range |
| `head(key)`, `list(prefix, cursor)`, `delete(keys)` | what a sweep and a rebuilt index need |

- Its first implementation is a folder on a local disk (self-hosted, and where the server runs
  today); the second is an S3-compatible bucket. Two algorithms for one job, chosen by the
  operator: the folder is faster and free, the bucket makes the machine disposable.
- A blob is a sealed pack of 32 to 64 MiB named by its BLAKE3. Changes and folders go in packs
  apart from file chunks. A pack's trailer is its index, so the server's map from chunk to pack
  is derived: rebuilt from trailers, never the truth.
- A `Put` is acknowledged when its chunks are checked; `Head_Set`, `Bookmark_Move` and
  `Cache_Put` answer only once every pack they depend on is durable in the blob store.
- Each org has its own packs, and its cache has packs apart from its repositories', so no org
  learns what another holds and the cache's eviction never touches history.
- Sweep is by pack: none of it live, delete; less than half live, rewrite; else leave. What no
  ref reaches is kept seven days, which covers a push cut midway and a machine that was offline.
- The cache's map from key to output is derived state on the server's disk with a periodic
  snapshot to the blob store: losing it empties the cache and breaks nothing.

How the `store` package grows a remote pack layout, or whether the server's packs are a layer of
`kai/hub` over `Blob_Store`, is decided in increment 5b with its numbers; clients keep `store` as
it is.

### 3.3 Wholeness marks

A ref moves only to a head whose closure is on the server. The check walks from the new head and
stops at changes already marked whole (a mark per change, written when its check passes), so it
costs what is new.

---

## 4. Protocol (`kai/7`)

- **Connection.** TCP, the Noise NNhfs handshake as today (X25519 and ML-KEM-768, each end signs
  the handshake hash with its device key), prologue `kai/7`. The client names the server's key
  and refuses another.
- **Limits before identity.** An accepted connection has a deadline for its handshake and for
  its first request; the server bounds how many connections one address holds before a key is
  proved and how many are unproved in all. After the handshake, limits are per key.
- **Frames.** As today: a u32 length and one sealed message of at most `FRAME_MAX`. A message is
  a kind, a request id and a body; an answer carries the id of its request, so requests pipeline
  and a long transfer never blocks a short question.
- **Scope of a session.** After the handshake the session is the device key's. `Token_Use` adds
  the scopes of a token. Every request names its org; the server reads the role once per session
  and org and again when the org's document version moves.

| Request | Body | Answer |
| --- | --- | --- |
| `Org_Create` | id, name, person, device, operator credential | ok |
| `Org_Read` | org | name, members, repositories (invites and tokens for admins, never secrets) |
| `Member_Set`, `Member_Remove` | org, member | ok |
| `Repo_Set`, `Repo_Remove` | org, repository | ok |
| `Invite_Make` | org, role, person, seconds | the invite's secret, once |
| `Invite_Redeem` | org, secret, person, device | the role given |
| `Invite_Drop`, `Token_Drop` | org, hash | ok |
| `Token_Make` | org, scopes, label, seconds | the token's secret, once |
| `Token_Use` | org, secret | the scopes this session gained |
| `Refs_Read` | org, repository | bookmarks, heads |
| `Graph` | org, repository, want, have[] | the chunks of every change and folder `want` reaches that no `have` does, then done |
| `Missing` | org, space, addresses[] | one bit per address |
| `Put` | org, space, chunks as the store keeps them | ok, or over quota |
| `Get` | org, space, addresses[] | `Chunks` in order, `Lack` for those not there |
| `Head_Set` | org, repository, target | ok, or how many objects are missing |
| `Bookmark_Move` | org, repository, name, expect, next | ok, `Moved` with where it is, or missing objects |
| `Lock_Take`, `Lock_Release`, `Locks_Read` | org, repository, paths, seconds, steal or force | the holder, or `Locked` with who holds it |
| `Cache_Get` | org, namespace, keys[] | an output address per key, zero for a miss |
| `Cache_Put` | org, namespace, key, output | ok, the output that already stands, or missing objects |
| `Watch` | org | events as they happen: bookmark moved, lock changed, note, meeting |
| `Note` | org, member, bytes (bounded) | ok or not connected |
| `Sources`, `Meet` | (increment 7) | members online that hold a revision; each end gets the other's key and addresses |

`space` is a repository's store or the org's cache. Every refusal is an error code and a text
that says what to do, as today.

---

## 5. Flows

- **Commit.** Local, one operation, as today. It signs this device's head record; nothing is
  sent.
- **Push.** `Refs_Read`; the client, which holds its whole graph, lists the changes of its head
  that no ref of the server reaches, then the roots of their records, folders, files and
  attachments; `Missing` on the roots; for the missing ones, `Missing` on their chunks in batches
  of `WANT_MAX`; `Put` what is missing; `Head_Set`. The first `Missing` says how many bytes the push
  will send, and the server refuses it there when the org's quota does not hold them. Round trips
  do not grow with the depth of the tree. A push cut midway starts again at `Missing` and repeats
  nothing.
- **Publish.** `publish_prepare` as today (closes the working change, refuses a conflict), push,
  then `Bookmark_Move` from where this workspace last took the bookmark. `Moved`: update, then
  publish. On ok the server releases the locks its member holds on the paths the change touched.
- **Pull.** `Refs_Read`; `Graph` with the heads held; then the client, which now has every
  folder, lists the files of the new checkout and of the merge sides it lacks (A7) and asks
  `Get` in a window, node chunks first, leaves after, skipping chunks it holds (an edited large
  file fetches only its changed chunks). `update` then runs locally.
- **Clone.** A pull into an empty workspace: graph, then the checkout's files.
- **Lock.** `mirai kai lock <path>` and the editor before it edits an asset no driver merges:
  `Lock_Take`. Unreachable server: a warning, and the edit goes on.
- **Invite and join.** An admin's `Invite_Make` gives one text (the server's address and key, the
  org, the secret). `mirai kai join <text>` connects to that key and redeems it. The admin's
  machine need not be on.
- **Cache.** `fetch`: `Cache_Get` in batch, then `Get` of what is missing. `kept`: an outbox;
  its flush is `Missing`, `Put`, `Cache_Put`. A server that does not answer within a second makes
  the rest of that process build locally.
- **Peers (increment 7).** An open editor tells the server which revisions it holds whole.
  Before a large `Get` the client asks `Sources`; the server introduces it to those online (A4);
  chunks are claimed per source as `claims` does today, the server being one source that has
  everything; a peer that does not connect within seconds is dropped and the download goes on.

---

## 6. Commands

`commit` (local) · `push` (back up this device's head) · `publish` (push, then move main) ·
`pull` · `update` · `lock`, `unlock`, `locks` · `org`, `invite`, `join`, `token` ·
`serve`. `mirai kai agent`, `peers` and `web-login`'s resident agent go; `web-login` becomes a
request.

---

## 7. Increments

Each ends green on `mirai check` and the focal tests of what it touched.

| # | Increment | Adds | Deletes |
| --- | --- | --- | --- |
| 0 | This document and the authority (**built**) | `kai/authority` (`authority.odin`, `org.odin`, `refs.odin`), 8 tests | nothing |
| 1 | Discovery goes | nothing | `agent_beacon_run`, `broadcast4_add`, `agent_gossip`, `agent_heard`, `Heard`, `Gossip_Entry`, `gossip_parse`, `Msg.Peers`, port mapping in the agent (`portmap`, `gateway`, `agent_reach`, `agent_reach_wait`), their options, tests and docs |
| 2 | The session and the server of the control plane | in `kai`: the session with no I/O over an ordered stream, request/answer framing, deadline for the first request; in `kai/hub`: accept loop with limits before identity, a folder `Backing`, every request of section 4 up to `Refs_Read`, server key in addresses, the operator's gate; loopback tests | nothing (unwired) |
| 3 | Push and pull | `Graph`, `Missing`, `Put`, `Get`, `Head_Set`, `Bookmark_Move` with wholeness marks and signature checks; client `push`, `publish`, `pull`, `clone`, `update` with the two kinds of whole (A7) | nothing (unwired) |
| 4 | The switch | `mirai kai` and the editor on the client; quota at write; `Watch` and `Note` | `kai/agent.odin`, `kai/publish.odin`, `kai/control.odin`, the agent's transfer table, the record chain, grants and admissions of `kai/org.odin` and `kai/team.odin`, `Repo_Refs`, `Role.Node`, `Tell`/`Want` messages, `agent_server_attach`, the agent parts of `editor/kai_team*.odin`, `editor/api_kai_team.odin`, `tools/mirai/kai.odin`, their tests; skills rewritten |
| 5 | The split and the cache | `kai/vcs`, `kai/cache`; `Cache_Get`, `Cache_Put` with a store per org, eviction by last use; `cook/kai` source over it | `kai/ddc.odin`, `kai/node.odin`'s quota, `DDC_Set`, `cook/kai/mesh.odin`'s agent |
| 6 | Locks and retention in the product | `lock` commands, the editor's lock marks, device heads that end, sweep on a schedule | nothing |
| 5b | State on a bucket | `Blob_Store` (folder, S3-compatible), packs named by content, packs of changes and folders apart, index rebuilt from trailers, a `Backing` over conditional writes; first, two short trials: concurrent conditional writes on the real bucket, and throughput between the machine and the bucket | the server's dependence on its disk for anything durable |
| 7 | Peers through the server | first the measurement (A3); then `Sources`, `Meet`, claims across sources | nothing |
| 8 | Performance | snapshot on workers, chunks stored without a second compression try, the rest of the audits' list that survives | nothing |

Increments 2 and 3 may merge into `main` while unwired; 4 is where the old path leaves. Nothing
between 1 and 4 repairs code that 4 deletes.

---

## 8. Test plan

One table-driven test per invariant, in the layer that owns it, with temporary stores and
loopback only.

- **Authority (built, `mirai test kai/authority --no-gpu`):** `only_who_may_changes_an_org`,
  `an_org_keeps_its_shape`, `an_invite_admits_one_device_once_within_its_time`,
  `a_token_gives_its_scopes_until_it_ends`, `a_bookmark_moves_only_from_where_its_mover_saw_it`,
  `a_write_that_lost_a_race_is_made_again_on_what_won`,
  `a_lock_holds_until_released_expired_or_stolen`, `hostile_documents_are_refused`.
- **Session and server (2):** a connection that proves no key or sends no request ends at its
  deadline and frees its slot; one address cannot hold the server's unproved connections; a
  client refuses a server of another key; every request of the table by every role over
  loopback; a hostile frame, an answer to no request and a request past its bound end the
  connection; two servers over one backing lose no write.
- **Push and pull (3):** a push cut at every message resumes and repeats no chunk; a ref never
  moves to a head with a missing object; two publishes at once give one ok and one `Moved`, and
  the second lands after an update; a change with a signature that does not verify is refused; a
  clone holds every change and folder and only the checkout's files; an update after a pull runs
  with the server stopped; a checkout of files never fetched says so with the server stopped;
  round trips of a push do not grow with tree depth; the loopback speed test stays.
- **Switch (4):** the existing `cook/kai` and editor flows (publish to main and a paired machine
  pulls it, a publish that would drop main is refused, a project in no org says how to link it)
  on the new path; commit, undo, merge and sandboxes with no server.
- **Cache (5):** a cook takes what another machine built; a key's first output stands; a put
  whose output is not on the server is refused; a token without `Cache_Write` cannot put; a
  server that does not answer costs one timeout per process.
- **Bucket (5b):** a server started over the bucket of one that was stopped serves every ref and
  object with an empty disk; a `Head_Set` is not answered before its packs are in the blob store;
  two servers over one bucket lose no write; a pack is put once however many times it is sent.
- **Peers (7):** a peer the server did not introduce, or of another key, is refused; a peer
  serves no address outside what it checked out of the org; a chunk comes once from several
  sources and what one lacks the server brings.

---

## 9. Open decisions

1. **Server address and key.** Is the default server's key a constant of the build, with
   `MIRAI_KAI_SERVER=host:port#key` to override? *Default: yes.*
2. **Who may make an org on a server.** *Default: an operator credential; `--open` for a server
   that takes anyone, with `--max-orgs`.*
3. **Device head retention.** *Default: 90 days unmoved.*
4. **History retention.** *Default: none; nothing a bookmark reaches is dropped.*
5. **Where the hosted server runs.** The study recommends a free or near-free VM with R2 for
   state. *Default: as recommended; nothing before increment 5b depends on it.*
6. **Retention of old versions of binaries.** The study names it the one lever on the storage
   bill at scale. *Default: none (decision 4) until the bill asks for it.*
