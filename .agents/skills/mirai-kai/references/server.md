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
  may make one. `--max-orgs` (`ORGS_DEFAULT`, 64) bounds how many it keeps: past it `Org_Create`
  is `Full`. The org's maker is its first admin; from then on the org's admins run it, and who
  runs the server only keeps it up.
- `--host` is the IPv4 address it binds (every interface when empty), `--port` its TCP port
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
    hex>/<repo hex>` and, declared for later work, `uploads/<org hex>/<repo hex>`. A document's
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

## Stopping

- `mirai kai serve` stops clean on SIGTERM or SIGINT (on Windows Ctrl+C, Ctrl+Break, the end of
  its console, or the event `mirai-kai-stop-<pid>` set by another process; `kai.Stop`) and ends
  with 0: it admits nobody more, ends what proved no key, lets each connection finish the request
  it serves and an upload reach its `Put_End`, cuts what still runs after `STOP_SECONDS` (10),
  then closes every store (`server_stop`,
  `a_stop_during_an_upload_loses_nothing_it_answered_for`). Its sweep runs on a thread of the
  server (`Server_Options.sweeps`) and ends at the next repository.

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
  server that does not answer a new session is not asked again by that client.
- A watcher's events wait in an outbox of `OUTBOX_BYTES` (64 KiB) that a thread of its own sends,
  so a watcher that reads nothing holds up no other connection; once its socket and its outbox
  are full it is let go (`a_watcher_that_reads_nothing_holds_up_nobody`).
- A session reads its role in an org, and in the repository it asks of, again after
  `ROLE_SECONDS` (2), with the scopes of the tokens it uses there, so a member removed, a role
  changed or a token dropped or past its end holds for at most that long. A connection uses at most
  `TOKENS_PER_SESSION` (4) tokens ([tokens](org.md#tokens)).
- `--quota <bytes>` bounds the repositories of each org together and `--cache-quota <bytes>` its
  cache:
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
  lists (`server_sweep`, `a_sweep_covers_every_org_on_disk`), each org apart:
  - in each repository it lists, it first ends the heads of devices that left the org
    `DEPARTED_DAYS` (30) ago or more, or that the org has no record of (`authority.heads_retire`,
    `Org.departed`); a member's head never ends by its age
    (`departed_member_heads_survive_30_days`). Then it keeps what a bookmark or a head of that
    repository reaches, and reclaims the rest. A document that does not read keeps everything;
  - a repository it lists no more and still has documents or a store of (a removal the server
    did not finish; `repos_held`) is removed whole;
  - in its cache, when it holds `--cache-quota` or more, it forgets the half of the keys asked
    for or given longest ago (what nobody asked for since the server started counts as oldest),
    then reclaims what no key names.
- A chunk written within `store.GRACE` stays, so an upload under way loses nothing, and the pack the
  server still writes is left as it is: its dead chunks go once it is sealed (`store.PACK_MAX`) or
  the server starts again (`a_sweep_frees_what_no_ref_names`).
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
  their own Noise connection and need no TLS; the web view stays on loopback behind the proxy,
  which listens on 443.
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
