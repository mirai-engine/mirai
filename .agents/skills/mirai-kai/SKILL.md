---
name: mirai-kai
description: Kai, the native version control of Mirai and the org server that is its authority -
  `std/diff` (three-way merge), `kai` (changes, trees, conflicts as values, the operation log and
  undo, workspaces, drivers, the Noise connection and the `kai/20` wire), `kai/authority` (orgs,
  members, roles, repositories, invites, tokens, shared bookmarks by compare-and-swap, device
  heads, file locks), `kai/remote` (upload, pull, members as sources, a machine's orgs),
  `kai/cache` (peer and hosted DDC), `kai/hub` (the server `mirai kai serve`, R2, MPAK, Kai Pro,
  Polar, signed releases, match leases, SQLite accounts and friends), `mirai release`,
  `mirai account`, `mirai friends`, `cook/kai` (workspace and asset operations), `mirai kai` and
  `kai.*` methods.
  Use when versioning or sharing projects, resolving conflicts, inviting devices, publishing,
  pulling, locking files, sharing derived data, deploying a server or diagnosing refused or
  slow operations.
---

# Mirai Kai

Kai is Mirai's native version control and org sharing system: changes and operations live in the
machine's [store](../mirai-store/SKILL.md), and an org server (`mirai kai serve`) is the sole
authority for membership, shared bookmarks, and file holds. Local commits, undo, merges and cached
pulls need no server; backups, publishes, new pulls and org changes do. Optional per project
(`.mirai/kai`); used via `mirai kai`, `kai.*` RPC methods, and the
[editor Kai tab](../mirai-editor/references/kai.md#working-copy).

| Package | Layer | Role |
| --- | --- | --- |
| `std/diff` | 0 | Line histogram diff and three-way merge (imports nothing of Mirai). |
| `kai` | 4 | Records, trees, conflicts, op log, workspaces, drivers, Noise NNhfs + `kai/20` wire (`KAI0020`), chunk transfers and `Span`/`history_lacking` (`std/*`, `store`, `net`). |
| `kai/authority` | 5 | Server documents (org, refs/holds, uploads, audit log, releases, match leases) over a `Backing` with no I/O, clock or RNG (`kai`). |
| `kai/remote` | 6 | Client `Session`, push/pull, `Peers` (members as sources), `Team` local org cache, and live-editor coordination. |
| `kai/hub`, `tools/kai` | 6 / — | Org server, sweep, account and friend transactions. `mirai-kai` links SQLite statically on Linux ARM64 and x86-64. |
| `kai/cache`, `cook/kai` | 7 | Org build-cache client (`kai_cache`) and Mirai asset driver, `.kaiignore`, workspace verbs, locks and shared cook cache (`kai_assets`). |

## Map

- **Model & workspaces:** [records](references/model.md#records),
  [conflicts](references/model.md#conflicts), [drivers](references/model.md#drivers-and-diff),
  [operations & undo](references/model.md#operations-and-undo),
  [workspaces](references/model.md#workspaces),
  [`.kaiignore`](references/model.md#what-is-not-versioned) and
  [verbs & states](references/model.md#verbs).
- **Machine, org & access:** [machine](references/org.md#the-machine),
  [org & roles](references/org.md#roles),
  [bookmarks & heads](references/org.md#shared-bookmarks-and-device-heads),
  [revert](references/org.md#revert-and-the-journal),
  [obliterate](references/org.md#removed-for-good),
  [commit & publish](references/org.md#commit-and-publish),
  [invites](references/org.md#invites-and-joins) and [tokens](references/org.md#tokens).
- **Transport, sync & cache:** [connection](references/sync.md#the-connection),
  [requests](references/sync.md#requests-and-refusals), [push/publish](references/sync.md#publish),
  [pull](references/sync.md#pull), [peer sources](references/sync.md#members-as-sources),
  [locks](references/sync.md#locks), [live sessions](references/sync.md#live-sessions),
  [cache](references/sync.md#the-cache) and [offline](references/sync.md#with-the-server-away).
- **Server (`mirai kai serve`):** [server](references/server.md#the-server),
  [state on disk](references/server.md#state-on-disk),
  [R2 and pack recovery](references/server.md#object-storage-and-recovery),
  [org plans and billing](references/server.md#org-plans-and-billing),
  [`--verify`](references/server.md#checking-a-servers-folder),
  [limits & quotas](references/server.md#limits-and-quotas),
  [sweep](references/server.md#sweep-and-retention) and
  [deployment](references/server.md#deployment).
- **Editor & CLI:** [editor Kai](../mirai-editor/references/kai.md#working-copy),
  [team UI](../mirai-editor/references/kai.md#team),
  [common commands](../mirai-projects/references/projects.md#common-commands) and
  [asset merge](../mirai-assets/references/cli.md#merge).

## Workflow

### Start a project on Kai

1. `mirai new` enables Kai unless `--no-kai`; existing projects run `mirai kai init` (or `kai.init`
   / Enable Kai in the editor).
2. Work directly in the working change `@` (no staging): `status [--ignored]`, `diff`, `commit`,
   `undo`/`redo`, `resolve`, `switch`, `restore`. For agent experiments use
   `mirai session start --sandbox` or `mirai kai sandbox` (or `mirai kai workspace add <folder>`),
   and never `publish` unless the owner asks.
3. For org setup, invites, joining, cloning, publishing and server deployment see
   [org.md](references/org.md#commit-and-publish), [sync.md](references/sync.md#pull) and
   [server.md](references/server.md#deployment).

### Publish a game and manage devices

- Keep the `game_id` in `project.mirai` across machines and releases. If it is missing, restore
  the published ID before updating. For a new game only, generate a nonzero ID of 32 lowercase
  hex digits. `mirai release publish` never assigns one.
- A new public ID requires a working [Explore catalog](references/server.md#deployment).
  The CLI checks every page for the same publisher and executable name, ignoring case,
  directories and platform suffixes. Reuse the reported ID or pass `--allow-duplicate-name`
  to skip the check for an intentionally separate game.
- `mirai release status` checks local inputs. The release panel checks on open. Use Refresh
  to detect edits while it stays open. Publish Game signs an immutable build for a game ID.
  Game publication works without a Kai workspace. When present, Kai must be clean relative to
  the parent of `@`. Commit locally or discard pending edits first. Publication checks disk
  before building and verifies content before upload without changing the working copy or
  publishing source to a bookmark. Local
  [builds](../mirai-projects/references/build.md#shipped-game) can use pending edits.
- Explore reads the 100 latest public heads once on entry and on Refresh. Only Load more
  requests another page. Install and update check the publisher and current signed release,
  then download and verify the native package as a guest without launching it; Play launches
  an installed release. The launcher caches catalog artwork at `<game_id>/thumbnail.png`
  for offline display and can read the cover from the installed game.
  Explore and match downloads show bytes received. Cancel discards the staged download and
  keeps existing versions. Uninstall moves all installed versions to the system trash after
  confirmation. Saves and recovered copies stay in place. Local copies remain removable
  when the catalog is offline or the game is delisted.
- `mirai release publish` builds Linux x64, Windows x64 and macOS ARM64 on any one of those
  machines. The editor's Kai tab offers Build All for local files and Publish Game or Update
  Game for one signed release. The head advances after every upload succeeds.
  Use `--visibility public` for Explore. Public builds require Release mode.
- Each artifact is an MREL v2 archive: a tree of the files' content-defined store chunks,
  then one MDC3 frame per distinct chunk. A v3 manifest signs the archive digest and the tree,
  which the installed files rebuild. An install or update fetches the tree, then reads only the
  frames no installed version of the game holds (gaps up to 64 KiB merge into one read). Each
  chunk is checked against its address before it is written. Uploads still send the whole archive.
- Select one or two platforms with a comma-separated `--target` for a partial update. Every artifact
  in a manifest signs the same revision of the project, engine and build mode. Omitted platforms
  can be retained from the current head without downloading them. When revisions differ, rebuild all
  platforms together. See [deployment](references/server.md#deployment) before upgrading.
- For prebuilt packages, omit `--target` and keep the complete output of `mirai build game`.
  Use `--shipped DIR` to supply the native build or repeat `--shipped TARGET=DIR` for
  other builds (`linux_x86_64`, `windows_x86_64`, `darwin_arm64`). Pass `--drop-targets`
  to remove omitted platforms. One signature covers the combined release.
- Keep networking and game content compatible across the builds. Each archive pins its Play
  endpoint from `--play-service host:port`, then `MIRAI_PLAY_SERVICE`, then the Kai host on
  TCP 7351. Use the same endpoint on every machine. The installer preserves the signed
  template in `mirai.play.source` and writes `mirai.play` with the selected manifest's
  game and release IDs. Verification checks both files before launch.
- `mirai release play` verifies the selected build and passes `--saves-dir <dir>` to the
  player. All installed versions of a game share the same saves outside the version folders.
  Updating to the current head removes unchanged older builds after successful verification.
  Explicit versions and match invitations never evict a newer build.
  A failed fingerprint triggers a fresh verified download. The previous directory stays in
  `releases/recovered-*/<release_id>` for manual recovery.
- `mirai account me` lists devices and pending approvals. The account principal owns releases
  across paired and recovered devices. Each device signs with its own key. Unbound pilot
  devices use a principal derived from that key.
- Registration, recovery, approval and revocation in the editor require a local Projects >
  Account gesture. Recovery codes appear once in the UI and never in an RPC or MCP result.
- `mirai friends list` shows relationships. Match invitations grant no project rights.
  Match leases pin a release while a host renews. See
  [networking](../mirai-networking/SKILL.md) for admission and direct play.

### Change Kai

1. Record or document layout changes bump `VERSIONS` (`kai/types.odin`) or `DOC_VERSIONS`
   (`kai/authority/authority.odin`) without migration; update `walk_children` (`kai/reach.odin`) if
   the record references other objects, and add hostile-input tests.
2. Wire message changes bump `NOISE_PROLOGUE` (`kai/noise.odin`) and `WIRE_BANNER`, and update
   `kai/wire.odin`, `kai/hub/server.odin` and `kai/remote/session.odin`.
3. Shared CLI/editor logic goes into `kai/remote` (no workspace) or `cook/kai` (workspace), never
   duplicated in `editor` or `tools/mirai`; surface actionable errors via `t.why`.

## Invariants

- **Engine-agnostic core:** `kai` never imports engine packages; Mirai enters via `cook/kai`
  (`Driver` and git plugin checkouts).
- **Content-addressed & strict:** every record is a store object with kind+version meta; hostile
  bytes return `Corrupt` and version mismatches fail without migration. The server verifies change
  signatures before any ref names them; local reads do not.
- **Atomic operations & non-blocking conflicts:** one operation = one store commit = one undo.
  Conflicts are values in trees (never blocking work); editing the partial checkout resolves them.
- **Server authority & monotonic bookmarks:** the server owns orgs, roles, bookmarks, heads, holds
  and audit logs via conditional writes (`UPDATE_TRIES`). Bookmarks move only forward by
  compare-and-swap (going back is a revert change) and only when the closure is complete and no
  hold blocks changed paths. Refused publishes leave the working change open and untouched.
- **Security & isolation:** TCP Noise NNhfs (X25519 + ML-KEM-768) with Ed25519 key pinning; invites
  and tokens store only hashes; each org and repository uses its own store on the server; public
  repos expose only published bookmarks/history (no device heads, holds, journal or peer
  introductions) and refuse commits adding secret-like filenames.
- **Exclusions & sparse workspaces:** structural ignores (`.mirai`, `.git`/`.hg`/`.svn`/`.jj`,
  git plugin checkouts, OS litter) plus root `.kaiignore` (exclusions only, no `!` or `**`);
  checkouts never overwrite or delete ignored files. Partial workspaces keep omitted entries as
  `STAT_ABSENT`.
- **Safe sweep & obliterate:** server sweeps never reclaim objects reachable from refs, active live
  sessions or in-flight uploads, and abort reclamation on unreadable objects. Obliterated files are
  tombstones in `Refs.obliterated` without rewriting history.

## Verification

| Area | Command |
| --- | --- |
| Diff & merge | `mirai test std/diff --no-gpu` |
| Core model, Noise & wire | `mirai test kai --no-gpu` |
| Authority documents & roles | `mirai test kai/authority --no-gpu` |
| Remote sync & cache client | `mirai test kai/remote --no-gpu`, `mirai test kai/cache --no-gpu` |
| Hub server, sweep, verify & relay | `mirai test kai/hub --no-gpu` |
| R2, pack recovery and DDC introductions | `mirai test kai/hub s3_test.odin packs_test.odin ddc_peers_test.odin --no-gpu` |
| Hub billing and HTTP routes | `mirai test kai/hub billing_test.odin match_test.odin --no-gpu` |
| Workspace, asset merge & flows | `mirai test cook/kai --no-gpu` |
| Releases and accounts | `mirai test tools/mirai release_test.odin account_test.odin --no-gpu`, `mirai test editor release_test.odin account_test.odin --no-gpu` |
| Static Linux ARM64 server binary | `mirai build kai --target linux_arm64` (when touching server/CLI) |

Editor Kai tests: [mirai-editor verification](../mirai-editor/SKILL.md#verification).
