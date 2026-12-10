# The server and its web view

What `mirai kai serve` (and the headless `mirai-kai serve`) runs, `kai/hub`, and how it is
deployed. Its options are `hub.SERVE_USAGE`.

## The server

- The one authority of its orgs: it keeps who is in each org and where each repository's
  bookmarks, device heads and holds are (`kai/authority` over a folder of documents), every chunk
  the members upload, in a store per repository, and the outputs of each org's cache. Its
  requests are served by area, a file each: `server.odin` (connections, answers, the dispatcher),
  `admit.odin` (slots, roles and tokens of a session, events, watch, notes), `storage.odin` (the
  stores, quotas, `Missing`, `Put`, `Get`, `Graph`, the folder of documents), `refs.odin` (the
  org, its members, repositories, invites and tokens, refs, holds, members as sources),
  `cache.odin` and `sweep.odin`. A machine connects, proves its device key
  in the handshake, asks and is answered ([the connection](sync.md#the-connection)); nothing it
  is told is trusted until checked: a chunk against its address, a change against its author's
  signature, a head against the objects it reaches, a request against the role of the key that
  asks ([roles](org.md#roles)).
- It starts with what it needs to be dialed: `server: host:port#key` (the address is `--public`
  when given, else `--host` and the port; `--public` changes only what is printed) and, unless
  `--open`, `operator: <hex>`. An org is made only by who holds that secret (`mirai kai org new
  <name> --server <server> --operator <operator>`); with `--open` anyone who reaches the server
  may make one, within what such a server gives freely: one org to a device key,
  `OPEN_PER_ADDRESS_DAY` (3) a day to an address, and to each `--open-quota` bytes for its
  repositories (`OPEN_QUOTA`, 5 GiB). The org's document names the device that made it freely
  (`Org.maker`), so a restart keeps the first two bounds; what an address made is counted from the
  server's start. An org made with the operator's secret is bound by none of it, and by `--quota`
  alone (`open_server_bounds_free_orgs_per_key_and_address_and_caps_quota`). `--max-orgs`
  (`ORGS_DEFAULT`, 64) bounds how many it keeps: past it `Org_Create` is `Full`. The org's maker is
  its first admin; from then on the org's admins run it, and who runs the server only keeps it up.
- `--host` is the IPv4 or IPv6 address it binds (every IPv4 interface when empty; `::`, both
  families on one socket, `client_connects_over_ipv6_loopback`), `--port` its TCP port
  (`KAI_PORT`, 7350), `--http` the web view's ([the web view](#the-web-view)), `--key` the file of
  its key and its operator's secret ([state on disk](#state-on-disk)).
- The server is trusted as a Git host is: it holds the repositories in the clear and its web view
  decides what each account sees. It signs no change: every change is signed by its author's
  device and checked by the server before a ref names it.
- It does not ask a router for a port: a server has a public address, or a port forwarded to it.
- It introduces members to each other so that the ones that hold a revision's files bring part
  of a large download (`Holds`, `Sources`, a `Meet` event): it relays no chunk between them, and
  it names only members of the org that watch it, never the asker
  ([members as sources](sync.md#members-as-sources)).

## State on disk

- Under `--root` (`kai-server` by default; `mirai kai serve --store S` uses that store's folder):
  - `key`: the seed of its device key, then its operator's secret, 32 bytes each, owner-only and
    made random the first time. `--key <file>` names another file, so the secrets need not live
    under the root; one place reads them (`server_secrets`);
  - `state/`: the documents of `kai/authority`, one file each: `org/<org hex>`, `refs/<org
    hex>/<repo hex>` and `uploads/<org hex>/<repo hex>`, the uploads under way of a repository
    ([sweep](#sweep-and-retention)), removed with the last of them. A document's
    version is the SHA-256 of its bytes and a write lands by a rename, only from the version it
    read (`Folder`, `folder_backing`): two requests that change one document at once both land,
    one after the other, or the second is told to try again (`Busy`, after
    `authority.UPDATE_TRIES`). A write of no bytes removes the document, and the backing lists the
    names that begin with a prefix: which orgs there are (`authority.orgs_list`) and which
    repositories have documents (`authority.repos_kept`) is asked of it, never of a folder;
  - `orgs/<org hex>/repos/<repo hex>`: the store of each repository, and `orgs/<org hex>/cache`,
    the store of the org's cache, each opened the first time a request needs it (`store_take`,
    given back with `store_done`). A chunk of one repository is in no other's store, so who reads
    one repository is served nothing of another
    (`a_chunk_of_one_repository_is_not_served_through_another`), and evicting a cache never
    touches history. Whether a store exists is asked in one place (`store_exists`).
- A repository taken out of its org leaves the server at once: no request takes its store while
  it goes, then the store and its documents are removed, so one of its id listed again begins
  empty (`repo_drop`, `a_repository_removed_leaves_nothing_behind`). A store opens only for a
  repository its org lists.
- A document written is synced, then renamed, then its folder and any folder made for it are
  synced (`base.folder_sync`), as is the file of the server's key: what the server answered for
  outlives a power cut.
- The [store](../../mirai-store/SKILL.md) maps its packs and holds file locks; one process
  serves a root.

## Checking a server's folder

- `mirai kai serve --verify [--root <folder>]` starts no server: it checks what one left under
  the root (`server_verify`, `kai/hub/verify.odin`), after a death or before a start, prints one
  line for each problem, then how many there are, and ends with 1 when there is any. It reads no
  secret, needs no port and takes the root alone: an argument only a running server reads
  (`--port`, `--http`, `--open`, a quota) is refused with the usage
  (`a_verify_takes_the_root_alone`). A folder with a server's key or its own store and no
  document yet, as one no org was made on, is clean; one with nothing of a server is a problem.
- Every org is looked at, those the backing lists (`authority.orgs_list`) and those a store is
  kept of (`stores_kept`, beside `store_exists`). Its document decodes; one that is gone or does
  not decode is a line and hides none of what is kept of the org. The refs and the uploads of each
  of its repositories decode, listed or not (`authority.repos_kept`): a repository the org took
  out keeps its documents until its store is gone, and no more is asked of it
  (`a_verify_checks_all_a_server_keeps`).
- Every bookmark and device head of a repository the org lists reaches only objects its store
  holds whole: changes, folders, conflicts, mount records, files and attachments. Each is read
  through by the store's reader, which checks the level of each node, the bytes each entry
  declares and the groups of its root, and each chunk is checked against its address by the level
  it is read as, since a local read checks none; a tree of the highest level a node takes reads
  (`a_verify_reads_an_object_as_the_store_does`); a file the refs list as removed for good is
  not walked and is no problem. Every key of the org's cache names an output held
  whole, and keys that do not list are a line. Then the store's own scrub reads what every pack
  of each store committed, sealed or not, and finds no damaged chunk and no pack that does not
  read. It writes no chunk (`store.Scrub_Options.read_only`): a second run over the same folder
  says the same.
- A line names the org, the repository, the ref and the first object that is missing or does not
  read, and how many more the ref reaches are not whole: `org <hex> repository <hex> ref main:
  object <hex> is missing`; a device's head is `ref head <key hex>`, an output `org <hex> cache
  key <hex>`. One walk covers the refs of a repository, so a ref is charged with what the refs
  before it (bookmarks, then heads) did not reach: no line means every ref is whole.
- It is the oracle of the tests of the server's data (`verify_clean`,
  `a_verify_names_what_a_server_lost_and_nothing_of_a_whole_one`). A test stops the server it
  starts at a named point with a `Pauses` value in `Server_Options.pauses`, a field only a test
  build has (`kai.TEST_ONLY`) (`Pause_Point`: a sweep that read a repository's refs and has not
  swept its store, a `Put_End` not committed, a ref checked and not written, a key of the cache
  checked and not set; `pause_arm`,
  `pause_reached`, `pause_release` in `verify_test.odin`); a server that stops lets go on whoever
  waits at a point (`a_pause_holds_a_server_at_its_point_until_released`,
  `a_server_stops_though_a_thread_waits_at_a_point`).
- The kill harness (`kai/hub/kill_test.odin`) runs the server in a process of its own, which
  sweeps without rest, and kills it through the process API that started it while a machine
  pushes and publishes: every other death once the server took a publish of that life, the rest
  once a push was sent, each at a moment drawn after. While it lives the server takes every push
  and every move. After each death the folder verifies clean and the next server holds main where
  the last one said, or where the one move it was killed in put it; after the last death too. A
  focal run kills 5; the whole harness is `KAI_KILL_DEATHS=200 mirai test kai/hub
  a_server_killed_at_any_moment_keeps_what_its_refs_reach --no-gpu` (`KAI_KILL_RECLAIM=1` makes
  its sweeps reclaim, `KAI_KILL_SEED` repeats a run).
- Its directed deaths kill the server while it waits at each `Pause_Point` in the middle of a
  publish: the folder verifies clean and main is where it was or where the publish put it, never
  a third place, and where the publish put it once the dead server had answered
  (`a_server_killed_at_a_point_leaves_main_old_or_new`).
- The soak (`kai/hub/soak_test.odin`) has two machines upload and one of them publish while the
  server sweeps with reclaim, as fast as it can. It runs until its time passed and the sweep ran
  to its end its count of times (or twice its time and a minute, when sweeps stop ending), and
  passes only when every push was taken (a `Missing` fails it), every sweep walked whole what the
  refs reach and the folder verifies clean. A focal run takes 2 seconds and 3 sweeps; a long one
  is `KAI_SOAK_SECONDS=600 KAI_SOAK_SWEEPS=1000 mirai test kai/hub
  a_server_swept_while_it_is_written_keeps_what_its_refs_reach --no-gpu --timeout 1500`.

## Stopping

- `mirai kai serve` stops clean on SIGTERM or SIGINT (on Windows Ctrl+C, Ctrl+Break, the end of
  its console, or the event `mirai-kai-stop-<pid>` set by another process; `kai.Stop`) and ends
  with 0: it admits nobody more, ends what proved no key, lets each connection finish the request
  it serves and an upload reach its `Put_End`, cuts what still runs after `STOP_SECONDS` (10),
  then closes every store (`server_stop`,
  `a_stop_during_an_upload_loses_nothing_it_answered_for`). Its sweep runs on a thread of the
  server (`Server_Options.sweeps`) and ends at the next repository.

## Replicas

- `mirai kai serve --replica-of <host:port#key> --operator <hex> [--root <folder>]` follows another
  server live (`kai/hub/replica.odin`, a thread of the server, `replica_run`): it proves the
  primary's operator's secret (`Orgs_List`, which lists every org and lets that session read
  each whole), watches every org on that connection (a `Watch` of the zero org) and, at once,
  on each `Org` or `Refs` event, every `REPLICA_ROUND_SECONDS` (600) and after each reconnect
  (`REPLICA_WAIT_MIN` 1 s doubling to `REPLICA_WAIT_MAX` 30 s), mirrors each org: its document
  byte for byte (`authority.org_mirror`), a repository the primary no longer lists dropped
  (`repo_drop`), and for each listed one the history every ref names (`pull_graph`), the files
  it reaches (`fetch_objects`, `GET_WINDOW` lists in flight) and then its refs document
  (`authority.refs_mirror`), so its refs never name what it lacks. It tells its own watchers
  what moved, as any server.
- A replica serves every read as the primary would and refuses every change `Read_Only`, its
  text naming the primary (`replica_refuses`); it sweeps and reclaims nothing. It does not follow
  the org's cache, its audit log or uploads under way.
- Promotion: stop the primary, stop the replica, start it again without `--replica-of`. Its
  folder verifies clean (`serve --verify`) and it takes changes at once; it keeps its own key, so
  members are pointed at its name
  (`a_replica_mirrors_writes_passes_verify_and_promotes_cleanly`).

## Limits and quotas

- At most `SERVER_CONNECTIONS` (256) connections, a thread each. Before a key is proved a
  connection costs a thread and a handshake, so at most `UNPROVED_MAX` (64) of them are open, and
  `UNPROVED_PER_ADDRESS` (8) from one address; past those a connection is closed at once.
  Banners and handshake together have `HANDSHAKE_SECONDS` (10), and a connection that asks
  nothing for `FIRST_REQUEST_SECONDS` (10) after it is closed.
- Once proved, one device key holds at most `CONNECTIONS_PER_KEY` (16) connections; one more is
  closed after its handshake. A device that is a member of no org is a guest: guests hold at most
  `GUEST_SEATS` (32) connections together and `GUESTS_PER_ADDRESS` (4) from one address, so
  strangers never take the seats of members (`server_member`, the members of every org read again
  at most every `ROLE_SECONDS`). A guest that makes an org, redeems an invite or uses a token
  holds a member's seat from then on (`caller_admit`), and its message is at most `GUEST_FRAME`
  (256 KiB) until then (`a_stranger_cannot_take_the_seats_of_members`). What a connection sends
  from grows with the longest message it sent (`kai.conn_room`, from `SEND_MIN`), and what it
  takes chunks with is made the first time it asks for them, so a connection that asks little
  holds little (`a_connection_keeps_what_it_uses`). `SERVER_CONNECTIONS` stays 256 until a Linux
  server is measured with 1,000 and 4,096 watchers: `KAI_SEATS=<count> mirai test kai/hub
  seats_test.odin --no-gpu` logs the resident and private bytes and the threads they cost
  (`many_watchers_say_what_a_seat_costs`). A connection that watches nothing and asks nothing for
  `IDLE_SECONDS` (300) is closed (`a_key_holds_few_connections_and_an_idle_one_ends`). The org's
  cache client (`kai/cache`) dials once more when the session it held was closed under it; a
  server that does not answer a new session is asked again after a backoff
  ([the cache](sync.md#the-cache)).
- A watcher's events wait in an outbox of `OUTBOX_BYTES` (64 KiB) that a thread of its own sends,
  so a watcher that reads nothing holds up no other connection; once its socket and its outbox
  are full it is let go (`a_watcher_that_reads_nothing_holds_up_nobody`).
- A session reads its role in an org, and in the repository it asks of, again after
  `ROLE_SECONDS` (2), with the scopes of the tokens it uses there, so a member removed, a role
  changed or a token dropped or past its end holds for at most that long. A connection uses at most
  `TOKENS_PER_SESSION` (4) tokens ([tokens](org.md#tokens)).
- `--quota <bytes>` bounds the repositories of each org together (`org_quota`: `--open-quota`
  for an org made freely) and `--cache-quota <bytes>` its cache:
  each space's packs are measured at most once a minute and what a `Put` writes is counted as it
  comes, and a `Put` while the space holds as much is refused `Full` at its `Put_End`, with the
  text to ask who runs the server for more or to remove repositories. `Missing` answers first
  the bytes the quota leaves there (`org_room`), so a push that does not fit is refused on the
  machine before a byte of it goes (`remote.push`, `No_Space` with the bytes it needs and those
  left; `a_push_over_the_quota_is_refused_before_it_uploads`). What an org holds is asked
  in one place (`org_holds`), which reads the packs from their folders and opens no store: a
  repository with no store, or whose store is being removed, holds nothing; while a folder does
  not read the last measure stands, and with none a `Put` is refused `Failed`. Nothing already
  kept is dropped; the sweep makes room in a full cache
  ([sweep and retention](#sweep-and-retention), `a_quota_refuses_what_passes_it`).
- A store opens the first time a request takes it, outside the server's lock, so a disk that is
  slow for one repository holds up no other. One removal of a repository runs at a time and
  waits for the requests that hold it; another that asks meanwhile leaves at once, a request
  that comes meanwhile is refused `Busy`, and a change to a repository that the org refuses
  touches nothing of it (`a_repository_is_removed_by_one_of_those_that_ask`,
  `a_removal_races_requests_and_each_is_answered`,
  `a_refused_change_to_a_repository_disturbs_none_of_it`).

## Sweep and retention

- Every `SWEEP_SECONDS` (an hour) `mirai kai serve` sweeps the stores of every org its backing
  lists (`server_sweep`, `a_sweep_covers_every_org_on_disk`), each org apart, and never takes
  what a ref names or reaches by the time it ends, nor what an upload under way sent:
  - each repository it lists is swept in three steps around the gate of its refs: with the gate
    exclusive it reads the refs; with the gate free it marks what the bookmarks, then the heads
    reach; with the gate exclusive again it walks the roots written meanwhile and reclaims the
    rest. `Head_Set`, `Bookmark_Move` and a `Put` hold the gate shared from the check that what
    they name is whole to the write, so a ref is written while a sweep marks and never while it
    reclaims, and the store's sweep begins at the edge of a batch
    (`a_ref_moved_during_the_mark_keeps_what_it_reaches`). A document that does not read keeps
    everything;
  - what was written since the oldest upload under way of the repository began stays. A
    connection that sends a `Put` notes its device in the repository's `authority.Uploads` before
    the chunks are kept, and again every `UPLOAD_RENEW_SECONDS` (600) while it sends. An upload
    ends when a ref of its device names what it sent and no other connection of that device sends
    there, `authority.UPLOAD_QUIET_DAYS` (7) after it was last renewed, or
    `authority.UPLOAD_DAYS` (14) after it began however often it was renewed; a sweep drops those
    past their time, and what they sent goes (`an_upload_longer_than_the_grace_completes`,
    `an_upload_that_ended_is_reclaimed`). Past `authority.UPLOADS_MAX` devices one more sends
    unnoted, kept by the time of the others;
  - what the history of a bookmark of one repository mounts of another is a root of that other
    one: every repository of the org is marked first, then the pins found carried across until
    none is new, then each is reclaimed (`sweep_keeps_mounted_pins_alive`). A client moves the
    bookmark of a mounted repository before the parent's, so a pin never names what its store
    lacks; a removal of a repository a bookmark mounts is refused (`Mounted`) unless it says
    force (`repo_remove_refuses_mounted_repo_without_force`), and `--verify` names a pin its
    store does not hold whole;
  - an object a root reaches that is missing or does not read hides what is under it, so nothing
    of that repository is reclaimed and the sweep counts it in `Swept.incomplete`; the store's
    own sweep is asked for whole roots (`store.Sweep_Options.whole`) and reclaims nothing either
    when its walk does not end whole (`a_sweep_reclaims_nothing_under_an_unreadable_object`).
    A file the refs list as removed for good (`Refs.obliterated`) is a tombstone: the walk
    leaves it out and it is neither missing nor a reason to keep anything;
  - then heads end (`authority.heads_retire`): a head the bookmarks reached already at the mark,
    while it still names that change, and the head of a device that is no member of the org once
    `DEPARTED_DAYS` (30) passed since it left (`Org.departed`,
    `departed_member_heads_survive_30_days`), at once when the org does not list it as gone. The
    head of a member never ends by its age. What only an ended head reached goes at the next sweep;
  - a repository it lists no more and still has documents or a store of (a removal the server did
    not finish; `repos_held`) is removed whole;
  - its cache is swept with its gate exclusive, which `Cache_Put` holds shared from the check that
    the output is whole to the write of its key
    (`a_cache_key_set_during_a_sweep_names_a_whole_output`): it forgets the keys whose ref is
    older than `--cache-ttl` days (`CACHE_TTL_DAYS`, 14), and when it holds `--cache-quota` or
    more, the oldest until what the outputs of the rest read as is `CACHE_LOW` (85) percent of it,
    then reclaims what no key names (`cache_eviction_survives_restart`). An output on its
    way to its key has no upload to keep it and stays `store.GRACE`.
- A chunk written within `store.GRACE` stays, and a sweep rewrites only the packs under half
  live. With `--reclaim` (`Server_Options.sweep_reclaim`) the sweeps take what no ref reaches
  and no upload under way sent off the disk at once, and one runs as the server starts: what
  whoever runs it asks once something big is reached by no ref. What an earlier process of the root
  wrote still keeps its `store.GRACE`, so a removal made just before a restart is reclaimed at
  the first sweep past it. The pack the server writes is sealed by
  the sweep, so its dead chunks go with the rest (`a_sweep_frees_what_no_ref_names`).
- A commit a device keeps only on its own (a reader's, or one not backed up yet) is not on the
  server.

## The web view

- Off unless `--http host:port` (`Server_Options.http`) is given: plain HTTP/1.1 meant to sit on
  loopback behind a reverse proxy that gives it TLS (Caddy, Cloudflare, nginx), and `--web
  <address>` the address a browser opens it at through that proxy (`https://kai.example.com`;
  `http://<--http>` when not given), which its links name; a session cookie is `Secure` when the
  proxy says `X-Forwarded-Proto: https`. A thread per connection, at most
  `WEB_CONNECTIONS`, each with `REQUEST_SECONDS` to send a request whole and `SEND_SECONDS` per
  send; a receiving client looks at stopping every `WAKE_SLICE` (50 ms), so `server_stop` ends
  idle and slow clients at once on every OS, Winsock included.
- Pages are made on the server as HTML with no script; every answer carries a policy of no script,
  no third party and no framing (`SECURITY_HEADERS`). The routes: `/` (the orgs of the device
  signed in and the repositories it reads of others), `/in/<secret>` (a link, [signing
  in](#signing-in)), `/logout`, `/<org>` (its repositories and, for members,
  who is in it), `/<org>/<repo>` (shared bookmarks and the history of main),
  `/<org>/<repo>/c/<rev>` (a change and the files it changed), `/<org>/<repo>/t/<rev>/<path>` (a
  folder or a text file of a change), `/style.css` and `/healthz`.
- What a page shows is read from the org's documents (`authority.org_read`, `refs_read`) and the
  repository's store on the server, which holds whole every history a bookmark names; `/` lists
  the orgs the backing lists. An org id nobody made opens no store.
- A browser signed in sees the repositories its device reads (`authority.org_repo_role`), and the
  members of an org when its role there is reader or more.
- A public repository shows to anyone; a private one and the org's members only to a member. A
  page shows only a revision a shared bookmark of that repository reaches (`reaches`), so an
  address of another repository or org gets nothing. A browser's POST from another site is
  refused (`same_origin`).
- The request parser (`kai/hub/http.odin`) has no I/O and bounds the head, the headers, the target
  and the body; it refuses rather than guesses what two readers of one stream could read apart:
  any `Transfer-Encoding`, more than one `Content-Length`, a body on a GET, folded headers and bare
  line breaks (`hub_http_refuses_hostile_requests`).

## Signing in

- A browser signs in as a device: `mirai kai org web [<org | server host:port#key>]` (the machine's
  one org when none is named) asks the server for a link over the device's own Noise connection
  (`Msg.Web_Link`, `remote.web_link`) and prints it. The server makes one only for a device that is
  a member of one of its orgs, as the `person@device` the first of them names it by, and answers the
  address `--web` names with `/in/<secret>`, a random 32 bytes (`kai/hub/links.odin`). The client
  takes only one address of printable ASCII (`a_hostile_link_ends_the_session`).
- A link opens once, within `LINK_SECONDS` (300): its first `GET` ends it, whatever comes of it,
  and gives the browser a session cookie (`HttpOnly`, `SameSite=Lax`, `Cache-Control: no-store`)
  and a redirect to `/`; a link opened, past its time, cut, lengthened, encoded, in capitals,
  asked by `HEAD` or `POST`, or sent as a cookie signs nobody in, and a session's token is no link
  (`a_web_link_signs_in_once_within_its_time`, `a_web_link_refuses_hostile_bytes`).
- A session sees what its device's role in each org lets it see, read again on every page: a
  member removed sees what anyone sees (`a_web_view_shows_each_one_what_it_may_see`). It lasts
  `SESSION_HOURS` (24) or until `/logout`.
- Links and sessions live in the server's memory alone, bounded: `LINKS_PER_KEY` (4) links and
  `SESSIONS_PER_KEY` (8) sessions per device, its next ending its oldest; `LINKS_MAX` (1024)
  links in all, past which a link is refused `Busy`, and `SESSIONS_MAX` (4096) sessions, past
  which the oldest ends. A restart signs everyone out.
- Why a link and no password, passkey or signing in the browser: the device is already proved by
  its key on its own connection, and the server is trusted with the repositories anyway, so a
  link it hands that device gives the same guarantee with nothing to keep and no script on the
  page. A link is a bearer secret until opened: who sees it before its owner opens it signs in as
  that device, so it is printed, never sent, and an app that opens links to preview them uses it.

## Deployment

- The target is a small Linux machine with a public address: a VM at a cloud provider or a
  Raspberry Pi, running one static executable under `systemd`. `mirai build kai --target
  linux_arm64` builds `bin/mirai-kai-linux-arm64` from any system that has `ld.lld` (`brew install
  lld`, `apt install lld`): Odin's objects for the target linked statically against a pinned,
  prebuilt musl and the compiler's builtins, which `mirai` downloads and checks by hash. The result
  has no dynamic loader and needs nothing installed. A release attaches the same executable.
- The store needs a local ext4 or xfs volume, not overlayfs or a network filesystem.
- Ports: TCP 7350 (`--port`) open to the internet for the org's machines, which reach it with
  their own Noise connection and need no TLS, and UDP on the same number for the echo of live
  sessions ([live sessions](sync.md#live-sessions)); the web view stays on loopback behind the
  proxy, which listens on 443.
- A unit, as an unprivileged user, and a Caddy site in front of the web view:

```ini
[Unit]
Description=Kai server
After=network-online.target
Wants=network-online.target

[Service]
User=kai
ExecStart=/opt/kai/mirai-kai-linux-arm64 serve --root /var/lib/kai \
  --public kai.example.com:7350 --http 127.0.0.1:7351 --web https://kai.example.com \
  --quota 200000000000 --cache-quota 50000000000
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

```text
kai.example.com {
    reverse_proxy 127.0.0.1:7351
}
```

- The first start prints the server's name and the operator's secret (the unit's log): who
  makes the first org passes both to `mirai kai org new`, and from then on invites bring every
  other person and device ([invites and joins](org.md#invites-and-joins)).
