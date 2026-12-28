# The Kai server

`mirai kai serve` and the headless `mirai-hub serve` run `kai/hub` with Mirai's services
(`online/service`); the standalone `kai serve` runs `kai/hub` alone: teams, repositories and
cache. An unknown flag prints the usage (`hub.SERVE_USAGE` and the extension's).

## The server

- Sole authority for its teams: documents (`kai/authority`), a chunk store per repository and a
  build cache per team. It verifies everything from clients (chunk hashes, commit signatures,
  closures, roles), holds repositories in the clear and never signs commits. It is trusted with refs
  as a Git host is; device-signed heads are evidence, not prevention.
- Startup prints `server: host:port#key` (from `--public` if set) and, unless `--open`,
  `operator: <hex>`. `--open` lets anyone make teams, bounded to one per device, three a day per
  address (of IPv6, per `/64`) and `--max-teams` in all.
- `--host ::` listens on both families; the port defaults to 7350. `--key` places the secrets
  outside `--root`. There is no UPnP: the address must be reachable.
- **Play.** `--play-port N` serves Play on that UDP port with the server key (off by default). Set
  `--public-play host:port` for browser join codes. Play and HTTP have workers of their own,
  separate from Kai connections. The host of a match stays connected to it while the match is
  announced, and Play introduces it to the guests it admitted; it never relays.
- **HTTP.** `--http-addr` serves the public API and, with `--web-root`, a landing page. Use
  `--trusted-proxy` only for a proxy that supplies the client address.
- **Catalog.** `GET /api/v1/games` returns up to 100 public heads, newest first; when `next` is
  nonempty ask `?after=<next>`, a cursor the proxy must pass unchanged. The cover comes from the
  verified package; an operator overrides it with a 128x128 PNG up to 64 KiB at
  `catalog/<game_id>.png`.
- **Who publishes.** Any device of an account, up to `--release-account-quota` (500 MB by default)
  for the current releases of all its games. Earlier releases stay for rollback while they fit
  beside those; the oldest give way first, but for one a match is on. What was uploaded and never
  published goes after a day. `--release-quota` (32 GB) bounds the whole server.
- **Shared content counts and is stored once**, across platforms, releases, games and accounts:
  packages are objects of the [store](../../mirai-store/SKILL.md) at `blobs/`, or of a bucket. A
  publisher sends once what its own packages share, and again what only another account has: the
  server never says that another holds it. Each frame
  of an archive is a chunk of the store, so small files are shared too. The
  bulk of an asset is cut apart from what is before it, so two projects that import one source with
  the same engine and settings share it, although each gives the asset ids of its own.

- **Releases go up in parts.** `remote.release_publish_file` reads a package from disk, continues
  an upload that was cut off and has the server copy what the game's current release already holds
  or another package of the account (`Release_Upload_Copy`); the server checks the digest of the
  whole. A download to a file resumes from its `.part` and replaces the file only once the digest
  matches.
- **Tokens.** One that reads clones and pulls every repository of its team, sees no member and
  writes nothing. One that writes the cache also records builds.
- **Shaders** in the cache are kept apart: only an admin or a token that writes the cache puts one
  (`shader` in `remote.cache_put` and `cache_get`), and no machine serves them to another.
- **Transfers** answer out of order within a connection and use several for a large push or pull.

## Extensions

`hub.Extension` is how a program adds services to the server: a table of procedures for its flags,
the opening and closing of its state, the requests from `kai.MSG_EXTENSION` on, datagrams, the
sweep, owner quotas, `--verify` and checkpoints, each called at its point of the server's life. All
are optional. Its documents go through the same `Backing` (`authority.doc_open`).

`online/service` is Mirai's: friends, releases, matches, Play and the HTTP API. What this
page says of `accounts.db`, `releases/`, `--play-*`, `--http-*`, `--web-root` and `--release-*` is
of that extension. Without it the server refuses those requests and flags, and `--verify` skips
friends and releases. Use `mirai kai` or `mirai-hub` on a folder that has them.

## State on disk

Under `--root`, with one server process per root because the
[store](../../mirai-store/SKILL.md) holds pack locks:

- `key` (or `--key`): the server's Ed25519 seed and the operator secret, owner-only.
- `state/`: authority documents, replaced atomically and only if nobody wrote them meanwhile: one
  per user, team and repository, a catalog, plus refs, uploads and [build
  records](#builds-by-commit) of each repository.
- `accounts.db`: embedded SQLite with what users are to each other in Mirai, by `Principal_Id`:
  friendships, blocks, match invitations and who shows presence. Handles, names and devices are in
  `state/` alone. The server opens only the version it writes: to start with no friends, move the
  file and `accounts.required` away.
- `releases/uploads` stages resumable uploads and the store `blobs/` holds sealed artifacts.
  `state/release_removed/` keeps whose the id of a game that was removed is.
- `repos/<repo>` and `cache/<owner>`: isolated stores.

Back up one checkpoint of all of it together: `scripts/kai_backup_restore.py`, with writers stopped.

## Object storage and recovery

Any S3 service, as AWS S3 or Cloudflare R2, can hold the heavy content: `--s3-endpoint` (HTTPS),
`--s3-bucket` (private), `--s3-region` (`auto` for R2) and `--s3-prefix`, with
`MIRAI_S3_ACCESS_KEY_ID` and `MIRAI_S3_SECRET_ACCESS_KEY` only in the server's environment. As it
starts, the server writes and reads back an object, so wrong settings, rights or clock end it there.
Pass the same settings to offline verification.

- **Games** (`kai/hub/blob.odin`). The frames of packages go to the bucket in packs of up to 64 MiB,
  each once; the disk keeps their trees and which pack holds what, and needs its backup still.
  Whoever may download a release asks where its frames are (`Release_Locate`) and reads them from
  the bucket, several ranges at once. Each URL is signed for its bytes alone and some minutes, so a
  pack shared by games tells nothing of a private one. What the bucket does not give the server
  sends. The HTTP API and the server's own reads go through it.
- **Repositories** with `--s3-repos` (off by default): the files that branches reach are in the
  bucket too, brought up to date after each sweep, and a large pull reads them from there.

`backend_conformance_test.odin` holds what blobs do on the disk and in a bucket.

- The disk stays the authority: the packs are a copy, and refs, accounts and membership come only
  from the checkpoint.
- Give each server a prefix of its own (`--s3-prefix`): it deletes the packs it does not know.
- Packs hold chunks uncompressed. What `obliterate` removes leaves the bucket at the next pass.

## Checking a server's folder

- `mirai kai serve --verify [--root <folder>]` runs with the server stopped, writes nothing, prints
  a line per problem and exits 1 on any. It checks that every document decodes, that every branch,
  head and cache key reaches whole, hash-verified objects (but for tombstones), and that the stores
  scrub clean.
- Harnesses in `kai/hub/`: `verify_test.odin` stops at named points (`Pause_Point`);
  `kill_test.odin` kills servers mid-operation
  (`KAI_KILL_DEATHS=200 KAI_KILL_RECLAIM=1 mirai test kai/hub kill_test.odin --no-gpu`);
  `soak_test.odin` runs publishes against reclaiming sweeps (`KAI_SOAK_SECONDS=600
  KAI_SOAK_SWEEPS=1000 mirai test kai/hub soak_test.odin --no-gpu --timeout 1500`).

## Stopping

The server exits 0 on SIGTERM or SIGINT (Windows: Ctrl+C or Break, closing the console, or the
`mirai-kai-stop-<pid>` event). It finishes requests and uploads under way for up to 10 s and closes
its stores.

## Limits and quotas

- **Before identity:** a machine that proves no key costs nothing. One without a connection is let
  go after `LINK_IDLE` (10 s), with bounds in all and per address. Then limits are per key.
  With Mirai's services (`Server_Options.accounts`), devices of an account have 512 seats alongside
  the 256 ordinary connections. One account holds at most 32 of them. An eighth of the seats,
  in all and per account, takes no watch, so requests are still answered; a watch past that
  gets `Busy`. Anonymous guests share at most 32 ordinary seats, four per address. Measure
  scaling with
  `KAI_SEATS=<N> mirai test kai/hub seats_test.odin --no-gpu`.
- **Watchers:** a watcher that does not drain its outbox is disconnected.
- **Relay:** `--relay-rate` is the bytes a second that [live sessions](sync.md#live-sessions) may
  send through the server in all (2 MiB); two machines get an eighth of it each way. 0 is no relay.
  Each byte is received and sent, so the machine's traffic is twice that.
- **Heads:** a device keeps up to 64 per repository. One more ends its oldest, and never stops a
  backup or a push.
- **Quotas** are the same for every team, with no plans: `--quota` bounds the repositories of one
  together (5 GiB) and `--cache-quota` its hosted cache (1 GiB; 0 hosts none, and the sweep drops
  what was there).
  Past them writes stop and everything stays readable; `mirai kai team show` prints both. Sizes are
  measured at most once a minute; the upload's end enforces them.
- **The disk** bounds them all: while less than `--disk-reserve` is free under the root (4 GiB; 0
  turns it off) the server refuses uploads, cache outputs and releases, says why and logs it at most
  every ten minutes. Reads, permissions, locks, moves of branches and cleanup go on.

## Sweep and retention

Every hour the server sweeps each team's stores and reclaims nothing live:

- It keeps what branches, heads and the revisions of live sessions reach, including refs moved
  during the sweep, and what an active upload sent (up to 7 quiet days, 14 in all).
- A reachable object that is missing or does not read stops the reclamation of that repository
  (`Swept.incomplete`); tombstones do not count.
- Nothing a branch reaches is ever dropped. Heads retire as in
  [device heads](team.md#shared-branches-and-device-heads), only while the branch that covers them
  still stands.
- Removing a branch that `main` does not reach needs `force`. A branch an admin protected
  (`remote.branch_protect`) is not removed at all, nor when `main` takes it in.
- The cache applies the shared [cache policy](../../mirai-store/references/store.md#caches) with
  `--cache-ttl` (14 days) and `--cache-quota`.
- `--reclaim` sweeps in full at startup and on every cycle, but for what an earlier process wrote
  within `store.GRACE`.
- What was [removed for good](team.md#removed-for-good) goes in any sweep, whatever protects it by
  age or upload (`store.Sweep_Options.dead`), but for chunks something live reaches.

A store keeps a file of `store.RESERVE` that only takes room, so that a sweep of a full volume can
still compact; here only a store larger than it does (`reserve_of`), so many small repositories
cost nothing.

Each sweep logs what lives, what it freed, the packs it compacted, how long it took and why it left
anything. An admin reads the last one of the team
with `mirai kai team stats <team>`.

## Builds by commit

`authority.Artifact_Record` says which build of a commit there is: platform, label, digest and size.
A writer or a token that writes the cache records one with `remote.artifact_set`, and a member or a
token that reads finds them with `remote.artifact_list`, to bisect without building again. Records
name bytes and keep none. One ends `keep_days` after it was made, or once `keep_count` newer ones of
its platform and label are there; 0 is no bound. `mirai kai artifacts` lists, records and drops
them.

## Deployment

Upgrade the hub, launcher and publishing clients together: wire `kai/31`, manifest v3 and MREL v3
archives, `mirai-play/3`. Back up first. Install a signed release from Explore before reopening
publishing. Older manifests lack a signed tree and cannot be reused, installed or rolled back to:
republish all three targets with the same game ID and publisher account. A game is published by a
device of an account, and its `publisher` is that user.

- `mirai build hub` builds `bin/mirai-hub`, the server with Mirai's services; `mirai build kai`
  builds `bin/mirai-kai`, the [standalone `kai`](model.md#the-standalone-kai). With
  `--target linux_arm64` (needs `ld.lld`) each cross-builds one static file with `-linux-arm64` in
  its name. SQLite is linked statically.
- **A server of Mirai's platform runs `mirai-hub`.** An upgrade from a `mirai-kai` of before
  replaces the file and the `ExecStart` of its unit; the flags and variables are the same.
- Authority v2 requires a new server folder. Preserve the original folder and verify backups
  with the matching revision. For older deployments follow the
  [recovery runbook](../../../../docs/PLAN_MIRAI_ONLINE.md#step-0-kai-recovery-runbook).
- The store needs local ext4 or xfs, never overlayfs or NFS.
- Open UDP 7350 (Kai and live sessions) and the Play port (UDP 7351). Nothing of Kai is on TCP but
  HTTP, where it is served.
- To serve Play keep the server key, root and accounts, and append
  `--play-port 7351 --public-play HOST:7351`. Removing them disables Play coordination.
- Explore needs `GET /api/v1/games` over HTTPS on the Kai hostname, or `MIRAI_CATALOG_SERVICE` with
  a pinned Kai server (an explicit loopback uses HTTP). The catalog key must match any configured
  pin.
- Clients default to the pinned official server `kai.mirai.net.ar:7350`, and Play to UDP 7351 there.
  Override with `MIRAI_KAI_SERVER=HOST:7350#SERVER_PUBLIC_KEY_HEX` (or Settings) and
  `MIRAI_PLAY_SERVICE=HOST:PORT`. A match code can change neither the address nor the trusted key.

```ini
[Unit]
Description=Kai server
After=network-online.target
Wants=network-online.target

[Service]
User=kai
ExecStart=/opt/kai/mirai-hub-linux-arm64 serve --root /var/lib/kai \
  --public kai.example.com:7350 \
  --quota 5368709120 --cache-quota 1073741824 --disk-reserve 4294967296 \
  --relay-rate 2097152
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

The first start logs the `server:` and `operator:` that `mirai kai signup` needs; later
devices join by [invite](team.md#invites-and-joins).
