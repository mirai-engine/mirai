# Mirai Online

Rollout of the official Mirai service: accounts, teams, game publishing, and match
links. Local creation, local Kai history, standalone exports and direct play stay usable without an
account; everything hosted is opt-in.

**Status, December 2026.** The code of steps 1 to 5 is in the repository: signed releases, match
leases, the native Play transport, accounts and friends, direct and hosted DDC.
The [Kai](../.agents/skills/mirai-kai/SKILL.md) and
[networking](../.agents/skills/mirai-networking/SKILL.md) skills describe it. Open: the
[recovery of the Kai node](#step-0-kai-recovery-runbook), which goes first and depends on nothing
else, and the [exit tests](#exit-tests), which need real machines, networks and accounts. This plan
authorizes no purchase or outage.

## Decisions

### Product

- **Two links.** *Share game* is a stable URL to the latest published release: no seat or host
  needed. *Invite to game* is a temporary link that pins a release and asks to join a running host.
  Listing a match publicly comes later, as an explicit choice of the host. None grants project
  rights.
- **Guest path.** The match link opens an HTTPS page with game, publisher, platform, size, version,
  whether the host is there and whether guests are allowed. A new player downloads the standalone
  package, launches it and pastes a code: no editor, account or launcher. Never read the clipboard
  by itself, put secrets in file names, change the executable per invite or assume that a browser
  can start a program.
- **Before a large download** check the host, guest entry and a build for the platform. Do not hold
  a seat meanwhile, and check again before admission. Only the native UDP handshake proves the
  route: never promise it.
- **Guests** have no Mirai account and no directory. Say that direct peers learn network addresses,
  and do not claim durable bans of anonymous people: hosts can require accounts, limit joins or
  close the invitation. Rejoining a seat uses the game's player identity, never the typed name.
- **Independent publishing.** Publishing a game never publishes its source, and vice versa. A
  rollback moves a release pointer. Active matches keep their version until their lease ends.
- **Trust.** Never run a download silently. A signature gives provenance, not safety. The publisher
  owns native code signing: never sign third-party code as Mirai.
- **No gameplay relay,** no automatic host migration and no hosted game simulation. Some
  pairs cannot connect: do not market universal connectivity.
- **Nothing is sold** (decided 22 December 2026): no plans, subscriptions, game sales or payouts to
  publishers. Anyone can host Kai, as with a self-hosted GitLab.

### Architecture

- **One identity.** A Mirai account is a user of Kai. Its handle, name, devices, passkeys, Google
  binding and recovery code live in the authority documents, each written by one conditional write.
  SQLite keeps only what Mirai adds, by principal: friends, blocks, match invitations and presence.
  Never assume a commit across both stores or keep a live SQLite file in a bucket.
- Handles are fixed, unique ASCII; display names are editable. No password or email. Losing every
  device, passkey and the recovery code loses the account, so its creation shows the code until the
  person confirms it is saved.
- A shipped game has no HTTP client and imports neither `kai` nor `cook`: match coordination is
  Noise over TCP in `net`. It never gets account credentials or a device signing key.
- Releases, repository packs and hosted DDC are separate in R2, with their own access, accounting
  and retention. Downloads go directly from R2, never through the node. No request per small chunk
  ([repositories on a bucket](PLAN_KAI.md#1-repositories-on-a-bucket)).
- Every published revision has an online origin: never rely on a peer to restore a repository.
- Never log invite URLs, guest names or full peer addresses.

### Hosting and cost

- Kai moves to **OVHcloud VPS-1 on Linux x86-64** (2 vCores, 4 GB, 40 GB, from USD 4.54 a month in
  December 2026). Free OCI A1 capacity in Sao Paulo is treated as unavailable, not waited for.
  Confirm price, renewal, region, IPv4, UDP and backup scope before paying.
- R2 Standard has free egress and bills storage and operations. Its storage price rises in 2027.
- Meter node egress apart from R2 and peers; the initial target is 5 to 10 GB a month. Alert at 70%
  and 90% of the agreed spend, throttle optional uploads first and keep a reserve for exports.
  Provider alerts do not cap bills. Never destroy history to make room.

## Step 0 Kai recovery runbook

- The OCI A2 trial ends on **22 December 2026 at 23:59:59 UTC** (20:59:59 in Argentina), or earlier
  if credits run out. Its boot backup was never restored, cannot move an ARM install to x86, and
  shares the account that can be lost.
- Do not delete the Oracle instance, boot backup or billing card until an independent encrypted
  application backup is stored off Oracle and verified on OVH.
- **Before migrating or republishing.** Team documents of the deployed node (v3) have no upgrade to
  Authority v2 (`kai/30`). While the old node answers, use its v3
  client: `mirai kai team list` on every machine, `mirai kai team show <team>` for each team,
  and compare with the server's inventory. Run `mirai kai clone <team> <repository> <folder>` for
  every repository without a local copy. Verify complete copies and published heads with their
  owners. Stop if any repository is missing or inaccessible.
- Back up at once with `scripts/kai_backup_restore.py`: signing identity, authority documents,
  repositories, accounts, configuration and restore instructions. Keep secrets out of source
  control.
- Provision the VPS (an owner's purchase) and check at least 2 GB of RAM for concurrent clones.
- Rehearse the restoration, then cut over with approval:
  1. Build Kai from the deployed revision for x86-64, restore offline on local ext4 or XFS, and run
     `mirai kai serve --verify --root <restored-folder>`. Compare every published head with the
     original. Keep this v3 restore for rollback.
  2. On a separate clean root of the current version enroll the teams again, restore
     permissions, republish from the verified copies and compare content and access.
  3. Set `--quota`, `--cache-quota` and `--disk-reserve` for a 40 GB disk before enabling writes
     (`restore --max-quota-gb N --max-cache-quota-gb N` budgets the first two), and check the room
     left under concurrent clones.
  4. From Argentina test a clone, pull, push, locks, UDP discovery and a live edit. Check what
     the editor and Eco depend on.
  5. Freeze writes, republish the last changes, verify, switch the endpoint and allow writes. Keep
     one writer and the server key. Incompatible clients must get an instruction to update.
- Roll back only after reconciling new writes. Test the recovery again before removing the original.
- Evidence so far: a local x86-64 build and hub tests. It is not a production restore, nor a measure
  of the VPS or its latency. The server held about 6.9 GB of repositories.

## Exit tests

| Step | Scope | Exit test |
| --- | --- | --- |
| 0 | Kai before the trial ends | Restore to an isolated host, verify head hashes, cut over once, rehearse rollback. |
| 1 | A private project's signed build | A clean machine downloads, verifies, launches and plays offline. A public download reveals no project files. Interrupted uploads, concurrent updates, wrong platforms, rollback. |
| 2 | Host, share and join by link | Two households, a guest without account or editor, the version pinned across Update Game. Revocation, full host, slow download, late join, lost seat, host exit, node restart. No game relay bytes. |
| 3 | Accounts, teams, friends | Duplicate handles at once, new device, recovery, revoked device, last admin, invitations, blocking, private testers, offline work. |
| 4 | Direct DDC and hosted source | LAN then WAN, all peers offline, revoked producer, corrupt or stale output, peer hit against local rebuild. Restore R2 packs on a blank node before moving live repositories. |
| 5 | The optional editor relay | Provider outage, relay exhaustion, zero relay bytes while it is off. Measured cost per team and release. |
| 6 | Library, patching, discovery | Upgrades per platform, declined launch, offline rollback, reporting and withdrawal. Only when usage supports the cost. |

At release, repeat the guest path on Windows, Linux and macOS ARM64 with public IPv4, dual stack,
mapped ports, ordinary NAT, CGNAT of Argentine providers and an unreachable pair, which must fail
bounded and with a clear reason. Record direct success rate, download and join time, reconnection
and cost by origin.

## Not built

- Release visibility is private or public only: private testers, friends and unlisted links are not.
- Reporting of public releases. The operator takes one out with `mirai release remove --operator`.
- Signing: Windows signing and reputation prompts, macOS Developer ID and notarization
  ([Apple](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution),
  [SmartScreen](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)).
  Sign before hashing the final packages.
- A handler that opens the installed game from the match page.
