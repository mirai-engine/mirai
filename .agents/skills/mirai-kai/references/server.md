# The Kai server

`mirai kai serve` (and headless `mirai-kai serve`), `kai/hub`, verification, limits, sweep and
deployment (`hub.SERVE_USAGE`).

## The server

- Sole authority for its orgs: documents (`kai/authority`), per-repo chunk stores, and per-org
  build caches. Request handlers live by area in
  `kai/hub/{server,admit,storage,refs,cache,sweep}.odin`. Everything from clients is verified (chunk
  hashes, change signatures, closure completeness, per-repo roles); the server holds repos in the
  clear and never signs changes.
- Startup prints `server: host:port#key` (using `--public` if set) and, unless `--open`,
  `operator: <hex>`. `--open` lets anyone create free orgs bounded to 1/device,
  `OPEN_PER_ADDRESS_DAY` (3)/address/day, `--open-quota` (`OPEN_QUOTA`, 5 GiB), and `--max-orgs`
  (`ORGS_DEFAULT`, 64; operator-created orgs use `--quota` only).
- `--host` binds IPv4/IPv6 (`::` = dual-stack), `--port` defaults to `KAI_PORT` (7350), `--key`
  places secrets outside `--root`. No UPnP/NAT-PMP; requires reachable address/port.
- `--play-port N` enables native Play Noise TCP on the same host with the server key. Zero
  disables it by default. Use `-1` for an OS-selected test port. Forward UDP on the Kai
  `--port` for the shared echo. Play and HTTP each have 16 workers, separate from the eight
  download slots and Kai connections. A Play echo token lasts five seconds and accepts
  retries from the TCP peer's IP. The UDP probe and reply each occupy 40 bytes.
- Set `--public-play host:port` to the reachable Play TCP endpoint for browser join codes.
  Without it, the Play API at `--http-addr` uses the local Play port on `127.0.0.1`
  for loopback tests. Use `--trusted-proxy` only for a proxy that supplies the client address.
- To host your own landing page, point `--web-root` at a directory with `index.html` and any
  of `styles.css`, `mark.svg`, `play.js` and `billing.js`. Without a web root, the HTTP API
  remains available at `--http-addr` and requests for static files return 404.
- `GET /api/v1/games` returns up to 100 public heads ordered by signed creation time and
  game ID, descending. When `next` is nonempty, request `/api/v1/games?after=<next>` for
  the following page. The proxy must pass this 48-character lowercase hex cursor unchanged.
  The catalog and game detail include the image, public handle and optional project description
  (up to 255 UTF-8 bytes on one line). On a verified upload
  the server stores the packaged cover under `catalog/<game_id>/<release_id>.png` and
  the description beside it with a `.txt` extension.
  An operator can override it with a 128x128 PNG up to 64 KiB at `catalog/<game_id>.png`.
  The launcher caches installed covers.
- Uploads are closed by default. Use `--release-allow <key_hex>` for each publisher device
  or `--release-open` to accept uploads from any device. Org creation has its own `--open`.

## State on disk

Under `--root` (`kai-server` default; one server process per root because
[store](../../mirai-store/SKILL.md) holds pack locks):
- `key` (or `--key`): 32-byte Ed25519 seed + 32-byte operator secret (owner-only, fsynced).
- `state/`: authority docs (`org/<org>`, `refs/<org>/<repo>`, `uploads/<org>/<repo>`), versioned by
  SHA-256 and updated atomically via fsync + rename + `base.folder_sync` (`UPDATE_TRIES` -> `Busy`).
  Empty write deletes a document.
- `accounts.db` is the embedded SQLite database for accounts, device bindings, pairing,
  recovery code hashes, friends, blocks and invitations. Back up a consistent snapshot
  alongside the authority documents and immutable objects at the same checkpoint.
- Release channels and match leases are authority documents. The hub stages resumable uploads
  in `releases/uploads` and seals artifacts in `releases/objects` or the configured R2 bucket.
  An exact artifact from the current head keeps its original device key. For releases that
  share objects across devices, `state/release_objects/<manifest_hash>` records those keys.
  Back up these documents with the channels. The upload sweep only removes staging files.
- `orgs/<org>/repos/<repo>` and `orgs/<org>/cache`: isolated per-repo and cache stores opened lazily
  outside the server lock (`store_take`/`store_done`). Removing a repo drops its store and docs
  cleanly (`repo_drop`) once active requests finish (concurrent requests get `Busy`).

