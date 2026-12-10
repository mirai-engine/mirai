# Plan: Kai as a platform with a server authority

Kai's sync with a server as the authority of the control plane: publish and pull are negotiated
transfers, no Kai process stays resident on a member's machine, and derived data is one client of
a generic cache. The local model (changes, trees, conflicts as values, operations, workspaces,
drivers) is the [mirai-kai skill](../.agents/skills/mirai-kai/SKILL.md)'s; what of Kai is
pending outside this plan is in [PLAN_KAI.md](PLAN_KAI.md).

**No backward compatibility.** The wire, the store layout of shared records and the record
formats break freely: no migration, no coexistence on the wire, no old protocol. Existing orgs
and server stores are pushed again.

**Status.** Section 1 is the review of the plan as it was decided. Sections 2 to 6 are the target,
with the built protocol (section 4), packages (section 2) and commands (section 6). Section 7 is
the order of work and the status of each increment: 0 to 4, 6 and 7 are built, 5 and 8 partly,
5b not. Section 8 is the test plan, section 9 what the owner still has to decide.
[Deviations](#deviations-from-the-plan) lists where the build differs from sections 1 to 7 and
why; [Benchmarks](#benchmarks) holds the measured numbers.

---

## 1. Review of the plan

**Verdict: sound, with the amendments below.** One authority per org (a server holding the org,
its refs and its locks as documents), transfers the sender drives, and no resident process, while
what it keeps (store, workspaces, operations, conflicts as values, drivers, sandboxes, Noise,
per-device heads) is the part of Kai that is ahead of Git-shaped systems for multi-gigabyte
binary projects. Nothing in it is impossible. Two parts cannot work as written (relay, peer
authentication), one part is weaker than it reads (hole punching over TCP), and the order should
change.

### 1.1 What holds, checked against the code

- **Server authority deletes more than it adds.** With one authority, membership is a lookup and
  a bookmark is one compare and swap: no signed record chain to walk, no offline grants, no
  tie-break between machines.
- **Objects first, refs last.** The store is content-addressed and its chunks check themselves,
  so an upload needs no trust and can be cut and resumed; only the last step (a ref) needs the
  authority. A publish that loses the race keeps what it uploaded.
- **Negotiated transfer.** A push names one target, sends what the server says it lacks and ends
  with one answer.
- **A generic cache is the right cut for derived data.** `cook/cache.Source` is already the
  boundary; nothing of derived data depends on changes, bookmarks or operations
  (coupling analysis). The mapping key to output is mutable and needs an authority; the output's
  chunks do not.

### 1.2 Amendments

**A1. Steps 1 to 3 are one cut-over, not three rewrites.** Putting server authority under the
previous protocol would rewire what steps 2 and 3 then delete, and deleting everything first would
leave `main` with no collaboration until the new path exists. So the new path is built beside the
old one, unwired, package by package (`kai/authority`, then the server and client of the new
wire, then push and pull), and one increment switches the commands and the editor and deletes the
old path in the same change. No binary ever speaks both protocols. Only the discovery machinery
(beacon, gossip, port mapping) has no successor and nothing new depends on it, so it is deleted
ahead.

**A2. No relay for chunks.** By the plan's own invariant the server holds every object a bookmark
or a pushed head reaches, and the cache accepts a key only once it holds the output. So anything
a member could want from a peer is on the server. When two members cannot reach each other the
fallback is the server itself; a relay would spend the same server bandwidth with more code and a
second trust path. Relay is removed from the plan. (The editor's live session traffic is another
transport and out of scope here.)

**A3. Hole punching over TCP is the weak leg; measure before building.** Kai's transport is TCP
because the kernel's congestion control runs it at the link's speed
([Benchmarks](#benchmarks)). TCP hole punching needs a simultaneous open from the port each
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

Measured on 2026-12-09: a simultaneous open between the Windows PC and the Mac, each binding a
port and connecting to the other's, met on the first attempt with both system firewalls on and
unsigned binaries (each side makes an outbound connection, so no inbound rule is asked), and
two processes of one Windows machine meet the same way. So the increment was built
([Peers](#5-flows)): each end meets from the port its connection to the server leaves from
(`socket_share`), the one a NAT already maps, so it crosses the NATs that keep a port's number;
one that maps ports per destination does not let them meet, and the server alone serves then.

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

**A6. Compare and swap with offline commits: publish is an upload, then one swap.** Commits are
local and never wait. Each is then uploaded by itself as this device's own head (the backup; no
command asks for it), which only this device moves, so it never
races and it makes the objects reachable (retention cannot collect a publish midway, and no
lease is needed). `publish` is that upload and then
`bookmark_move(expect = where this workspace last took main, next = the head)`. `Moved` means
another publish landed: `pull` merges locally (conflicts are values), then publish again; the
first upload is not repeated. The server moves a ref only when everything it reaches is there,
checked from the new head back to changes already marked whole, so the cost is the new changes and
not the history. Each change new to the server has its signature checked on arrival.

**A7. Partial clone holds if "whole" splits in two.** Merge bases need only changes and tree
merges only folders, and both are always fetched. File contents are needed only where both sides
changed a file *and* a driver merges it; a binary with no driver conflicts by address. So:
- `pull` (online by definition) fetches the new checkout's files and the three sides of every
  file a merge driver will read, so its merge into the working copy never needs the network.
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
- **Session invitations.** An editor's offer of a live session is a bounded note the server
  passes to the member's open editor.
- **Live sessions.** A live session of the editor is one of a repository, kept by the server as
  long as the host's watching connection: members with a role of their own in the repository list
  and join it, never outsiders. The server introduces host and guest (`Session_Meet`) with their
  session keys and addresses, its stateless UDP echo (7350/UDP, a token given over TCP) showing
  each end its own; the session then goes directly between the editors, never relayed. A guest
  stands its working copy on the host's revision first, its own edits kept in their change.
- **Notifications.** A moved bookmark, a lock taken and a note reach an open editor over its one
  connection; without one, a client asks.
- **Who holds what.** The server knows only that a member's open editor holds the files of a
  revision of main whole (`Holds`, kept while that connection lives). That picks candidate
  peers; a chunk a peer lacks is answered `Lack` and comes from the server.
- **An org needs a server.** Two machines with no server run `mirai kai serve` on one of them.
  Orgs between machines with no server at all, and derived data shared that way, are lost
  function, accepted.
- **Retention.** Nothing a bookmark reaches is ever dropped by default; a member's head never
  ends by its age, ending once a bookmark reaches it or 30 days after its device left the org; the
  quota refuses a push before it uploads; the cache forgets what nobody asked for in 14 days
  (`--cache-ttl`) and, at its quota, the least recently used down to 85 percent of it.
- **Names.** No two repositories of an org share a name, whatever its case (the authority
  refuses it), and `Role.Node` goes: a server is no member.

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
  sweeps, the pull into a new folder). It goes in with the pull that needs it, behind its own tests.
- **The server is trusted with refs** as a Git host is. Device-signed heads stay, so a client
  can tell whose head a bookmark was moved to; that is evidence, not prevention.
- **Peer-to-peer may not pay.** See A3; it is last and never on the path of correctness.

---

## 2. Target architecture

| Package | Layer | Holds |
| --- | --- | --- |
| `kai` | 4 | Changes, trees, conflicts, operations, workspaces, drivers; device identity, the Noise handshake, frames, the `Msg` kinds, chunk messages, spans and what a machine was told (`Told`). |
| `kai/authority` | 5 | The server's control plane as documents with conditional writes over a `Backing`. |
| `kai/remote` | 6 | The client: the session (requests and answers), push, pull, fetch, publish's bookmark move, locks, watch and notes, the machine's orgs and links (`Team`). |
| `kai/hub` | 6 | The server: accept loop and limits, authority over a folder backing, chunk and cache service, sweep, web view and its one-use links. |
| `kai/cache` | 7 | The generic cache client: keys and outputs in batch, as a member or a token's bearer. |
| `cook/kai` | 7 | What Kai knows of Mirai: drivers, the checkouts a workspace leaves out, the names of secrets, workspace operations, commit, push, publish, pull, switch, undo and redo, resolve, locks, the derived data source. |

- **Identity** is the device's Ed25519 key, proved in the handshake. **Authorization** is the
  server's state. **Tokens** are for bearers with no membership (a build machine): a secret the
  server keeps only the hash of, with scopes and an end.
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
| Org | `org/<org>` | name, cache policy, the device that made it freely on an open server, members (key, role, person, device), who left, repositories (id, name, access, least role, owner, roles), invites and tokens as hashes |
| Refs | `refs/<org>/<repo>` | bookmarks (name to revision, who moved it), the head each device pushed, holds (path, kind, holders), the journal of the last 256 moves (from, to, who, when, why), what was removed for good |
| Log | `log/<org>/<n>` | one line per write of the authority another member sees (when, who, repository, what), in numbered segments: the last is written again whole by compare-and-swap, a full one never changes |
| Uploads | `uploads/<org>/<repo>` | the uploads under way (key, since, renewed), which a sweep keeps |

`Backing` is the one interface under them: `get(name) -> bytes, version`,
`put(name, bytes, expect) -> version | Conflict` (no bytes: the document is removed) and
`list(prefix) -> names`. A folder of files under a mutex (the hub's,
`folder_backing`) and a map in memory (the tests') implement it; an object of a bucket with a
conditional write is increment 5b. The authority reads no clock and draws no secret: the caller
passes who acts (the key its handshake proved), the time and the random bytes.

Rules it enforces (each has a test, section 8): a change is its role's; an org keeps an admin and
never lists the server; repository names are one per org; an invite is one device, one time,
within its time, and ends with the admin that made it; a bookmark moves only from where its mover
saw it, and each move is kept in the journal and in the org's log; a device's head is moved by
that device; a bookmark moves only when no hold keeps a path it changes from its mover; a lock
has no clock and ends when its holder publishes that path or drops it, or an admin drops or
takes it over (`--force`); a rule stands across publishes until an admin drops it.

Why one document per org and per repository rather than a record per item: section 1.2, A10. A
bucket bounds writes per key (about one a second on R2), which bookmarks, heads and locks of one
repository stay far under; a backing answers a throttled write by waiting, not with `Conflict`.
If a repository's refs ever contend, its bookmarks split into a key each with no change above
`refs.odin`.

### 3.2 Chunks and packs

Not built (increment 5b): the server keeps the chunks of each repository in a `store` root of
its own on its disk, `orgs/<org>/repos/<repo>`, and the org's cache in `orgs/<org>/cache`
([`kai/8`](#kai8-built-and-pending)). What follows is the target.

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
- The cache's map from key to output is the store refs of its cache, each with the time it was
  set or last asked for: losing them empties the cache and breaks nothing.

How the `store` package grows a remote pack layout, or whether the server's packs are a layer of
`kai/hub` over `Blob_Store`, is decided in increment 5b with its numbers; clients keep `store` as
it is.

### 3.3 Wholeness marks

A ref moves only to a head whose closure is on the server. The check walks from the new head and
stops at changes already marked whole (a mark per change, written when its check passes), so it
costs what is new. Built without marks: the walk stops at what the repository's refs already name
([Deviations](#deviations-from-the-plan)).

---

## 4. Protocol (`kai/8`)

- **Connection.** TCP, the Noise NNhfs handshake as today (X25519 and ML-KEM-768, each end signs
  the handshake hash with its device key), prologue `kai/8`. Each end says its wire before the
  handshake, so an end of another version is told so at once. The client names the server's key
  and refuses another.
- **Limits before identity.** An accepted connection has a deadline for its handshake and for
  its first request; the server bounds how many connections one address holds before a key is
  proved and how many are unproved in all. After the handshake, limits are per key.
- **Frames.** A u32 length and one sealed message of at most `FRAME_MAX` (`FRAME_FILL` of chunks
  per message). A request is a kind, a request id and a body; its answer (`Ok` or `Fail`, and the
  `Chunks` and `Lack` before it) carries the id. The server serves a connection's requests one
  at a time, in order; a `Put` is not answered, the `Put_End` after it is, so a push sends its
  chunks without waiting.
- **Scope of a session.** After the handshake the session is the device key's. `Token_Use` adds
  the scopes of a token (at most `TOKENS_PER_SESSION`). Every request but `Web_Link` and
  `Orgs_List` names its org; the server reads the session's role in it, and in the repository it
  asks of, again after `ROLE_SECONDS`.

| Request | Body | Answer |
| --- | --- | --- |
| `Org_Create` | org, name, person, device, operator's secret | ok |
| `Org_Read` | org | name, members, repositories (invites and tokens for admins, never secrets; public repositories alone for who is no member) |
| `Member_Set`, `Member_Remove` | org, member | ok |
| `Repo_Set` | org, repository, access, least role, owner repository, name, roles[] | ok |
| `Repo_Remove` | org, repository | ok; its store and its documents leave the server |
| `Invite_Make` | org, role, seconds, person | the invite's secret, once |
| `Invite_Redeem` | org, secret, person, device | the role given |
| `Invite_Drop`, `Token_Drop` | org, hash | ok |
| `Token_Make` | org, scopes, seconds, label | the token's secret, once |
| `Token_Use` | org, secret | the scopes this session gained |
| `Refs_Read` | org, repository | bookmarks, heads, holds, the journal; the bookmarks alone to who reads a public repository as anyone does |
| `Graph` | org, repository, want, have[] | `Chunks` of every change and folder `want` reaches that no `have` does, then ok; to who reads a public repository as anyone does, only of a `want` a bookmark reaches |
| `Missing` | org, repository, addresses[] | the addresses the server lacks |
| `Put`, `Put_End` | org, repository, chunks as the store keeps them | at `Put_End`: chunks and bytes kept, or `Full` past the quota |
| `Get` | org, repository, addresses[] | `Chunks` in order, `Lack` for those not there |
| `Head_Set` | org, repository, target | objects lacking (0: moved), where the head is |
| `Bookmark_Move` | org, repository, expect, next, why, name | objects lacking, where the bookmark is (another value than `next`: someone moved it); `Diverged` when `next` does not come from `expect`: what is published only moves forward, and a revert is a new change with the files of a place the journal keeps; `Locked` with the holder and path of a hold that keeps a changed path from its mover |
| `Audit_Read` | org, limit | the last lines of the org's log, oldest first: an admin's |
| `Hold_Set` | org, repository, kind, least role, force, base, path, holders[] | ok, `Locked` with who holds it, or `Stale` when main's file is not the locker's `base` |
| `Hold_Drop` | org, repository, force, paths[] | how many it dropped |
| `Cache_Get` | org, keys[] | an output address per key, zero for a miss |
| `Cache_Put` | org, key, output | the output that stands, or `Missing` while the output is not whole |
| `Watch` | org (zero: every org, on a session that proved the operator's secret) | ok, then an `Event` of an org as things happen: refs or holds of a repository moved, the org changed, a note |
| `Note` | org, member, bytes (at most `NOTE_MAX`) | how many connections of the member took it |
| `Web_Link` | nothing | a link of the web view that signs a browser in as this device, once |
| `Holds` | org, repository, revision, this end's address and port | ok: a member's open editor holds that revision's files whole and meets members from that port |
| `Sources` | org, repository, revision, this end's address and port | per member online that holds it: its device key, address and port; each of them gets an `Event` `Meet` with the asker's |
| `Orgs_List` | operator's secret | the ids of every org the server keeps; the session may then read every org and watch them all |

`Missing`, `Put`, `Put_End` and `Get` name the repository whose store they ask; the zero
repository (`kai.CACHE`) is the org's cache. Every refusal is a `Refusal` (`Invalid`,
`Unauthorized`, `Missing`, `Exists`, `Expired`, `Moved`, `Locked`, `Busy`, `Full`, `Failed`,
`Diverged`, `Stale`, `Gone`, and `Read_Only` from a replica, naming the server that takes changes)
and a text that says what to do. Addresses on the wire are 16 bytes, an IPv4 one mapped into IPv6,
and a `Get` keeps `GET_WINDOW` (4) address lists in flight. The
requests declared and not served yet are in [`kai/8`](#kai8-built-and-pending).

---

## 5. Flows

The flows as planned; where the build differs, [Deviations](#deviations-from-the-plan) says how
and why.

- **Commit.** Local, one operation; the change is signed by its device; nothing is sent.
- **Push.** `Refs_Read`; the client, which holds its whole graph, lists the changes of its head
  that no ref of the server reaches, then the roots of their records, folders, files and
  attachments; `Missing` on the roots; for the missing ones, `Missing` on their chunks in batches
  of `WANT_MAX`; `Put` what is missing; `Head_Set`. The first `Missing` says how many bytes the push
  will send, and the server refuses it there when the org's quota does not hold them. Round trips
  do not grow with the depth of the tree. A push cut midway starts again at `Missing` and repeats
  nothing.
- **Publish.** What may refuse is asked first (a conflict, a role, a bookmark that moved), then
  the working change closes, push, then `Bookmark_Move` from where this workspace last took the
  bookmark. `Moved`: the close is taken back; pull, then publish. The server diffs the trees of
  `expect` and `next`, refuses `Locked` when a hold keeps a changed path from the mover, and on
  ok drops the mover's locks of exactly the paths it changed.
- **Pull.** `Refs_Read`; `Graph` with the heads held; then the client, which now has every
  folder, lists the files of the new checkout and of the merge sides it lacks (A7) and asks
  `Get` in a window, node chunks first, leaves after, skipping chunks it holds (an edited large
  file fetches only its changed chunks). The merge into the working copy then runs locally.
- **Clone.** A pull into an empty workspace: graph, then the checkout's files.
- **Lock.** `mirai kai lock <path>` and the editor as soon as an asset no driver merges is
  edited: `Hold_Set` with the file's address where the working copy meets main, `Stale` when
  main has another version. Unreachable server: a warning, and the edit goes on. An admin's
  rule: `mirai kai org repo <org> hold <repository> <path> [--least R] [<member>...]`.
- **Invite and join.** An admin's `Invite_Make` gives one text (the server's address and key, the
  org, the secret). `mirai kai join <text>` connects to that key and redeems it. The admin's
  machine need not be on.
- **Cache.** `fetch`: `Cache_Get` in batch, then `Get` of what is missing. `kept`: an outbox;
  its flush is `Missing`, `Put`, `Cache_Put`. A server that does not answer within a second makes
  the rest of that process build locally.
- **Peers.** An open editor tells the server the revision of main it holds whole (`Holds`).
  A `Get` of `SHARE_MIN` leaf chunks or more is cut in batches of `SHARE_BATCH`, taken by the
  download's own connection, `STREAMS`-1 more connections to the server and the members
  `Sources` names (A4). Each pair meets by a simultaneous open within `MEET_SECONDS`, each
  handshake expecting the introduced key; a member serves `Get` alone, of the chunks the
  introduced revision's checkout reaches. What a source does not bring goes back to the
  download's own connection, so a member that lies, lacks or never connects costs seconds and
  no correctness.

---

## 6. Commands

`commit` (local; it then goes up by itself as this device's head) · `publish [bookmark]`
(upload, then move main; `--org` puts the project in an org first) · `pull` (refs, history, the
files of main and its merge into the working copy; with an org and a repository, into a new
folder) · `switch <change>` (the files of a change come by themselves) ·
`lock [path...] [--force]`, `lock --release [path...] [--force]` · `join` ·
`org new|list|show|me|member|repo|audit|invite|token|web` (the last a one-use link of the web
view, asked over the device's connection) · `serve`. The full forms are `KAI_TEAM_USAGE`
(`tools/mirai/kai.odin`) and `hub.SERVE_USAGE`.

---

## 7. Increments

Each ends green on `mirai check` and the focal tests of what it touched.

| # | Increment | Status | Adds | Deletes |
| --- | --- | --- | --- | --- |
| 0 | This document and the authority | **Built** | `kai/authority` (`authority.odin`, `org.odin`, `refs.odin`), 8 tests | nothing |
| 1 | Discovery goes | **Built** | nothing | `agent_beacon_run`, `broadcast4_add`, `agent_gossip`, `agent_heard`, `Heard`, `Gossip_Entry`, `gossip_parse`, `Msg.Peers`, port mapping in the agent (`portmap`, `gateway`, `agent_reach`, `agent_reach_wait`), their options, tests and docs |
| 2 | The session and the server of the control plane | **Built**, the session over the socket rather than without I/O | in `kai`: the session with no I/O over an ordered stream, request/answer framing, deadline for the first request; in `kai/hub`: accept loop with limits before identity, a folder `Backing`, every request of section 4 up to `Refs_Read`, server key in addresses, the operator's gate; loopback tests | nothing (unwired) |
| 3 | Push and pull | **Built**, without wholeness marks | `Graph`, `Missing`, `Put`, `Get`, `Head_Set`, `Bookmark_Move` with wholeness marks and signature checks; client `push`, `publish` and `pull` (into a workspace or a new folder) with the two kinds of whole (A7) | nothing (unwired) |
| 4 | The switch | **Built** | `mirai kai` and the editor on the client; quota at write; `Watch` and `Note` | the agent, its publish and control files, the agent's transfer table, the record chain, grants and admissions of `kai/org.odin` and `kai/team.odin`, `Repo_Refs`, `Role.Node`, `Tell`/`Want` messages, `agent_server_attach`, the agent parts of `editor/kai_team*.odin`, `editor/api_kai_team.odin`, `tools/mirai/kai.odin`, their tests; skills rewritten |
| 5 | The split and the cache | **Partly built**: the cache, its server side and the `cook/kai` source, with tokens for build machines; no `kai/vcs` | `kai/vcs`, `kai/cache`; `Cache_Get`, `Cache_Put` with a store per org, eviction by last use; `cook/kai` source over it | the derived data of `kai`, the node's quota, `DDC_Set`, the agent of `cook/kai` |
| 6 | Locks and retention in the product | **Built** | `lock` commands, the editor's lock marks, device heads that end, sweep on a schedule | nothing |
| 5b | State on a bucket | **Not built** | `Blob_Store` (folder, S3-compatible), packs named by content, packs of changes and folders apart, index rebuilt from trailers, a `Backing` over conditional writes; first, two short trials: concurrent conditional writes on the real bucket, and throughput between the machine and the bucket | the server's dependence on its disk for anything durable |
| 7 | Peers through the server | **Built**, for machines that reach each other's address | the measurement (A3); `Holds`, `Sources`, `Meet`, a download in batches across sources (`kai/remote/peer.odin`) | the `push` command, method and button: a commit backs itself up |
| 8 | Performance | **Partly built**: chunks a sender kept plain are not encoded again; no snapshot on workers | snapshot on workers, chunks stored without a second compression try, the rest of the audits' list that survives | nothing |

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
  `a_role_in_a_repository_is_what_the_org_and_the_repository_say`,
  `a_lock_holds_until_dropped_or_taken_over`, `a_held_path_moves_only_with_its_holder`,
  `write_rule_persists_across_publishes`, `hostile_documents_are_refused`.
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
   that takes anyone, with `--max-orgs`, one free org a device key, three a day an address and
   `--open-quota` (5 GiB) for each.*
3. **Device head retention.** *Default: a member's head never ends by its age; it ends once a
   bookmark reaches it, or 30 days after its device left the org.*
4. **History retention.** *Default: none; nothing a bookmark reaches is dropped.*
5. **Where the hosted server runs.** The study recommends a free or near-free VM with R2 for
   state. *Default: as recommended; nothing before increment 5b depends on it.*
6. **Retention of old versions of binaries.** The study names it the one lever on the storage
   bill at scale. *Default: none (decision 4) until the bill asks for it.*

---

## Deviations from the plan

- **No `kai/vcs` split.** The version control stays in `kai` beside the wire; the client is
  `kai/remote` and the cache's client `kai/cache`. The split would be a pure rename with no
  behavior and would churn every importer.
- **No wholeness marks (3.3).** `history_lacking` runs before every `Head_Set` and
  `Bookmark_Move` and walks from the target to what the repository's refs already name, so every
  ref target is whole by invariant and a mark would say nothing more.
- **Clients keep what the server said last.** `Told` records under `kai-server` hold the org's
  document and each repository's refs as last read; they are what lets a machine work offline
  and the editor show its orgs and repositories with no resident process.
- **Increment 5b (`Blob_Store`, state on a bucket) is not built.** It needs a bucket and the two
  trials on real infrastructure (conditional writes, throughput), and there are no credentials.
  The folder `Backing` and the per-org stores on the server's disk are the only backing.
- **Peers do not cross every NAT (7).** A meeting leaves from the port the server connection
  uses, so it crosses a NAT that keeps that port's number; two members behind routers that map
  ports per destination do not meet, and the server serves them alone. No relay carries their
  chunks.
- **Batches, not `claims` (7).** A download is cut in batches each source takes whole and
  gives back what it lacked, rather than per-chunk claims: the server is a source that has
  everything, so nothing needs a second claimant.
- **No `push` command.** The owner's decision of 2026-12-09: a commit is uploaded by itself
  (`cook/kai` `backup`; the editor's watch thread; `mirai kai commit`), so the verbs are
  `commit` and `publish`.
- **Increment 8 is partly built.** Done: a received chunk its sender kept plain is not encoded
  again (`chunks_take`; the receive path is 2.6x faster); a working copy is listed without opening
  its files (`base.folder_list`; on Windows the listing of 17,000 files after a checkout took 35 s)
  and a checkout leaves the files it wrote settled, so the first snapshot after a clone does not
  read them all again. Not done: snapshot on workers, since the first snapshot is bounded by
  reading the files and the later ones take under a second.
- **Cache eviction.** By the time of each key's store ref, which a hit sets again at most hourly
  (`CACHE_TOUCH`), so the order of use survives a restart with no file beside the store: a key
  older than `--cache-ttl` goes, and at `--cache-quota` the oldest go until the outputs of the
  rest are 85 percent of it, measured by what they read as, since the packs keep what was
  forgotten until a sweep rewrites them.
- **The bookmark's expected value.** A publish reads the repository's refs in the same session
  just before it pushes, refuses a working copy that does not hold main as read
  (`publish_descends`), and moves the bookmark from that value, not from where the workspace last
  took main. The read is the server's own and costs one request; a publish that loses the race in
  between is `Stale` as planned.
- **Holds on a publish.** The server reads the trees of `expect` and `next` to move a bookmark
  (a new bookmark off main is diffed against main), and a hold covers its path and everything
  under it. The client releases nothing after a publish: the move itself drops the mover's locks
  of the paths it changed, in the same conditional write that checks the holds.
- **Quota.** Measured at most once a minute from the size of each space's packs, with what each
  `Put` writes counted as it comes, and checked at each `Put`, refused `Full` at `Put_End`, rather
  than at the first `Missing`: no request says ahead how many bytes a push will send, and
  measuring per request would list the packs each time. The cache's quota is checked the same
  way, and its sweep makes room.
- **A store per repository.** Each repository of an org has its own store on the server, and
  `Put`, `Get` and `Missing` name it: who reads one repository is served nothing of another with
  no walk of what its refs reach, a repository leaves the server whole when its org takes it out,
  and the sweep goes repository by repository. The chunks two repositories share are kept twice;
  the quota still counts an org's repositories together.
- **What a pull brings.** The files of main, and of each merge base of main and the working copy
  the files neither side holds, rather than only the files a driver will read: which files a
  driver reads is known only while merging, and an update after a pull then needs no server.
- **The session is not written without I/O (A10, increment 2).** It runs over the socket of a
  `kai.Conn`, and its tests run a server and its clients in one process over loopback. TCP is the
  one transport, so a second carrier has no user yet.
- **Role per session.** Read again after `ROLE_SECONDS` (2 s), with the scopes of the session's
  tokens, rather than when the org's document version moves: the folder backing returns a
  document's version only with its bytes, so watching the version costs the same read, and the
  time bounds how long a removed member or a dropped token keeps access.
- **`Missing` answers addresses, not bits.** The list is what the client then puts, bounded by
  `WANT_MAX`, and short when the server holds most of what is asked.
- **`Cache_Get` and `Cache_Put` take no namespace.** The client derives the key from the
  namespace and the name (`cook/kai.cache_key`), so the server needs none.
- **The cache's queue is in memory and it has no adapter proxy (A8, 5).** `give` queues an
  output (at most 256, then dropped) that a thread of the client sends, and `fetch` answers the
  hits that came whole; a server away is asked again after a backoff of 1 s doubling to 2 min.
  The server records no writer per key, so an admin's purge forgets what was set or asked for
  since a date, of anyone; no HTTP adapter (sccache, Bazel) exists. What is queued when its
  process ends without `client_close` is lost, as derived data may be.
- **Tokens are the cache's on the client.** A build machine bears one through `MIRAI_KAI_TOKEN`
  for the org's cache; no command pushes or pulls with a token. A build machine is the only
  bearer the plan names (section 2).
- **Unreachable chunks are kept `store.GRACE` (an hour), not seven days (3.2),** and what an
  upload under way sent while it goes on: renewed within 7 days, for 14 at most (`Uploads`). A
  device's head keeps a pushed change reachable while it is a member and `DEPARTED_DAYS` after it
  left, and a push cut and resumed after its upload ended sends again what its `Missing` finds
  lacking.
- **No server key is built in (decision 1).** `MIRAI_KAI_SERVER` alone names the default for
  `mirai kai org new`: no hosted server exists yet whose key a build could carry.

## `kai/8`: built and pending

`kai/8` is one break of every format at once: the wire, the records and the documents. Nothing
of `kai/7` is read or migrated; a server and its machines start again from what each machine
holds.

Built:

- **Wire.** Prologue and banner `kai/8`, a version mismatch said before the handshake, invites
  that begin with `kai8`, the refusals `Diverged`, `Stale`, `Gone`, `Read_Only` and `Mounted`
  named.
- **Records.** `Role` begins at `None`; a tree entry and an object of kind `Mount`
  (`kai/mount.odin`).
- **Mounts.** A repository of the same org at a pinned revision at a path of a project
  (`mirai kai mount`, `kai.mount`): checkout writes what it pins, a snapshot and a commit send
  its edits to its own working change, a merge takes a pin whole or conflicts on it, a publish
  moves the mounted repository's bookmark first, an unreadable one stays absent and kept. The
  server keeps what pins reach, refuses removing a mounted repository without force and verifies
  pins. A private part of a project (`mirai kai private`, `public`) is a mount of a listed
  repository the project owns (`owner_repo`, which the server now keeps).
- **Partial workspaces.** Workspace state v2 keeps the paths a workspace writes; the rest is
  absent (`STAT_ABSENT`) and kept, and only the files of those paths come from the server
  (`pull --only`, `workspace only`).
- **Documents.** `Org` v3 (cache policy, who made it freely, who left, and per repository its
  access, least role, owner and roles), `Refs` v2 (bookmarks with who moved them, heads, holds, a
  journal of moves, what was removed for good), `Uploads` v1, and `org_repo_role`, the one rule of
  who reads and writes a repository. A lock is a hold with one holder and no clock; a rule, an
  admin's, lets its holders or a least role. A backing gets, puts and lists its documents.
- **Server.** A store per repository under `orgs/<org>/repos/<repo>`, the cache apart; the quota
  of an org's repositories together; a repository removed whole; the server's key and operator's
  secret in one file (`serve --key`); its requests served by area, a file each.
- **Safe by default.** A member of role `None`, as a device of no org, reads no repository it
  was not given, hears of none and uses no cache.
- **What is not versioned.** Structural rules in code (`kai/ignore.odin`: `.mirai`, the folders
  of another version control, the checkouts of plugins from git, operating-system litter) and
  one list, `.kaiignore` at the root, versioned, exclusions alone (a name at any depth, a path
  from the root, a folder, `*` within one name), which `mirai new` and `mirai kai init` write. A
  path that comes to be ignored leaves the tree at the next snapshot and stays on disk; no
  checkout writes or removes one, whichever of the two trees ignores it (including all sides of a
  conflicted `.kaiignore`). `status --ignored` lists what is left out and the rule. A publish or
  commit backup to a public repository refuses, before the upload, a path named like a secret that
  its changes add.
- **The instrument.** `mirai kai serve --verify` checks a server's folder with no server running
  and is the oracle of the tests of its data; a test stops a server at a named point (`Pauses`);
  a harness kills a server process at any moment and verifies what it left
  ([checking a server's
  folder](../.agents/skills/mirai-kai/references/server.md#checking-a-servers-folder)).
- **The sweep with writers.** A sweep of the server keeps what a ref names or reaches by the
  time it ends and what an upload under way sent, reclaims nothing of a repository where a ref
  reaches an object that does not read, and ends heads by what reaches them and who left
  ([sweep and retention](../.agents/skills/mirai-kai/references/server.md#sweep-and-retention)).
  `serve --reclaim` takes the dead off the disk at once, but what an earlier process wrote within
  `store.GRACE`. The tests of three orders of events (a ref moved during the mark, an upload
  longer than the grace, an object that does not read) pass; so does the soak, on 2026-12-09 for
  600 s with 2,095 sweeps to their end and every push taken, and the kill harness with reclaim,
  200 deaths and 158 publishes.
- **Admission and stop.** Devices of no org hold few seats together and fewer from one address,
  with short frames and nothing kept for chunks until asked; `Missing` says what the quota leaves,
  so a push that does not fit sends nothing; `Org.departed` records who left, whose heads stay 30
  days; the server stops clean on a signal, after what it answered for, with each document and
  its folder synced; a commit waits 2 s for its backup.
- **Removed for good.** An admin's `org repo obliterate` adds every version of a path to
  `Refs.obliterated` and records a move with `why` `Obliterate` without writing history again;
  a path still in `main` first leaves it in a forward change (`--including-tip`). The server's
  sweep, `serve --verify` and `history_lacking` take those files as tombstones and reclaim them
  at once; a ref to a tree that names one and an upload of one are `Gone`; a member reclaims at
  its next pull and a checkout leaves them off the disk with a warning
  ([removed for good](../.agents/skills/mirai-kai/references/org.md#removed-for-good)). An
  upload is refused at its root chunk, so leaves of a refused file sent before go at the next
  sweep.
- **Web view.** A browser signs in by a one-use link its device asks for over its own connection
  (`Web_Link`, `mirai kai org web`), within 5 minutes, into a session of 24 hours that sees what
  that device's roles let it see; links and sessions live in memory, bounded per device and in
  all. `SERVER_CONNECTIONS` stays 256 until a
  Linux server is measured with 1,000 and 4,096 watchers (`many_watchers_say_what_a_seat_costs`).
- **Replicas.** `serve --replica-of <server> --operator <hex>` follows another server live with
  its operator's secret (`Orgs_List`, a `Watch` of every org): org and refs documents byte for
  byte, each ref's history and the files it reaches, again on every event and in full every
  `REPLICA_ROUND_SECONDS` and after each reconnect (backoff 1 s to 30 s). It serves reads and
  refuses every change `Read_Only`, naming the primary; started without the flag it is a server
  of its own, its folder verifying clean. Not followed: the cache, the audit log, uploads under
  way. A token's scopes are only of its org, so following a server is the operator's.
- **Both families.** A server listens on one dual-stack socket (`--host ::`), names IPv6 hosts in
  brackets and carries every address as 16 bytes; members of either family meet.
- **Roles per repository.** A repository is for the org, for anyone to read or for the members
  it lists, with a least role and roles of its own, set by an admin's commands (`org repo
  access`, `org member --role none`, `kai.org`). Everything the server answers goes by the role
  in the repository; who reads a public one as anyone does is given what was published alone
  (bookmarks and what they reach: no head, hold or journal), and is introduced to nobody.

Pending:

- Storage behind a bucket: the backing's `list` and the one owner of "this store exists" are the
  seams it will use.

## Benchmarks

Measured on 2026-12-09 at `ec86d66dd`, dev build. Client and loopback server: a Windows 11 PC
(Ethernet, NVMe). LAN server: a MacBook Air M4 on Wi-Fi (802.11ax, 5 GHz, 80 MHz). The projects
are copies of real ones: hotel-corridor (572 files, 0.9 GB), bo3 (17,295 files, 7.5 GB on disk,
6.75 GB of chunks) and Origins (13,925 files, 8.2 GB on disk, 5.4 GB of chunks). Cold: the other
end holds nothing. Warm: it holds everything. CPU is process time, client / server, in seconds.

### Loopback (one machine, server and client)

| Step | hotel-corridor | bo3 | Origins |
| --- | --- | --- | --- |
| `init`, the first snapshot | 3.7 s | 71.2 s | 48.9 s |
| `publish`, cold | 2.2 s, 457 MB/s, CPU 1.4 / 1.5 | 18.4 s, 383 MB/s, CPU 9.7 / 12.9 | 13.9 s, 403 MB/s, CPU 6.8 / 9.9 |
| `publish`, warm | 0.38 s | 0.80 s | 0.74 s |
| `commit` of an edit | 0.20 s | 0.61 s | 0.61 s |
| the upload of that commit (its backup) | 0.35 s | 0.67 s | 0.66 s |
| `publish` of that commit | 0.42 s | 0.77 s | 0.70 s |
| `pull` into a new folder, cold (clone and checkout) | 3.6 s, 274 MB/s, CPU 3.0 / 1.0 | 49.1 s, 140 MB/s, CPU 40.5 / 6.9 | 44.5 s, 124 MB/s, CPU 35.0 / 5.2 |
| `pull`, warm | 0.26 s | 0.49 s | 0.53 s |
| `status` right after the clone | 1.0 s | 0.9 s | 0.7 s |
| `publish` of a new 32 MB file | 0.61 s | 1.3 s | 1.5 s |
| `pull` that brings those 32 MB | 1.4 s | 1.0 s | 1.0 s |

The cold pull of bo3 and Origins is bounded by the client's processor (one core decoding each
chunk to check it and again to write the file), not by the server or the wire; hotel-corridor is
mostly plain chunks and is not.

### Loopback after the review fixes

Measured on 2026-12-09 at `b555b6582`, dev build, the same machine and projects, one round. It
has the checkout and the snapshot on jobs, the received chunks in few writes
([where the pull went](#where-a-cold-pull-went)) and sockets with the buffers they ask for: until
this commit `net.set_option` gave every Kai socket a buffer of an unrelated size
(`base.socket_option`), so the rounds above ran with windows that changed from run to run.

| Step | hotel-corridor | bo3 | Origins |
| --- | --- | --- | --- |
| `init`, the first snapshot | 1.4 s | 13.0 s | 9.4 s |
| `publish`, cold | 2.4 s, 421 MB/s, CPU 1.3 / 1.5 | 16.9 s, 419 MB/s, CPU 7.7 / 12.4 | 13.6 s, 415 MB/s, CPU 6.3 / 9.9 |
| `publish`, warm | 0.40 s | 0.76 s | 0.75 s |
| `commit` of an edit, with its backup | 0.44 s | 1.06 s | 0.81 s |
| `publish` of that commit | 0.37 s | 0.77 s | 0.69 s |
| `pull` into a new folder, cold (clone and checkout) | 1.9 s, 576 MB/s, CPU 3.5 / 1.3 | 17.8 s, 396 MB/s, CPU 39.8 / 7.9 | 15.1 s, 375 MB/s, CPU 35.5 / 5.4 |
| `pull`, warm | 0.23 s | 0.46 s | 0.53 s |
| `status` right after the clone | 0.3 s | 1.0 s | 0.9 s |
| `publish` of a new 32 MB file | 0.64 s | 1.1 s | 1.3 s |
| `pull` that brings those 32 MB | 0.58 s | 1.0 s | 1.1 s |

The cold pull of the projects of many files went from 49.1 s and 44.5 s to 17.8 s and 15.1 s.

### A download across sources (loopback)

Measured on 2026-12-09 at `90b87d1e8`, dev build, the same machine and projects: the cold `pull`
into a new folder, whose leaf chunks now come in batches over the download's own connection and
`STREAMS`-1 more to the server.

| Project | One connection (`ec86d66dd`) | Across sources |
| --- | --- | --- |
| hotel-corridor | 3.6 s, 274 MB/s | 2.9 s, 357 MB/s, client CPU 5.2 s |
| bo3 | 49.1 s, 140 MB/s | 51.5 s, 135 MB/s, client CPU 51.6 s |
| Origins | 44.5 s, 124 MB/s | 40.4 s, 138 MB/s, client CPU 44.0 s |
| one 800 MB file of noise in an empty project | | 2.2 s, 415 MB/s |
| the same with an editor of the machine holding it | | 2.2 s and 2.0 s, 408 and 479 MB/s |

The project of few large files gains a third. bo3 and Origins do not move: their client still
spends about one core for the whole pull, and since each connection now checks its chunks on
its own thread, that core is not the checking ([where the pull went](#where-a-cold-pull-went)).
Both stay above what a gigabit link carries. In the last row an open editor of the same machine
(`mirai session start` on a clone of the project, its own store) was introduced to both downloads as
a member: `kai.status` showed `members_met` 2 and `members_sent` 3,648 of the 19,374 leaf chunks the
two downloads asked, the rest came from the server, and each clone's `status` was clean.

Across the two machines only the meeting itself was run (A3). The downloads were not measured
again on the LAN at this commit: the Mac's VPN kept it from reaching the PC's address.

### Where a cold pull went

Measured on 2026-12-09 from `8847acc40`, dev build, loopback through the Python relay, bo3 into a
new store and folder, while other agents built on the machine (each number twice where two are
given). Temporary timers, removed afterwards, split the pull of the base (54.5 s with them):

| Part | Wall | Inside it |
| --- | --- | --- |
| refs and history | 0.3 s | |
| files lacking (`files_lacking`) | 2.9 s | each file a cold store misses read the store's root again |
| tree walk | 1.3 s | |
| leaf chunks, 4 connections | 10.5 s | thread time: receive 7.8 s, lookups 6.1 s, store puts 29.5 s |
| checkout, one thread | 36.8 s | create, close and rename 11.2 s, read and decode 10.7 s, a stat per folder of each path 5.8 s, write 4.4 s, stat 2.8 s, folders 1.3 s |

| Change | Cold pull of bo3 |
| --- | --- |
| base | 66.7 s and 41.7 s (51 s in the table above) |
| the checkout writes its files on jobs | 30.3 s and 29.6 s (checkout 36.8 s to 17.8 s and 16.6 s) |
| a new file goes in place; rows from one listing per folder, no stat per file | checkout 16.6 s to 13.0 s, then 9.3 s and 9.4 s |
| `files_lacking` reads the root once | 2.9 s to 0.2 s; pull 20.5 s |
| the chunks of a message go into the pack in few writes (`store.receive_chunk`) | leaf chunks 7.1 s and 7.8 s to 6.1 s; pack writes 109,000 to 7,300 |
| all of them | 16.4 s and 18.2 s (435 and 390 MB/s), client CPU 39.0 s and 38.7 s |
| hotel-corridor, base and all of them | 2.9 s and 3.4 s, then 2.1 s and 1.6 s |

What bounds it now, of 16.6 s: the checkout (9.1 s) is the file system's. Each create and stat
costs about three times more with 16 threads than with 6, and the phase takes the same 12 s with
either, so a resource of the machine is shared, not the client's threads; a 16-thread `robocopy`
of the same 17,294 files from the page cache takes 7.4 s. The leaf chunks (6.1 s) are bounded by
the store's one open pack, written by one writer at a time: 8 connections instead of 4 took them
to 5.9 s while the threads' time in the store's writes tripled. What is left on the client is
under 10% each; overlapping the checkout with the download is the next larger step.

### LAN (PC client, server on the Mac)

Raw TCP between the two machines, a plain Python sender and sink, 8 s runs: PC to Mac 109 to
114 MB/s; Mac to PC 76 to 101 MB/s (the Wi-Fi sender settles on one of two rates, about 77 or
about 99 MB/s, from run to run). Both machines' firewalls refuse inbound connections to an
unsigned binary, so the server was reached through a Python TCP relay on its machine. Only
hotel-corridor was run across machines: the Mac had 6.7 GB free.

| Step | Result | Of raw TCP |
| --- | --- | --- |
| `publish`, cold (PC to Mac, 985 MB) | 9.2 s, 107 MB/s, client CPU 1.3 s | 94 to 98% |
| `publish`, warm | 0.37 s | |
| `commit`, its upload, `publish` of an edit | 0.22 s, 0.36 s, 0.38 s | |
| `pull` into a new folder, cold (Mac to PC, 1018 MB), five runs | 14.6 to 16.2 s, 61 to 70 MB/s, client CPU 3.4 to 3.8 s | 66 to 91% |
| the same without its checkout (1.3 s) | 72 to 77 MB/s | 72 to 100% |
| two cold pulls at once | 43 + 45 MB/s | |
| `pull`, warm | 0.27 s | |
| `publish` of a new 32 MB file | 0.79 s, 41 MB/s | |
| `pull` that brings those 32 MB | 1.6 s | |

The upload fills the link. The download does when the Wi-Fi sender is at its lower rate and
stays near 72 MB/s when it is at the higher one; two pulls at once move 88 MB/s together, so one
download does not always fill that link. Neither processor is busy (3.5 s of client CPU in 15 s),
and the cause is not isolated: in every download measured the relay sat on the sending machine.

An earlier round with the roles swapped (server on the PC behind the relay, the Mac as client,
at `40d41a41e`, before the receive path was made faster) gave a cold pull of 902 MB at 86 MB/s
against 115 MB/s raw, a fetch on demand of 19 MB at 76 MB/s and an upload of 64 MB at 64 MB/s
against 73 MB/s raw.

### Function across the two machines

Run at `40d41a41e` with the server on the PC and clients on both: making an org, invite and
join, commit, its upload, publish, pull into a new folder with files on demand (those of one change
moved 19.1 MB once and nothing the second time), locks seen from the other machine, and the server
down (nine commits made offline, the upload refused with the server named, all of them uploaded once
it returned). The publish race: each machine published 25 changes in a loop against the other; the
PC was refused twice as stale and published again after an update, the Mac never; main ended with
the 50 changes, no conflict and nothing lost. The cache service and the web view ran in the
packages' tests and the one-machine smoke run, not across machines.
