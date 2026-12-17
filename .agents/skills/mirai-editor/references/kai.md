# Kai in the editor

Kai's model, protocol, orgs, locks and server live in [mirai-kai](../../mirai-kai/SKILL.md). This
file covers only the editor's UI, threading, and workspace integration: the Kai tab
(`editor/kai_panel.odin`, `editor/kai_team_panel.odin`, `editor/kai_detail.odin`), launcher
repositories (`editor/kai_launcher.odin`), and thin `kai.*` RPC wrappers (`editor/api_kai.odin`,
`editor/api_kai_team.odin`; live schemas via `mirai rpc describe kai`).

- Kai is [optional](../../mirai-kai/SKILL.md#start-a-project-on-kai): the editor opens `.mirai/kai`
  if present and never creates one automatically (New Project's checkbox toggles `--no-kai`; a
  project without Kai shows Enable Kai -> `kai.init`). Collab guests and finite `--frames` runs
  never open a workspace.
- Every Kai tab action calls its `kai.*` method (backed 1:1 by `cook/kai` / `kai`
  [verbs](../../mirai-kai/references/model.md#verbs)); unavailable buttons disable with hover
  reasons. File diffs open inline (`ka.file_detail`, shared with live proposal diffs via
  `ka.detail_bytes`, capped at `ka.DETAIL_ROWS`, arena-allocated once on open).

## Working copy

- **Game Release** is available in the Kai tab even without a Kai workspace. Choose desktop
  targets before Build (`release.build`). The pending download includes the common linker
  once plus missing selected runtimes. Checking a target does not download anything. Open Folder
  (`release.open_folder`) opens the project's `.mirai/ship` directory. Publish Game and Update Game
  (`release.publish`) build selected platforms and publish one version with the selected visibility.
  Play Build installs the native package. Building locally leaves the published version unchanged.

- **Changes view:** status chips (server Connected/Offline/Local only, sync vs main, and backup
  status), change id + Describe/Undo/Redo, description box, and Commit / Publish to main / Pull.
- **Snapshots & zero-alloc idle:** editor writes and project watch events push paths via
  `kai_touched`; snapshots run once files settle (`KAI_QUIET`) with no open gesture or active Play
  (watch overflow triggers full scan). Tab view state refreshes into its arena (`kai_read`) only
  after operations; idle frames allocate nothing.
- **Operations:** workspace ops flush editor state and snapshot first, reload changed open files,
  and close a front document if its file vanished. Kai Undo/Redo are repo operations (distinct from
  document undo) and toast if undoing a published change.
- **Commit & split:** every file in CHANGES has a checkbox (persisted by path; conflicts from
  untouched parents are unchecked); unchecking files splits the commit (`kai.commit` with `files`),
  applying the description to the closed half. Expanding a log row shows changed files and a Switch
  action ("on demand" rows fetch missing files as a job).

## Team

- **Machine-wide `Kai_Team`** (`editor/kai_team.odin`): holds `remote.Team` over the machine store
  (also active in the launcher with no open project).
- **Watch thread (`editor/kai_watch.odin`):** holds its own `remote.Team` and one watching session
  to the open project's org (exponential backoff `KAI_RETRY_MIN`..`KAI_RETRY_MAX` when offline;
  stale locks stay visible). Rebuilds `Kai_Team_View` only when `watch.moved` advances.
  - **Auto-backup (`Kai_Backup`):** uploads `ka.backup_pending` on its own thread after workspace
    ops, syncs and jobs (paused during server jobs; refused backups wait for the next op/sync).
  - **Peer source (`kai_watch_hold`):** advertises held `main` checkouts and serves `Meet` peers
    ([members as sources](../../mirai-kai/references/sync.md#members-as-sources)); tracks
    `members_met` and `members_sent`.
  - **Collab invites:** receives member `Note` invites for `editor/collab_invites.odin`.
- **Jobs (`editor/kai_jobs.odin`):** one transfer job at a time (publish, pull, file-fetching
  switch/restore, clone, launcher folder pull/publish) on a worker thread holding the open
  project's workspace until `kai_job_poll` reclaims it. Changes view shows the progress strip with
  Cancel while a job runs (Team stays usable). Stale publishes display an inline "Someone published
  meanwhile" prompt (Pull and publish again / Pull / Dismiss).
- **Non-blocking requests (`editor/kai_requests.odin`):** single-file/admin RPCs (`kai.org`,
  `member`, `repo`, `invite`, `token`, `join`, `lock`) run one at a time off-frame; API callers use
  `api_kai_ask` ([handlers that wait](../../mirai-agent-api/references/api.md#fields-and-waits))
  and fail `-32600` inside batches.
- **Views:**
  - Launcher Teams (`kai_team_build(s, true)`): profile, job strip, Join team / New team actions,
    searchable org grid drilling into Members/Repositories/Invites/Tokens/Forget (one-time invite
    and token secrets show with a copy button).
  - Launcher Account handles registration, device approval, recovery and profile edits. The empty
    display name suggests the username and uses it at registration. Friends includes joining by
    code as a guest. Sidebar counts cover incoming requests and live invites in Friends and pending
    device approvals in Account. Friends offers actions beside the person and keeps removal
    and blocking in the row menu. Settings holds presence, project folder and startup options.
    Advanced contains the Kai server and engine branch. Friends previews show the publisher and
    version on request, and always show the network privacy warning before joining.
  - In-project Kai -> Team (`kai_team_build(s, false)`): profile, job strip, and only this
    project's linked org.
  - Projects screen (`editor/kai_launcher.odin`, `editor/projects_local.odin`) offers Pull,
    Publish and Download on the relevant rows. Right-click or open the row menu for location,
    size, branch and sync details, cache cleanup preserving `.mirai/kai`, or removal to the Trash
    after snapshotting. Removal refuses unsafe, open and engine paths. Failed opens offer Retry.
    Details reveals diagnostics and targeted repairs. New project keeps plugin selection under
    Choose plugins.
- **Locks & cache:** unmergeable edited files auto-lock once (`kai_lock_apart`); changed rows show
  lock ownership/actions; editor builds/imports attach `ka.org_cache_open` when linked to an org.

## Conflicts

Conflicted assets unfold into per-field ours/theirs rows (`ka.conflict_fields`) in the Changes tab;
Resolve writes chosen fields, Take ours / Take theirs resolves whole files (including text/binary),
and any manual file edit also settles the conflict (`ka.conflict_settle`). `kai.resolve` invokes the
same `ka.resolve` procedure as `mirai kai resolve`
([conflicts](../../mirai-kai/references/model.md#conflicts)).

## Authors

Changes sign with the machine identity (`ka.identity_load`). `Kai_Authorship` queues AI turn IDs
from history steps and collaboration guest keys (from Hello) between snapshots; snapshotting drains
them into change coauthors and attaches a `turn` store object (`Kai_Turn`, unread by Kai) per AI
turn (`ka.snapshot_authored`).