## Object storage and recovery

For Cloudflare R2, set `--r2-endpoint` to the HTTPS S3 endpoint and `--r2-bucket` to a private
bucket. Defaults are `--r2-region auto` and `--r2-prefix mirai`. Supply
`MIRAI_R2_ACCESS_KEY_ID` and `MIRAI_R2_SECRET_ACCESS_KEY` only in the server environment.
The hub signs S3 requests with SigV4 and uses curl for HTTPS. Pass the same storage settings
to offline verification. Keep the server key, authority documents and SQLite checkpoint
in the backup even when all release bytes live in R2.

The public artifact handler checks release visibility, platform, object length and requested
range. R2 downloads return HTTP 307 to a presigned GET (five minutes by default). Request the
artifact again for a fresh URL. Local storage streams bytes from the hub. Keep signed URLs and
invite paths out of logs.

Sealed MPAK files separate repository metadata and data by org and repo, and DDC by org.
On a blank node, `pack_rebuild_index` lists one prefix, range-reads each footer and trailer,
and checks the version, kind, digest, sorted hashes and contiguous offsets. It needs no payload
reads to rebuild the index. `pack_read_chunk` checks BLAKE3 on each subsequent range read.
Compaction reads the live chunks of a pack in merged ranges (dead gaps up to 1 MiB read through,
16 MiB per read) and checks each chunk's BLAKE3.
This restores chunk locations only. The pack helpers do not migrate local repositories or
recover refs, accounts or membership. Restore the matching checkpoint before serving traffic.

## Org plans and billing

One USD 12 monthly subscription covers the organization. Members share 100 GiB of repository
storage and 20 GiB of hosted cache by default. Free organizations have 5 GiB of storage.
Roles control repository access independently. Operator grants survive subscription changes.

In Teams open the organization and choose Upgrade to Pro or Manage subscription from the
options menu. The launcher uses the approved device to authenticate directly to the team's
HTTPS billing API. Review checkout in the browser or confirm cancellation of the selected
renewal in the launcher. The CLI checkout is
`mirai kai org checkout <org>`. Keep the result private. Use `mirai kai org plan <org>` to
inspect the effective plan. Operator grants have no paid renewal. Cancellation schedules the
end of a specific subscription and keeps access until its paid period ends.

The signed code names the hub key and expires two minutes after issuance. Keep clocks in sync.
Login consumes the code and returns only administered organizations and one action ticket
with the same expiry. Recheck device and admin role before checkout or cancellation. A
cancellation also checks the selected subscription against its signed webhook snapshot.
Restarting the listener invalidates outstanding codes and tickets. No website session grants
project access. A redirect, email or invitation cannot grant Pro.

Configure a private monthly product and the following server environment variables.

- `MIRAI_POLAR_ORGANIZATION_ID` and `MIRAI_POLAR_PRODUCT_ID` identify the merchant and product.
- `MIRAI_POLAR_ACCESS_TOKEN` needs `checkouts:write` and `subscriptions:write`.
- For embedded payment, set `MIRAI_BILLING_ORIGINS` to comma-separated HTTPS origins without
  trailing slashes. Allow the same hosts in the provider embed settings. Forward `X-Kai-Origin`
  on the checkout request. Native CLI checkout uses the hosted link without an embed origin.
- `MIRAI_POLAR_WEBHOOK_SECRET` authenticates a new Standard Webhooks endpoint.
- Give `--http-addr` a private listener. Forward HTTPS POST for `/api/v1/billing/login`,
  `/api/v1/billing/checkout` and `/api/v1/billing/cancel` with `X-Kai-Billing` from the same site.
  Disable body logging and caching. Forward POST `/api/v1/billing/webhooks/polar` with the
  original body, content length and webhook headers. Keep the native Kai port separate.
  Use Polar API version 2026-10 and subscribe to
  `subscription.created`, `subscription.updated`, `subscription.active`, `subscription.canceled`,
  `subscription.uncanceled`, `subscription.revoked`, `subscription.past_due`, `subscription.paused`,
  `subscription.resumed`, `order.paid` and `order.refunded`.
- For a disposable local server, use `--polar-sandbox`, separate test credentials and a
  separate root. Bind to loopback for Polar CLI forwarding. Never mix live and test events.

