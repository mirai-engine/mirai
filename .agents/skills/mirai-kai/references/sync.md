# Sync: the connection, backup, publish and pull

How a machine and its org's server move history, refs, locks and the cache (`kai/noise.odin`,
`kai/wire.odin`, `kai/chunks.odin`, `kai/reach.odin`, `kai/remote`, `kai/cache/cache.odin`,
`kai/remote/peer.odin`, `kai/hub/server.odin`, `cook/kai/team.odin`, `cook/kai/locks.odin`,
`cook/kai/shared.odin`), and why. Everything is Odin on `core:crypto` and `core:net`: no C
library and no HTTP; the one UDP is the server's echo of live sessions
([live sessions](#live-sessions)). The server never calls a machine: a machine connects, asks, is
answered and closes.

## The connection

- Noise NNhfs (the KEM extension for hybrid forward secrecy) with X25519 and ML-KEM-768,
  ChaChaPoly and SHA-256 (`NOISE_PROTOCOL`), prologue `kai/9` (`NOISE_PROLOGUE`, raised with each
  change of the messages, with the banner `KAI0009`). Before the handshake each end sends the eight
  bytes of its wire (`WIRE_BANNER`), the dialing end with its first message behind them: an end of
  another wire is told so at once (`Error.Version`, "update Mirai"), and nothing waits on a
  handshake that cannot end (`an_end_of_another_wire_is_a_version_mismatch_at_once`). The banner and
  that first message go in one send and the other end's banner is read whatever became of it, so two
  ends of different wires are each told `Version`, never that the line carries nothing
  (`two_ends_of_different_wires_are_each_told_so`). Banners and handshake together have
  `HANDSHAKE_SECONDS` (10), however an end spaces its bytes. Then: `-> e, e1`; `<- e, ee, ekem1`
  with the server's key and its signature of the handshake hash; `->` the machine's key and its
  signature.
- The session keys come from both the X25519 and the ML-KEM secret, so a recording of the stream
  stays closed unless both break. Each end proves its Ed25519 device key by signing the hash at
  that point: a man in the middle holds two hashes and no signature of either side over its own.
- A machine names a server `host:port#<key hex>` (`server_parse`, `server_text`; an IPv6 host
  in brackets, `[::1]:7350#...`), as `mirai kai serve` prints it, and dials expecting that key
  (`session_open`): another key is `Unauthorized`, so the first connection to a server is
  authenticated with no certificate. The server learns the machine's key and decides by the org's
  documents what it may do.
- Why not TLS: the device key is the Ed25519 key that signs every change, so one key per device
  suffices and no certificate authority is involved; NN with a signature over the hash gives
  mutual authentication with that key alone.
- One TCP stream per session, on `KAI_PORT` (7350) unless the server says another, so the
  kernel's congestion control runs at the link's speed. `socket_tune` sets no delay, keep-alive,
  4 MiB buffers and `SEND_SECONDS` (30): an end that takes nothing for that long ends the
  connection. A dial gives up after `DIAL_SECONDS` (5) or once its `cancel` is set; the
  handshake, after `HANDSHAKE_SECONDS` (10). Its keys live on the stack of `conn_dial` and
  `conn_accept` and are zeroed before they return; a connection keeps only its session ciphers.
  A handshake takes each message once, in its order and on its side
  (`noise_handshake_refuses_steps_out_of_order`); a failed one leaves the accepted socket to its
  caller (`a_failed_handshake_leaves_the_accepted_socket_to_its_caller`).
- The three handshake messages have fixed sizes, so neither end reads a length it did not
  authenticate. Every frame after them is a u32 little-endian length and one ChaChaPoly-sealed
  message of at most `FRAME_MAX`, its `Msg` kind first. A length past its bound, a frame that does
  not open or a message that does not parse ends the connection.
- A `Session` (`kai/remote/session.odin`) is one connection, opened by whoever needs it and
  closed when it is done: nothing listens on a machine and nothing runs between two calls. A call
  waits for its answer up to `REQUEST_SECONDS` (60) of silence, and `cancel` ends every wait.
  What goes wrong beyond a refusal ends the session (`session_fail`), and every call after it is
  `Unreachable`: an answer or an event that does not parse whole, carries another id or more
  than was asked is `Corrupt` (`hostile_answers_end_the_session`), and a refusal's text keeps
  no control byte. A session that watches ([watch](#watch-and-notes)) asks on the same connection:
  the events that come while a request waits for its answer are kept, up to `EVENTS_HELD` (16),
  and `event_wait` gives them first; one past those is let go and `event_wait` then says so once
  (`lost`), so whoever watches reads again what events name. `progress` counts the chunks, bytes and
  total of an upload or a pull, atomically, for another thread to show.

## Requests and refusals

- A request is its kind, a u32 id its asker chose and its body; every request names its org first.
  The server answers `Ok` (the id, then what it answers) or `Fail`
  (the id, a `Refusal` and a text that says what to do), after the `Chunks` and `Lack` of a `Graph`
  or a `Get`, which carry the id too. A `Put` is not answered: the `Put_End` after it is.
- The server serves one request of a connection at a time, in order; a body that does not parse
  whole, or a chunk that is not its address, ends the connection. Its limits before a key is
  proved are in [limits](server.md#limits-and-quotas).

| Request | Body | Answer |
| --- | --- | --- |
| `Org_Create` | org, name, person, device, operator's secret | ok |
| `Org_Read` | org | the org's document as its reader may see it |
| `Member_Set`, `Member_Remove` | org, key (role, person, device) | ok |
| `Repo_Set` | org, repository, access, least role, name, roles[] | ok |
| `Repo_Remove` | org, repository | ok; its store and its documents leave the server |
| `Invite_Make` | org, role, seconds, person | the invite's secret, once |
| `Invite_Redeem` | org, secret, person, device | the role given |
| `Invite_Drop`, `Token_Drop` | org, hash | ok |
| `Token_Make` | org, scopes, seconds, label | the token's secret, once |
| `Token_Use` | org, secret | the scopes this connection gained |
| `Refs_Read` | org, repository | the repository's refs document, its holds in it |
| `Graph` | org, repository, want, have[] | `Chunks` of every change and folder `want` reaches that no `have` does |
| `Missing` | org, repository, addresses[] | the bytes the org's quota leaves there, then those the server lacks |
| `Put` | org, repository, chunks | none: the `Put_End` after it answers |
| `Put_End` | org, repository | chunks and bytes kept, or the first refusal |
| `Get` | org, repository, addresses[] | `Chunks` in order, `Lack` for those not there |
| `Head_Set` | org, repository, target | objects lacking (0: moved), where the head is |
| `Bookmark_Move` | org, repository, expect, next, why, name | objects lacking, where the bookmark is; `Diverged` when next does not come from expect; `Locked` with the hold in the way |
| `Audit_Read` | org, limit | the last lines of the org's log, oldest first: an admin's |
| `Hold_Set` | org, repository, kind, least role, force, base, path, holders[] | ok; `Locked` with who holds it; `Stale` when main has another version |
| `Hold_Drop` | org, repository, force, paths[] | how many it dropped |
| `Cache_Get` | org, keys[] | an output address per key, zero for a miss |
| `Cache_Put` | org, key, output | the output that stands for the key |
| `Cache_Stats` | org | the bytes of the cache's packs and its keys |
| `Cache_Purge` | org, since | how many keys set or asked for since were forgotten: an admin's |
| `Org_Policy` | org, policy | ok: who writes the cache (`Cache_Policy`), an admin's |
| `Watch` | org | ok, then an `Event` whenever a ref, a hold or the org moves |
| `Note` | org, member, bytes | how many connections of that member it went to |
| `Presence` | org, repository | each member with a role of its own there but the asker, and how many of its connections watch the org |
| `Holds` | org, repository, revision, ip, port | ok; on a connection that watches the org |
| `Sources` | org, repository, revision, ip, port | the members that meet the asker: key, ip, port |

- `Missing`, `Put`, `Put_End` and `Get` name the repository whose store they ask; the zero
  repository (`kai.CACHE`) names the org's cache. The Puts one `Put_End` answers are of one store.
  Address lists go `WANT_MAX` (4096) at a time, and a `Get` keeps up to `GET_WINDOW` (4) of them
  in flight on its connection, so a link's round trip is paid once per window rather than once
  per list (`pipelined_get_fills_high_latency_link`).
- An ip on the wire is 16 bytes, an IPv4 address as `::ffff:a.b.c.d` (`kai.Ip`, `ip_of`,
  `address_of`), so members of either family meet
  (`an_address_of_either_family_crosses_the_wire_as_sixteen_bytes`).
- `Repo_Set` carries what a repository's entry of the org holds: its access (`Org`, `Public`,
  `Listed`), its least role and the roles it lists, each a member's, sorted by key. `Hold_Set` of
  kind `Lock` names its taker as its one holder and no role; `base` is the address of the file where
  the locker's working copy meets main (zero: none, and always zero for a `Rule`). `Locked` carries
  after its code the key behind the hold in the way and the hold's path.
- `Refs_Read` gives who reads a public repository as anyone does its bookmarks alone, and
  `Graph` serves it a `want` only when a bookmark reaches it
  ([roles](org.md#roles)); any other `want` is `Missing`, as a change the server does not hold.
- `Refusal`: `Invalid` (a body or an argument out of its range), `Unauthorized` (the role does
  not allow it), `Missing`, `Exists`, `Expired`, `Moved`, `Locked`, `Busy` (a bound, the document
  kept changing or a repository that is being removed: try again), `Full` (the org's quota),
  `Failed` (the server could not read or write its state), `Diverged` (a bookmark asked to move
  to what does not come from where it is), `Gone` (what an admin removed for good: a ref moved to
  a change whose tree still names it, or an upload of it), and `Stale` (smart lock
  on another version of a file). The client takes them as `kai.Error` (`Moved` and `Diverged` are
  `Stale`, `Full` is `No_Space`, `Busy` is `Unreachable`, `Gone` is `Missing`) and `session_why`
  gives the server's text.
- `Obliterate` (org, repository, objects[] up to `OBLITERATED_MAX`) answers how many of them were
  not removed for good yet: an admin's ([removed for good](org.md#removed-for-good)).
- A chunk on the wire (`kai/chunks.odin`) is its address, its codec, its size and its frame as the
  sender's store keeps it, so nothing is encoded again to be sent, and a message fills up to
  `FRAME_FILL`. The receiver checks each against its address before it keeps it; one its sender
  kept plain is kept plain, not encoded again, and the chunks of a message go into the store in
  few writes rather than one each (`chunks_take`, `store.receive_chunk`).

## Push

The upload under a commit's backup and a publish; no command runs it alone. It runs by itself
after every commit (`cook/kai` `backup`, [commit and publish](org.md#commit-and-publish)) and
inside a publish, before the bookmark moves.

- `remote.push` sends what a revision reaches that the server lacks, found without walking a tree
  once per level: the machine holds its own history, so `Span` lists what is new against what the
  server's refs name (`known`), and `Missing` asks which of those objects the server lacks (files
  first, then folders, then changes, each before what names it), then which of their chunks, and
  `Put` sends those. A push cut midway starts again at `Missing` and repeats nothing. What the
  chunks take as the store keeps them is weighed against the room `Missing` said the org's quota
  leaves (`Session.room`): a push that does not fit sends nothing and is `No_Space` with both
  numbers.
- `push_head` then moves this device's head (`Head_Set`). The server checks first that every
  object the target reaches beyond its refs is whole and every new change signed by its author
  (`history_lacking`), commits its store, and only then moves the head: a change nobody signed is
  `Unauthorized` and never stands (`a_server_keeps_no_head_it_cannot_stand_behind`). When objects
  still lack (an upload another machine left midway seemed to hold them), the push runs again
  asking every chunk (`deep`), then gives up with `Missing`.
- A file this machine never held and the server lacks cannot go from here: `t.why` says so.
- `cook/kai` `backup` sends the commit `backup_pending` names (the newest one the server, as it
  said last, does not hold; none for a reader or a project in no org) as this device's head; it
  is a writer's, reads the store alone so it runs beside whatever works on the project, and with
  the progress of `remote.Progress`, `backup_text` says what it uploaded or that the server had
  it. `mirai kai commit` waits `BACKUP_WAIT` (2 s) for a server that does not answer, from the
  dial to the end of the handshake (`within`), then returns with the commit made; it goes up with
  the next one.

## Publish

- `cook/kai` `publish` asks first, with the working change still open, everything that may
  refuse: it snapshots; a file in conflict (`publish_conflicts`, naming the files and `mirai kai
  resolve`); a plugin from git pinned at a commit nobody can bring; a project in no org (with
  `join`, `mirai kai publish --org`, it goes into the org here); a reader's role; then it opens
  one session, reads the repository's refs and the history they name (`refs_sync`) and refuses a
  working copy that does not hold where the bookmark is now (`publish_descends`: `Stale`,
  [commit and publish](org.md#commit-and-publish)).
- Only then it writes the working change as the publish closes it to the store alone
  (`publish_closed`, `vcs.change_close`: an object no view names yet), uploads it as this
  device's head ([push](#push)) and moves the bookmark from where it read it to the change
  (`Bookmark_Move`, a compare-and-swap). The server moves it only from `expect`, only to a
  history it holds whole, as for a head, only to a change that comes from `expect`
  ([shared bookmarks](org.md#shared-bookmarks-and-device-heads)) and only when no hold keeps a
  path the move changes from its mover ([locks](#locks)); `why` says whether the move publishes
  or reverts, and the journal keeps it.
- Until the server moved the bookmark, the operation log and the working copy are exactly as
  they were. Whatever fails before that (the upload, the server's refusal, or another machine
  that published between the read and the move: `Stale` with `t.why` "someone published main
  meanwhile: mirai kai pull (Pull in the Kai tab) takes it, then publish again") leaves no
  operation behind, so a redo has nothing to do again and the working change is open with its
  edits. What went up stays on the server as this device's head, so the next publish uploads
  nothing again.
- Once the server moved it, one operation closes the working change as the revision the server
  holds (`close_as`: `vcs.change_new` with `closed`) and checks nothing out; an undo takes that
  one operation back. A process that dies between the server's move and that operation leaves the
  bookmark on the closed change and the working change open under the same id: the next pull
  closes it there (`integrate`) with no merge and no conflict, and what the files hold beyond it
  is the new working change's. `a_publish_that_is_refused_leaves_the_working_change_as_it_was`,
  `a_push_a_publish_and_a_pull_go_through_the_server`.
- `Publish_Options.retry` (`mirai kai publish [bookmark] --retry`, the tab's Pull and publish
  again) pulls the bookmark it publishes into the working copy first, and stops there when the
  pull left a file in conflict. `a_publish_that_would_drop_main_is_refused`.
- After the move it reads the refs again and says what went up (`publish_text`). `mirai kai publish`
  and the other transfers of `mirai kai` redraw a line of MB, chunks and MB/s while they run on a
  terminal, and print the total at the end.

## Pull

- A machine always holds every change and folder of what it pulled, so a log, a diff of names,
  merge bases and a status never need the server, and the files of what it stood on; a file
  of another change comes when something reads it.
- `team_refs_sync` reads a repository's refs and brings, for every bookmark and every device's
  head, the history it names that is not here (`pull_graph`: one `Graph` with what is held as
  `have`, answered with the chunks of every change and folder in order), then keeps the refs as a
  `Told` record. `orgs_sync` does it for every repository of every org of the machine: what the
  views show is then what the servers hold.
- A partial workspace brings the files of the paths of its list alone
  ([partial workspaces](model.md#workspaces)); every other check of what is here asks with that
  list too.
- `cook/kai` `pull` (`mirai kai pull [bookmark|person@device]`, `kai.pull`, the tab's Pull) does
  that, brings the files of its target (main with none named; `fetch_files`, skipping the trees
  of the working copy) and, where the target and the working copy both moved, the files of
  their merge bases, then takes the target into the working copy (`integrate`), which asks the
  server nothing: a new working change on the target and on what of the working copy the target
  lacks (the working change, or its parents when it holds no edit and no description), whose
  trees merge. Every local change and edit stays, and a file both sides changed apart is a
  conflict value (`a_workspace_behind_main_pulls_and_keeps_its_work`). A merge whose tree is the
  target's, of changes none of which is described, is on the target alone
  (`a_pull_of_what_main_holds_is_main`). A working copy that holds the target already changes
  nothing (`Pulled.up_to_date`).
- With the server away a pull takes the target as an earlier pull brought it and says so
  (`Pulled.offline`); `Missing`, with why, while nobody published it or its history or files
  never came.
- `fetch_objects` goes down each object level by level, asking only the chunks the store lacks, so
  an edited large file costs what changed of it; what two objects share is asked once; a chunk
  the server lacks is `Missing`.
- `fetch_files` given the repository passes the revision on, so the members that hold
  its files bring part of a large download ([members as sources](#members-as-sources)).
- No verb brings the files of a change by themselves: `files_ensure` brings what a change lacks
  on this machine when a switch, a restore or a diff of its contents is about to read it
  (`switch_to`, `kai.switch`, `kai.restore`), with its history first when only the server's refs
  name it, and asks the server nothing when they are here (`remote.files_lacking`). A switch
  onto several changes brings the files of each and of their merge bases (`merge_bases`, as a
  pull's merge does), which the merge of their trees reads.
  `a_switch_onto_two_changes_brings_the_files_of_what_both_come_from`.
- `project_clone_folder` (`mirai kai clone <org> <repository> [folder]`, `kai.clone`,
  the launcher's Pull) makes a new or empty folder a workspace of the repository
  (`project_clone`), pulls main and writes its files; a folder that is a workspace already is
  taken only when it is one of that same repository, and any other is refused with nothing
  linked or merged into it; `project_pull_folder` pulls main into a
  closed project's folder (the launcher's Pull of a row behind main).
- `project_sync_state` tells a project row, with no lock and no hash, where the working copy is
  against main as the server said last: `Unlinked`, `Unpublished`, `Synced`, `Ahead`, `Behind` or
  `Diverged`, and `main_here` when a pull would need no server.

## Members as sources

The files of a large download come from the server and, at once, from the members of the org
that hold them whole (`kai/remote/peer.odin`, `kai/wire.odin`, `kai/hub/server.odin`). The server
holds every chunk and stays the authority; members only add links.

- An open editor tells its org's server, on its watching connection (`Holds`, a member's), the
  revision of main whose files it holds whole (zero: none), and its address and port as it
  reaches the server (`conn_local`, `conn_port`). `remote.Peers` keeps what it serves: the chunks
  of that revision's checkout, read once when it holds it (at most `PEER_CHUNKS_MAX`, 1<<20; it
  holds none of a larger one) and shared by its meetings. It says it again when main or what it
  holds changes and when the watching connection is another.
- A download (`fetch_objects` of a repository with the revision it is of, as `fetch_files` gives
  it) of at least
  `SHARE_MIN` leaf chunks is cut in batches of `SHARE_BATCH`. Its own connection, `STREAMS-1`
  more connections to the server and up to `SOURCES_MAX` members the server names (`Sources`)
  take a batch as they finish the last, so each brings what its link carries; each chunk is
  checked against its address like anything the server sends. The connections it adds to the
  server bear the token of a download's session that bears one (`token_use`), and a cancel ends
  the download within `RECEIVE_SLICE`.
- For `Sources` the server names members that watch the org, hold that revision of that
  repository and work in it (a role of their own there: `authority.org_repo_peer`), not the
  asker, and only to an asker that works in it too: `Holds` and `Sources` are `Unauthorized` to
  who reads a public repository as anyone does. It sends each an `Event` of kind `Meet` and
  gives each end the other's device key, address and port (`meet_place`: the address and port
  the server sees, or the private address and the port the member named when both come from
  one address); a `Holds` serves every meeting while its connection watches.
- Both ends connect to each other at once (a TCP simultaneous open, `conn_meet`), each binding
  the port its connection to the server leaves from and dialing the other's until they meet or
  `MEET_SECONDS` pass, so nothing listens on a member's machine. Every Kai connection binds its
  port before it dials so that another socket may bind it too (`socket_share`: `SO_REUSEADDR`,
  and `SO_REUSEPORT` on Linux and macOS, which need it on both sockets); a meeting's socket
  closes with a reset, so the next meeting of the same two ports goes at once. Each handshake
  expects the key the server introduced; another is `Unauthorized`, and an end that gave the
  attempt up as the other connected is met again within the same `MEET_SECONDS`.
- Every Kai socket asks for 4 MiB buffers before it connects or listens (`socket_size`), since
  the window a connection offers is agreed as it opens; numbers and booleans of a socket go
  through `base.socket_option`, not `net.set_option`
  ([workarounds](../../../../docs/ODIN_WORKAROUNDS.md)).
- A member serves only `Get` of the repository it was introduced for, only chunks in the closure
  of the introduced revision's checkout (`chunks_serve` with `only`), to at most `PEER_SERVES`
  members at a time; anything else ends the meeting
  (`a_member_ends_a_meeting_at_a_hostile_frame`). It serves no ref, no cache and nothing else
  of its store.
- What a source does not bring (it lacks it, it went silent for `PEER_STALL`, it never met) goes
  back to the download's own connection, which asks the server: a download is whole with no
  member at all (`members_bring_the_files_they_hold_and_the_server_the_rest`).
- It works when the two machines reach each other's address directly (one LAN, one router,
  public addresses) and across NATs that keep a port's number for the mapping they hold, since
  each end dials from the port its NAT already maps toward the server. A NAT that gives each
  destination a port of its own (symmetric), or one that changes the number, does not let them
  meet: then the server alone serves.
- The editor's `kai.status` reports `members_met` (members it met since it started) and
  `members_sent` (chunks it sent them).

## Locks

- A hold is one entry of its repository's refs (`authority.Hold`): a path relative to the project
  with `/` (a folder's covers everything under it), its kind, who set it and when. A `Lock` names
  its taker as its one holder; a `Rule` is an admin's standing write rule that lets its holders,
  or every member of `min_role` or more (`None`: nobody by role). Neither has a clock.
- The server enforces them: a `Bookmark_Move` reads the trees of `expect` and `next` (a new
  bookmark off main: main's and `next`'s) and refuses `Locked`, naming the holder and the path,
  when a hold keeps a changed path from its mover. A commit and a backup are never refused; a
  publish is (`a_held_path_moves_only_with_its_holder`,
  `a_lock_stops_another_publish_on_the_server`).
- A lock ends only when its holder publishes that path (the move drops the mover's locks of the
  exact paths it changed, the others stay), when its holder releases it, or when an admin drops
  or takes it over with `--force`. A rule persists across publishes until an admin drops it
  (`write_rule_persists_across_publishes`).
- `cook/kai` `lock` (`mirai kai lock <path...> [--force]`, `kai.lock` with `files`) takes a path
  (`remote.lock_set`, a `Hold_Set`): a writer's. It first brings main's history and sends as
  `base` the file's address where the working copy meets main (`lock_base`); main with another
  version is `Stale` ("mirai kai pull takes it, then lock it again"), so nobody locks a file that
  will not merge into main. One another device holds is `Locked` with its holder, named
  `person@device` (`member_text`), and `--force` takes it over, an admin's. A publish or a revert
  refused `Locked` says who holds what and how it ends (`held_why`).
- A release (`mirai kai lock --release [path...] [--force]`, `kai.lock` with `release`) gives up
  this device's locks of those paths, or all of them in the repository with none
  (`remote.hold_drop`, a `Hold_Drop`); `--force` drops another's lock, an admin's, and an admin's
  release of a path drops its rule too (`a_held_file_moves_only_with_its_holder`).
- An admin sets a rule with `mirai kai org repo <org> hold <repository> <path> [--least R]
  [<member>...]` and drops it with `--remove` (`kai.repo` with `hold`, `members` and `least`;
  `cook/kai` `rule_set`, `remote.rule_set`).
- The editor locks a file no driver merges as soon as it is edited (`kai_lock_apart`,
  `ka.unmergeable`: every driver and the text merge refuse it, or it is over
  `MERGEABLE_BYTES_MAX`, 64 MiB), once per edit, and leaves alone a file another holds.
- With no path (`mirai kai lock`, `kai.lock`) it lists the locks and rules that hold now, read with
  the repository's refs: a reader's. With the server away nothing can be asked: `Unreachable`, and
  the work goes on.

## Watch and notes

- `remote.watch` makes a connection watch one org (a member's): the server then sends it an
  `Event`, with the id of the `Watch`, whenever the refs of a repository it reads move, its
  bookmarks, heads or holds (`Refs` and the repository), the org's members or repositories change
  (`Org`), or a
  member sends it a note (`Note`, who sent it and the bytes), a member it knows goes online or
  offline (`Presence` and its key), or a member that downloads is
  introduced to it (`Meet`, [members as sources](#members-as-sources)); each names its org.
  `event_wait` waits for the next one up to a time, those that came during a request first; nothing
  comes on a connection
  that does not watch. A `Watch` of another org on the same connection replaces the one before
  and what it said it holds (`Holds`). An event goes to who is a member when it is sent: a
  device removed from the org hears no more of it on the connection that watched it
  (`an_org_tells_its_members_alone`). A watcher that reads none of its events is let go
  ([limits](server.md#limits-and-quotas)). The editor watches its orgs this way
  (`editor/kai_watch.odin`) and reads again what an event names on the same connection.
- `remote.note` sends up to `NOTE_MAX` (1024) bytes from one member of an org to another: the
  server passes them to every connection of that member that watches the org and answers how many
  took them. Each must know the other (`member_knows`, as `Org_Read` shows members): one of role
  `Reader` or more knows every member, one of role `None` only those it shares a repository with
  as peers (`org_repo_peer`); between others the note is `Unauthorized`. The editor's invitations
  to a live session ride on notes
  ([collaboration](../../mirai-editor/references/collaboration.md)).
- Presence is the server's memory of who watches, never a document: a member is online in an org
  while at least one connection of its device watches it, however many (two editors of one machine,
  or a watch opened again while the one before still ends). `Event(.Presence)` with the member's key
  goes to the watchers that know it when its first watching connection begins and when its last one
  ends (a `Watch` of another org, the end of the connection, a watcher let go), never for those
  between. `remote.presence(org, repo)` answers each member with a role of its own in the repository
  (`org_repo_peer`) but the asker, with how many of its connections watch the org now (0: offline),
  to who has a role of its own there and no one else; a member removed or a role taken away leaves
  the list at once, since it is read from the org's document on each request. A client reads it
  again on each `Presence` or `Org` event and as it watches again after the server was away; with
  the server away it knows nobody online. Test:
  `presence_follows_every_connection_of_a_device_and_roles_in_the_repository`
  (`kai/hub/sessions_test.odin`).

## Live sessions

- The editor's live sessions (`kai/hub/sessions.odin`, `kai/remote/collab.odin`) live on the
  host's watching connection: `Session_Open` (role `Writer` or more in the repository, a watch of
  the org first) names the repository, the revision, the host's key of the session and up to
  `SESSION_CANDIDATES-1` addresses; `Session_Close`, the end of the connection, a new watch or a
  host that writes no more ends it, and every watcher that may see it gets `Event(.Sessions)`.
- `Session_List` and `Session_Join` answer only members with a role of their own in the
  repository (`org_repo_peer`), never outsiders, also on a `Public` repository. A join tells the
  host `Event(.Session_Meet)` (the guest's device key, role, key of the session and addresses)
  and answers the guest the host's; neither carries any of the session's traffic.
- The echo (`kai/hub/echo.odin`): `Session_Echo_Token` gives a member a random token of
  `ECHO_TOKEN` bytes for `ECHO_SECONDS`; the server's UDP port, the TCP port's number (7350),
  answers a probe (`ECHO_PROBE` + token) with `ECHO_REPLY` + token, and records the address it
  came from as a candidate of that connection. Anything else, an unknown or expired token or past
  `ECHO_RATE` per address gets no answer; the reply is never larger than the probe.
- Tests: `session_visibility_and_join_enforce_per_repo_roles`,
  `udp_probe_binds_observed_endpoint_and_ignores_unknown_tokens` and
  `session_requests_and_meetings_refuse_hostile_bytes` (`kai/hub/sessions_test.odin`).

## The cache

- An org's build cache is a store of its own on the server, apart from its repositories: a key
  (32 bytes its user derives from what a build was asked) names an output (an object of the
  store). The first output a key is given stands, so every machine that asks a key takes the same
  bytes (`a_cache_keeps_the_first_output_of_a_key`).
- Its keys' refs are all the server keeps of it: the time of a key's ref is when it was put or
  last asked for (a hit sets it again at most every `CACHE_TOUCH`, an hour), so retention goes
  by it, the same after a restart ([sweep](server.md#sweep-and-retention),
  `cache_eviction_survives_restart`).
- A member reads it; a writer writes it, unless an admin says tokens alone do (`mirai kai org
  cache <org> policy writers|tokens-only`, `Org_Policy`). `org cache <org> stats` says its bytes
  and keys to who reads it, and an admin forgets what was set or asked for in the last days with
  `org cache <org> purge [--since <days>]` (every key without it; `an_admin_steers_the_cache`).
- `kai/cache` (`Client`, over the team's device key) keeps one session to ask on and another to
  give on. `fetch` asks `Cache_Get` for a batch of keys and brings the outputs it names whole
  (`fetch_objects` in the cache's space), and answers with those that came whole when others did
  not; `give` queues the output (at most `GIVE_QUEUE`, 256, waiting; one more is dropped and
  counted) and a thread of the client sends what of it the server lacks (`Missing`, `Put`) and
  names it with `Cache_Put`, which the server refuses until it holds the output whole and answers
  with the output that stands. `drain` waits for the queue; `client_close` drains it first.
  `client_open_token` opens a client that bears a token instead
  (`bearer`): it dials the server the `kait` text names, uses the token (`Token_Use`) and reads
  and writes as its scopes say.
- `cook/kai/shared.odin` is what a project's imports and cooks take (`cook/cache.Source`): the key
  of a result is the hash of its cache ref (`cache_key`), a miss of `cook/cache` asks the org's
  cache, and what an import or a cook keeps is given to it. `shared_source` serves a caller that
  keeps its team open (the editor); `org_cache_open` (`cache.Org_Cache_Open`) serves a program that
  runs one job, as `mirai import` does. A folder that is no workspace of an org shares through the
  token `MIRAI_KAI_TOKEN` gives (`TOKEN_ENV`), or not at all
  (`a_build_machine_bears_a_token_of_the_orgs_cache`).
- With the server away a request fails once and the client asks nothing more of it for a
  backoff that doubles from `BACKOFF_MIN` (1 s) to `BACKOFF_MAX` (2 min) while it stays away, then
  dials again: every miss meanwhile is built here and every give dropped, and the cache is used
  again once the server is back (`cache_client_recovers_after_outage`,
  `two_machines_of_an_org_share_derived_data_through_its_cache`). A failed fetch is `Failed` for
  every key it did not bring, so its caller builds them.

## With the server away

- `session_open` is `Unreachable` once the dial gives up (`DIAL_SECONDS`), and `t.why` says that
  the server at `host:port` does not answer and that what needs no server goes on.
- With no server: status, diff, log, commit (amend and split too), switch and restore of what is
  here, undo and redo, resolve, sandboxes, sibling workspaces, prune, a pull of what an earlier
  one brought, the views of the orgs and repositories as their servers said last, and builds (a
  miss of the cache builds here).
- Only with the server: a commit's backup, publish, a pull of what is new or into a new folder,
  the members that bring files, the org's members, repositories, invites, joins and tokens,
  locks, and the cache's hits. A switch or a restore to a change whose files this machine never
  held waits for the server that brings them.
