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
  - `server/`: its own store, which keeps the web accounts (`kai-web`);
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
  it is read as, since a local read checks none and a scrub leaves out the pack a dead server was
  writing; a tree of the highest level a node takes reads
  (`a_verify_reads_an_object_as_the_store_does`). Every key of the org's cache names an output held
  whole, and keys that do not list are a line. Then the store's own scrub runs over each store,
  which tombstones what it finds damaged, as any scrub: the same chunk reads as missing from then
  on.
- A line names the org, the repository, the ref and the first object that is missing or does not
  read, and how many more the ref reaches are not whole: `org <hex> repository <hex> ref main:
  object <hex> is missing`; a device's head is `ref head <key hex>`, an output `org <hex> cache
  key <hex>`. One walk covers the refs of a repository, so a ref is charged with what the refs
  before it (bookmarks, then heads) did not reach: no line means every ref is whole.
- It is the oracle of the tests of the server's data (`verify_clean`,
  `a_verify_names_what_a_server_lost_and_nothing_of_a_whole_one`). A test stops the server it
  starts at a named point with a `Pauses` value in `Server_Options.pauses`, a field only a test
  build has (`kai.TEST_ONLY`) (`Pause_Point`: a sweep that read a repository's refs and has not
  swept its store, a `Put_End` not committed, a ref checked and not written; `pause_arm`,
  `pause_reached`, `pause_release` in `verify_test.odin`); a server that stops lets go on whoever
  waits at a point (`a_pause_holds_a_server_at_its_point_until_released`,
  `a_server_stops_though_a_thread_waits_at_a_point`). `Server_Options.sweep_reclaim` makes its
  sweeps take what no ref reaches off the disk at once, however fresh.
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
  server sweeps with reclaim, as fast as it can: it passes only when it ran its time with every
  push taken, the sweep ran to its end at least its count of times and the folder verifies
  clean. A focal run takes 2 seconds and 3 sweeps; a long one is `KAI_SOAK_SECONDS=600
  KAI_SOAK_SWEEPS=100 mirai test kai/hub
  a_server_swept_while_it_is_written_keeps_what_its_refs_reach --no-gpu`.

## Limits and quotas

- At most `SERVER_CONNECTIONS` (256) connections, a thread each. Before a key is proved a
  connection costs a thread and a handshake, so at most `UNPROVED_MAX` (64) of them are open, and
  `UNPROVED_PER_ADDRESS` (8) from one address; past those a connection is closed at once. A
  handshake has `HANDSHAKE_SECONDS` (10), and a connection that asks nothing for
  `FIRST_REQUEST_SECONDS` (10) after it is closed.
- Once proved, one device key holds at most `CONNECTIONS_PER_KEY` (16) connections; one more is
  closed after its handshake. A connection that watches nothing and asks nothing for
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
  text to ask who runs the server for more or to remove repositories. Nothing already kept is
  dropped; the sweep makes room in a full cache ([sweep and retention](#sweep-and-retention),
  `a_quota_refuses_what_passes_it`).

## Sweep and retention

- Every `SWEEP_SECONDS` (an hour) `mirai kai serve` sweeps the stores of every org its backing
  lists (`server_sweep`, `a_sweep_covers_every_org_on_disk`), each org apart:
  - in each repository it lists, it first ends the heads of devices that left the org or did not
    move theirs for `HEAD_DAYS` (90; `authority.heads_retire`), then keeps what a bookmark or a
    head of that repository reaches, and reclaims the rest. A document that does not read keeps
    everything;
  - a repository it lists no more and still has documents of (a removal the server did not
    finish) is removed whole;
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
  loopback behind a reverse proxy that gives it TLS (Caddy, Cloudflare, nginx); a session cookie
  is `Secure` when the proxy says `X-Forwarded-Proto: https`. A thread per connection, at most
  `WEB_CONNECTIONS`, each with `REQUEST_SECONDS` to send a request whole and `SEND_SECONDS` per
  send; a receiving client looks at stopping every `WAKE_SLICE` (50 ms), so `server_stop` ends
  idle and slow clients at once on every OS, Winsock included.
- Pages are made on the server as HTML with no script; every answer carries a policy of no script,
  no third party and no framing (`SECURITY_HEADERS`). The routes: `/` (the account's orgs and
  every public repository), `/login` and `/logout`, `/<org>` (its repositories and, for members,
  who is in it), `/<org>/<repo>` (shared bookmarks and the history of main),
  `/<org>/<repo>/c/<rev>` (a change and the files it changed), `/<org>/<repo>/t/<rev>/<path>` (a
  folder or a text file of a change), `/style.css` and `/healthz`.
- What a page shows is read from the org's documents (`authority.org_read`, `refs_read`) and the
  repository's store on the server, which holds whole every history a bookmark names; `/` lists
  the orgs the backing lists. An org id nobody made opens no store.
- An account sees the repositories its device reads (`authority.org_repo_role`), and the members
  of an org when its role there is reader or more.
- A public repository shows to anyone; a private one and the org's members only to a member. A
  page shows only a revision a shared bookmark of that repository reaches (`reaches`), so an
  address of another repository or org gets nothing. A browser's POST from another site is
  refused (`same_origin`).
- The request parser (`kai/hub/http.odin`) has no I/O and bounds the head, the headers, the target
  and the body; it refuses rather than guesses what two readers of one stream could read apart:
  any `Transfer-Encoding`, more than one `Content-Length`, a body on a GET, folded headers and bare
  line breaks (`hub_http_refuses_hostile_requests`).

## Web accounts

- A member sets its sign-in from its device: `mirai kai org web-login <server host:port#key | org
  name> <name>` (password from `KAI_PASSWORD` or stdin), which sends `Msg.Web_Login`
  (`remote.web_login`) over the device's Noise connection to that server, so the password reaches
  no other machine. The server takes it only from a device that is a member of one of its orgs.
- The server keeps the name, the Argon2id of the password (OWASP parameters) and that device's key
  under `kai-web` refs of its own store; a name belongs to the device that set it first, and
  setting it again from that device changes the password and ends its sessions. At most
  `DERIVATIONS_MAX` passwords derive at once; a sign-in past it gets 503 with `Retry-After`.
- A signed-in account sees what its device's role in each org lets it see, read again on every
  page: a member removed sees what anyone sees. A session is a random token in a cookie kept in
  memory for `SESSION_HOURS`, at most `SESSIONS_MAX`: a restart signs everyone out.
- Why no passkeys and no signing in the browser: the server is trusted with the repositories
  anyway, so a password set from an authenticated device gives the same guarantee with no script
  on the page.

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
  --public kai.example.com:7350 --http 127.0.0.1:7351 \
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