Keep the server key and operator secret in the encrypted backup. Signed checkout metadata
depends on the operator secret. Plan a migration before rotating it. Use Polar's delivery
log to retry missed events. Full refunds end access under the refunded subscription.

Cancellation retains Pro through the paid period. A failed payment starts a bounded grace
period. On downgrade stop new hosted DDC writes, expire disposable DDC first and keep source
history readable and exportable above quota. Only Pro can use persistent hosted DDC and
optional capped editor relay. Both plans allow direct peer DDC, direct editing and game
publishing. Gameplay has no relay.

## Checking a server's folder

- `mirai kai serve --verify [--root <folder>]` (`kai/hub/verify.odin`) runs offline (rejects
  runtime flags like `--port`/`--open`), writes nothing (`store.Scrub_Options.read_only`), prints
  one line per issue, and exits 1 on any error.
- Verifies: every org doc and repo `refs`/`uploads` doc decodes; every bookmark, device head and
  cache key reaches complete, hash-verified objects (respecting `Refs.obliterated` tombstones);
  store scrub finds no corrupt chunks or unreadable packs (sealed or committed unsealed).
- Test harnesses (all in `kai/hub/`):
  - `verify_test.odin`: deterministic `Pause_Point` hooks (`kai.TEST_ONLY`) stop mid-operation to
    verify atomicity.
  - `kill_test.odin`: kills server subprocesses mid-publish/sweep and verifies clean recovery
    (`KAI_KILL_DEATHS=200 KAI_KILL_RECLAIM=1 mirai test kai/hub kill_test.odin --no-gpu`).
  - `soak_test.odin`: concurrent uploads/publishes against continuous reclaiming sweeps
    (`KAI_SOAK_SECONDS=600 KAI_SOAK_SWEEPS=1000 mirai test kai/hub soak_test.odin --no-gpu
    --timeout 1500`).

## Stopping

`mirai kai serve` exits 0 cleanly on SIGTERM/SIGINT (Windows: Ctrl+C/Break, console close, or
`mirai-kai-stop-<pid>` event): stops accepting, drops unproved connections, waits up to
`STOP_SECONDS` (10 s) for active requests/uploads to finish `Put_End`, stops sweep at the next
repo, and closes all stores.

## Limits and quotas

- **Connections:** `SERVER_CONNECTIONS` (256; measure scaling via
  `KAI_SEATS=<N> mirai test kai/hub seats_test.odin --no-gpu`), `UNPROVED_MAX` (64),
  `UNPROVED_PER_ADDRESS` (8), `HANDSHAKE_SECONDS` (10), `FIRST_REQUEST_SECONDS` (10),
  `CONNECTIONS_PER_KEY` (16), `GUEST_SEATS` (32), `GUESTS_PER_ADDRESS` (4), `GUEST_FRAME` (256 KiB),
  `IDLE_SECONDS` (300 for non-watchers). Send buffers grow on demand; chunk buffers allocate lazily.
