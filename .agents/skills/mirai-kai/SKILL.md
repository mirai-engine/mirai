---
name: mirai-kai
description: Kai, Mirai's version control and team server. Use to commit, push, pull, undo,
  resolve conflicts, lock files, invite devices, set roles, share derived data (DDC), release or
  install games, run or back up `mirai kai serve`, change `kai/`, `store/` or `transport/` (a copy
  of mirai-engine/kai), accounts and friends, or when an operation is refused or slow.
---

# Mirai Kai

Kai is Mirai's native version control and team sharing system: commits and operations live in the
machine's [store](../mirai-store/SKILL.md), and a team server (`mirai kai serve`) is the sole
authority for membership, shared branches, and file locks. Local commits, undo, merges and cached
pulls need no server; backups, pushes, new pulls and team changes do. Optional per project
(`.kai`); used via `mirai kai`, `kai.*` RPC methods, and the
[editor Kai tab](../mirai-editor/references/kai.md#working-copy).

`kai/`, `store/` and `transport/` are a copy of
[mirai-engine/kai](https://github.com/mirai-engine/kai) at the commit `kai.lock` names, without its
tests: [change them there](#change-kai), never here.

| Package | Layer | Role |
| --- | --- | --- |
| `std/diff` | 0 | Line histogram diff and three-way merge (imports nothing of Mirai). |
| `transport` | 0 | The [UDP transport](../../../transport/README.md) of the engine, which carries every connection of Kai (`core:`). |
| `kai` | 4 | Records, trees, conflicts, op log, workspaces, drivers, connections (`link.odin`, `kai/31`), chunk transfers and `Span`/`history_lacking` (`std/*`, `store`, `transport`). |
| `kai/authority` | 5 | Server documents (user, team, repo, catalog, refs/locks, uploads, build records, audit log) over a `Backing` with no I/O, clock or RNG (`kai`). |
| `kai/remote` | 6 | Client `Session`, push/pull, `Peers` (members as sources) and `Machine` (what this machine was told of its teams). |
| `kai/cache` | 7 | Team build-cache client (`kai_cache`). |
| `kai/client` | 7 | Workspace verbs, reports, locks, backups, sandboxes and `.kaiignore` defaults of any folder; a `Host` adds what a program knows of its projects. |
| `kai/hub` | 7 | Team server and its sweep; a `hub.Extension` adds services. |
| `kai/cli` | 8 | The command line, which the standalone `kai` of mirai-engine/kai runs too. |
| `online`, `online/service` | 7 / 8 | Mirai's platform: clients of friends, presence, releases, matches and live editing, and their services as an extension of the hub. Its users are those of Kai. |
| `cook/kai` | 7 | Kai over Mirai projects: the `Host` (asset merge, manifest, plugin checkouts) and the shared cook cache (`kai_assets`). |
| `tools/hub` | — | `mirai-hub`: the server with Mirai's services alone, for a headless machine. |

## Map

- **Model & workspaces:** [records](references/model.md#records),
  [formats & compatibility](../../../docs/KAI_FORMAT.md#the-contract),
  [conflicts](references/model.md#conflicts), [drivers](references/model.md#drivers-and-diff),
  [operations & undo](references/model.md#operations-and-undo),
  [branches](references/model.md#branches),
  [workspaces](references/model.md#workspaces),
  [standalone `kai`](references/model.md#the-standalone-kai),
  [`.kaiignore`](references/model.md#what-is-not-versioned) and
  [verbs & states](references/model.md#verbs).
- **Machine, team & access:** [machine](references/team.md#the-machine),
  [team & roles](references/team.md#roles),
  [branches & heads](references/team.md#shared-branches-and-device-heads),
  [journal](references/team.md#the-journal),
  [obliterate](references/team.md#removed-for-good),
  [commit & push](references/team.md#commit-and-push),
  [invites](references/team.md#invites-and-joins) and [tokens](references/team.md#tokens).
- **Transport, sync & cache:** [connection](references/sync.md#the-connection),
  [requests](references/sync.md#requests-and-refusals), [push](references/sync.md#push),
  [pull](references/sync.md#pull), [peer sources](references/sync.md#members-as-sources),
  [locks](references/sync.md#locks), [live sessions](references/sync.md#live-sessions),
  [cache](references/sync.md#the-cache) and [offline](references/sync.md#with-the-server-away).
- **Server (`mirai kai serve`):** [server](references/server.md#the-server),
  [state on disk](references/server.md#state-on-disk),
  [Buckets and pack recovery](references/server.md#object-storage-and-recovery),
  [`--verify`](references/server.md#checking-a-servers-folder),
  [limits & quotas](references/server.md#limits-and-quotas),
  [extensions](references/server.md#extensions),
  [sweep](references/server.md#sweep-and-retention) and
  [deployment](references/server.md#deployment).
- **Editor & CLI:** [editor Kai](../mirai-editor/references/kai.md#working-copy),
  [team UI](../mirai-editor/references/kai.md#team),
  [common commands](../mirai-projects/references/projects.md#common-commands) and
  [asset merge](../mirai-assets/references/cli.md#merge).

## Workflow

### Start a project on Kai

1. `mirai new` enables Kai unless `--no-kai`; existing projects run `mirai kai init` (or `kai.init`
   / Enable Kai in the editor), and so does any other folder: Kai needs no `project.mirai`.
2. Work directly in your changes, `@` (no staging): `status [--ignored]`, `diff`, `commit`,
   `undo`/`redo`, `resolve`, `branch`, `switch`, `restore`. For agent experiments use
   `mirai session start --sandbox` (or `mirai kai branch <name> --in <folder>`), and never `push`
   unless the owner asks.
3. For team setup, invites, joining, cloning, pushing and server deployment see
   [team.md](references/team.md#commit-and-push), [sync.md](references/sync.md#pull) and
   [server.md](references/server.md#deployment).

### Publish a game and manage devices

- **Game id.** Keep `game_id` in `project.mirai` across machines and releases; if it is missing,
  restore the published one. Only a new game generates a nonzero ID of 32 lowercase hex digits:
  `mirai release publish` never assigns one. A new public ID is checked in
  [Explore](references/server.md#deployment) for the same publisher and executable name; reuse the
  reported ID or pass `--allow-duplicate-name`.
- **State.** `mirai release status` checks local inputs. Publishing needs no Kai workspace; when
  there is one, it must be clean against the parent of `@`. It never changes the working copy or
  publishes source. Local [builds](../mirai-projects/references/build.md#shipped-game) can use
  pending edits.
- **Publish.** `mirai release publish` builds Linux x64, Windows x64 and macOS ARM64 on any of them;
  the editor offers Publish Game or Update Game. The head advances only after every upload succeeds.
  `--visibility public` lists the game in Explore; pass `--dev` or `--release` to choose build mode
  (defaults to release for public, dev for private). The account and its room
  ([quota](references/server.md#the-server)) are checked before the build. If publishing fails
  afterwards, `.mirai/release_build.json` says what was packed in the machine's store, and the next
  try with the same inputs sends that.
- **Targets.** Every artifact of a manifest signs the same revision of project, engine and build
  mode. A comma-separated `--target` updates some platforms and keeps the others from the current
  head; if revisions differ, rebuild all. For prebuilt packages use `--shipped DIR` (native) or
  repeat `--shipped TARGET=DIR` (`linux_x86_64`, `windows_x86_64`, `darwin_arm64`). `--drop-targets`
  removes omitted platforms.
- **Artifacts.** A build is published as a push is: its shipped folder is a folder of Kai
  (`kai.tree_build`), put in the machine's store with the strongest compression, and the manifest
  signs its address for each system. Only the chunks the account's store lacks are sent, so a file
  that a project, another system or another game has alike is on the server once. An installed game
  is verified by the address of its folder. An update reads only the chunks no installed version
  holds, from the bucket of the server when it has one, each checked.
- **Remove.** `mirai release remove GAME_ID` takes a game of the account out with all its releases
  and frees their room; its id stays the account's. With `--operator SECRET` it takes out anyone's
  and bars the id until `--allow`.
- **Play endpoint.** Each build pins it from `--play-service host:port`, then
  `MIRAI_PLAY_SERVICE`, then the Kai host on UDP 7351: use the same on every machine. Verification
  checks it before launch.
- **Installs.** Explore installs and verifies as a guest and never launches by itself. Saves live
  outside the version folders (`--saves-dir`) and survive updates and uninstalls. Updating removes
  unchanged older builds; explicit versions and match invitations never evict a newer one. A build
  whose files changed is downloaded again and the old folder kept in
  `releases/recovered-*/<release_id>`.
- **Accounts.** A Mirai account is the Kai user, by its `Principal_Id`: Mirai keeps no handle, name
  or device of its own ([accounts](references/team.md#accounts)). The user owns releases across its
  devices, each signs with its own key, and a device of no account publishes nothing.
- **Friends and matches.** Match invitations grant no project rights. A match lease pins a release
  while the host renews ([networking](../mirai-networking/SKILL.md)).

### Change Kai

1. Work in a checkout of mirai-engine/kai: commit and push there, with its `scripts/test.sh`. Then
   `uv run scripts/sync_kai.py <checkout>` copies that commit here and writes `kai.lock`. An edit of
   the copy fails `a_copy_of_kai_is_the_one_its_lock_names`. The packages import each other as
   `kai:`, a collection at the root of either repository, and compile here over Mirai's `std/`: a
   change to what Kai uses of it goes to both. The steps below are of that checkout.
2. A record's layout change bumps `VERSIONS` (`kai/types.odin`) and **keeps the reader of every
   version since v1.0** ([how](../../../docs/KAI_FORMAT.md#change-a-format)). Never edit a vector of
   `kai/format_v1_test.odin`. Update `walk_children` (`kai/reach.odin`) if the record references
   other objects, and add hostile-input tests.
3. Document layouts are defined by [Authority v2](../../../docs/KAI_FORMAT.md).
   Treat prior server folders as incompatible. Preserve backups before switching revisions.
4. Wire message changes bump `PROTOCOL` (`kai/link.odin`) and update `kai/wire.odin`,
   `kai/hub/server.odin` and `kai/remote/session.odin`.
5. Shared CLI/editor logic goes into `kai/remote` (no workspace) or `kai/client` (workspace), and
   only what needs an asset, a manifest or a plugin into `cook/kai`; never into `editor` or
   `tools/mirai`. Surface actionable errors via `t.why`. A message names commands as
   `kai <verb>`; Mirai shows it through `ka.said` (`kai.named`), which makes them
   `mirai kai <verb>`.
6. Who a user is stays in `kai/authority`. A service that needs it calls
   `authority.device_lookup`, `user_read` or `users_read` on `sv.backing`, and keys what it keeps by
   `Principal_Id`. Never copy a handle, a name or a device into `accounts.db`.
7. A service of Mirai's platform goes into `online/service` behind `hub.Extension`, with its
   messages from `kai.MSG_EXTENSION` on, never into `kai/hub`.

## Invariants

- **A repository of its own:** `store`, `transport` and `kai/*` import only each other and
  `std/{base,blake3,diff,jobs,subprocess,compressor/data}`, so they build with nothing else of
  Mirai. Mirai enters by `client.Host` (`cook/kai`: its program name, the hints of the Kai tab and
  the folders left out), `hub.Extension` (`online/service`) and `cli.Setup`
  (`tools/mirai/kai.odin`).
- **Content-addressed & strict:** every record is a store object with kind+version meta; hostile
  bytes return `Corrupt`. The server verifies commit signatures before any ref names them; local
  reads do not.
- **Old history always reads:** from v1.0 a newer Kai reads every older record and store layout, and
  rewrites none; the wire is strict instead ([contract](../../../docs/KAI_FORMAT.md#the-contract)).
- **Atomic operations & non-blocking conflicts:** one operation = one store commit = one undo.
  Conflicts are values in trees (never blocking work); editing the partial checkout until no
  marker line is left resolves them.
- **Server authority & monotonic branches:** the server owns teams, roles, branches, heads, locks
  and audit logs via conditional writes (`UPDATE_TRIES`). Branches move only forward by
  compare-and-swap (going back is one more commit) and only when the closure is complete and no
  lock blocks changed paths. Refused publishes leave your changes untouched.
- **Security & isolation:** Noise IK over UDP with ML-KEM-768 under its keys and the Ed25519 key of
  the server pinned; invites and tokens store only hashes; each team and repository uses its own
  store on the server; who writes nothing in a repo is given only what its branches (and to members
  its live sessions) show, never a backup; public repos also hide locks, journal and peers, refuse
  commits adding secret-like filenames, and are not made of a history that holds one. No tree names
  `.git`, `git~1`, `.kai` or another version control's folder (`part_valid`).
- **Exclusions & sparse workspaces:** structural ignores (`.kai`,
  `.git`/`.hg`/`.svn`/`.jj`, OS litter), those Mirai adds (`Checkouts` of `cook/kai`: `.mirai` and
  the git plugin checkouts) plus root `.kaiignore` (exclusions
  only, no `!` or `**`); checkouts never overwrite or delete ignored files. Partial workspaces keep
  omitted entries as `STAT_ABSENT`.
- **Safe sweep & obliterate:** server sweeps never reclaim objects reachable from refs, active live
  sessions or in-flight uploads (obliterated files excepted), and abort reclamation on unreadable
  objects. Obliterated files are tombstones in `Refs.obliterated` without rewriting history.

## Verification

| Area | Command |
| --- | --- |
| Kai itself, in a checkout of mirai-engine/kai | `scripts/test.sh [package...]` |
| Its web app, there | `node --test kai/hub/web_app_test.mjs` |
| The copy is that of `kai.lock` | `mirai test cook/kai lock_test.odin --no-gpu` |
| Friends, releases, matches and HTTP routes | `mirai test online online/service --no-gpu` |
| Asset merge, plugin checkouts & cook cache | `mirai test cook/kai --no-gpu` |
| Command line | `mirai test tools/mirai arguments_test.odin --no-gpu` |
| Releases and accounts | `mirai test tools/mirai release_test.odin account_test.odin --no-gpu`, `mirai test editor release_test.odin account_test.odin --no-gpu` |
| Static Linux ARM64 server binary | `mirai build hub --target linux_arm64` (when touching server/CLI) |

Editor Kai tests: [mirai-editor verification](../mirai-editor/SKILL.md#verification).