- **Watchers & relay:** `OUTBOX_BYTES` (64 KiB) per watcher on its own thread (full socket+outbox
  disconnects slow watcher). [Live relay](sync.md#live-sessions): max 32 routes server-wide, 8 per
  host, 4 MiB/s + 128 KiB burst per direction (min 512 B/datagram), capped to half the outbox so
  control events are never starved.
- **Roles & tokens:** refreshed every `ROLE_SECONDS` (2 s); max `TOKENS_PER_SESSION` (4).
- **Quotas:** `--quota` (org repos combined; `--open-quota` for free orgs) and `--cache-quota`.
  Pack sizes re-measured at most once/min without opening stores (`org_holds`). `Missing` returns
  remaining room so oversized pushes fail locally with `No_Space` before uploading; `Put_End`
  enforces `Full` authoritatively.

## Sweep and retention

Every `SWEEP_SECONDS` (1 h), `server_sweep` sweeps each org's stores without reclaiming anything
live:
- Serialized per repo (`sweep_lock` on `Refs_Gate`): exclusive lock to read refs -> unlocked mark
  of bookmarks, heads, and active live-session advertised revisions -> exclusive lock to walk newly
  written roots and reclaim the rest (`Head_Set`/`Bookmark_Move`/`Put` hold the gate shared).
- Active uploads recorded in `authority.Uploads` (renewed every `UPLOAD_RENEW_SECONDS` = 600 s;
  expire after `UPLOAD_QUIET_DAYS` = 7 quiet or `UPLOAD_DAYS` = 14 total) keep chunks written since
  the oldest active upload began.
- Any missing/unreadable reachable object (excluding `Refs.obliterated` tombstones) aborts
  reclamation (`Swept.incomplete`, `store.Sweep_Options.whole`).
- Device heads retire once reachable from a bookmark or `DEPARTED_DAYS` (30) after leaving the org;
  member heads never expire by age. Unlisted leftover repos are deleted whole.
- Cache sweep (exclusive cache gate) applies the shared
  [cache policy](../../mirai-store/references/store.md#caches): keys past `--cache-ttl`
  (`store.CACHE_TTL`, 14 days) go, and at `--pro-cache-quota` the oldest go down to
  `store.CACHE_LOW` (85%) of it.
- `--reclaim` runs an immediate full-reclaim sweep at startup and on every cycle (respecting
  `store.GRACE` for chunks written by a prior process).

## Deployment

Upgrade the Kai hub, launcher and publishing clients together for wire `kai/20`, manifest v3
and MREL v2 archives. Verify the description and cover in Explore and install a signed release
before reopening publishing. Back up the store before upgrading. The server preserves
authenticated history. A v1 or v2 manifest lacks a signed
tree and cannot be reused, installed or selected for rollback by v3. Republish all three
targets with the same game ID and publisher account to advance an old channel. Check the game
ID in `project.mirai` before publishing.

- Build on Linux x86-64 with `mirai build kai` for `bin/mirai-kai`. Both Linux targets link
  embedded SQLite statically. For an org document v3 to v4 cutover follow the
  [recovery runbook](../../../../docs/PLAN_MIRAI_ONLINE.md#step-0-kai-recovery-runbook)
  before switching the node.
- Cross-build static Linux ARM64 binary (requires `ld.lld`):
  `mirai build kai --target linux_arm64` -> `bin/mirai-kai-linux-arm64` (pinned musl, zero runtime
  dependencies). Store requires local ext4/xfs (never overlayfs or NFS).
- Open TCP `7350` (Noise — no TLS needed) and UDP `7350` (live-session and Play echo).

For a restricted Play pilot, back up the existing state and keep the same server key, root,
storage and account configuration. Use `mirai-play/2` on the hub, launcher and game.
Append these arguments to the existing service, replacing both placeholders.

```text
--play-port 7351 --public-play HOST:7351 --release-allow PUBLISHER_DEVICE_PUBLIC_KEY_HEX
```

Allow inbound TCP 7351 and retain TCP and UDP 7350. Use only the approved device's public
Ed25519 key from its account device list. Leave unrestricted releases and relay disabled.
Explore also needs the catalog at `GET /api/v1/games`. Serve it over HTTPS on the Kai hostname
or set `MIRAI_CATALOG_SERVICE=HOST:PORT` with a pinned Kai server. An explicit loopback service
uses HTTP for local tests. The official launcher defaults to the catalog on `mirai.net.ar`.
The catalog key must match any configured Kai pin. Match coordination uses native TCP.

Restart the service and confirm that a second, unlisted device cannot upload.
Use a disposable public build to test before
publishing game content. Removing these arguments and restarting disables new uploads and
Play coordination. Existing public releases remain public.

Without overrides, `kai.default_server` points to the pinned official server on
`kai.mirai.net.ar:7350` (and Play defaults to TCP 7351 on the same hostname). To target another
server, set `MIRAI_KAI_SERVER=HOST:7350#SERVER_PUBLIC_KEY_HEX` or enter it in Settings. For
another Play address set `MIRAI_PLAY_SERVICE=HOST:PORT` to the endpoint in the published build. A
match code cannot change either the configured address or the trusted public key.

```ini
[Unit]
Description=Kai server
After=network-online.target
Wants=network-online.target

[Service]
User=kai
ExecStart=/opt/kai/mirai-kai-linux-arm64 serve --root /var/lib/kai \
  --public kai.example.com:7350 \
  --quota 200000000000 --cache-quota 50000000000
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

First start logs `server:` and `operator:` for `mirai kai org new`; subsequent devices join via
[invites](org.md#invites-and-joins).
