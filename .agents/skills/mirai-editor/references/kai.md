# Kai in the editor

Kai, the version control of a project and how its team syncs, is owned by
[mirai-kai](../../mirai-kai/SKILL.md): what a change, a conflict, an operation, an org or an invite
is, and why. This file is only the editor's part: the Kai tab of the left panel, named
Version Control (Kai) on its rail button and header (`editor/kai_panel.odin`,
`editor/kai_team_panel.odin`, `editor/kai_detail.odin`), the Repositories of the projects screen
(`editor/kai_launcher.odin`), what the editor pushes to a workspace and the `kai.*` methods
(`editor/api_kai.odin`, `editor/api_kai_team.odin`).
Everything the tab does goes through `cook/kai` and `kai`, as `mirai kai` does with no editor: a
method and the verb of its name run the same procedure
([verbs](../../mirai-kai/references/model.md#verbs)), and a procedure the editor needs from the
command moves into `cook/kai`.

The editor opens a project that has `.mirai/kai` as a workspace of its own repository in the
machine's store (`editor/kai.odin`) and never makes one by itself: Kai is
[optional](../../mirai-kai/SKILL.md#start-a-project-on-kai). A project without one writes nothing
of Kai to it. Without one the tab shows "This project does not use version control." and Enable
Kai, which calls `kai.init`: it makes the workspace of the project's files and opens it, and is
refused when one is open or the editor has no store. The New Project dialog's "Version control
(Kai)" (on by default) is `mirai new`'s `--no-kai` when unchecked. A guest of a collaboration
session opens no workspace, and neither does a run that ends by itself after a count of frames (a
check of a build, a capture): only an editor someone drives records history, and a host records
what its guests do.

The tab has two views: Changes (the working copy, Commit, Publish to main, Pull, the
locks, the bookmarks and the log) and Team. Each button asks for its `kai.*` method, which runs
between frames as a call of an agent does; typing only changes what the person sees. A row of
buttons that would cut a label side by side at the tab's width stacks them, and a row of fields
holds only what fits. A button that cannot act now is disabled and says why on hover (a job runs,
the server does not answer, main is this copy already, only a writer of the repository publishes,
files are in conflict).

A file of a change opens in the tab where the view's list was (`editor/kai_detail.odin`), with
what the change did to it as `ka.file_detail` reads it, the same that `kai.diff` gives with
`file`: a text by its lines with their numbers, the lines it did not touch folded; an asset by the
rows and fields its driver tells apart, each on its entity; a binary or oversized file by its
sizes. A detail keeps `ka.DETAIL_ROWS` rows and counts the rest, is read once into its own arena
when it opens, and draws only the rows in sight. Bytes not in the store yet say so: a machine holds
the files of what it stood on, and a Switch or a restore brings those of another change from the
server.

## Working copy

- Changes heads with a status row: the server's chip (Connected to host, Offline: local work only,
  or Local only while the project is in no org) and the sync chip of the working copy against
  shared main (`kai_sync_text`: Synced, Ahead, Behind, Diverged, Unpublished; "on server" when
  main's files are not on this machine yet), and in an org the backup chip of the newest commit
  (Backing up, with the bytes sent on hover, or Not backed up, with why on hover; none when the
  server holds it). Then the change's id with Describe, Undo and Redo, the description, and the
  actions: Commit, then Publish to main and Pull.
- What the editor writes (history files, the registry's flush, a scene) and what the watch of the
  project folder sees are pushed as touched paths (`kai_touched`): a snapshot then stats only
  those. The working copy snapshots once the files are quiet (`KAI_QUIET`) and nothing is held in
  memory, a gesture open or a game playing. A watch that overflows makes the next snapshot read the
  folder.
- What the tab shows is read again after each operation into an arena (`kai_read`): a frame that
  changes nothing reads nothing of the repository and allocates nothing.
- An operation (switch, describe, undo, redo, restore, resolve, bookmark) first writes what the
  editor holds and snapshots; the files it writes are read again where they are loaded, and the
  document in front whose file went closes.
- Undo takes back the newest operation of the repository and Redo does again what the last undo
  took back, as [Kai defines it](../../mirai-kai/references/model.md#operations-and-undo); each
  click is one step (`kai.undo` and `kai.redo` take `steps`, and `kai.undo` a `to` operation of
  `kai.log` with `ops`), and neither is the undo of the document. An undo that takes back a
  change the org's main names says so in a notice: the org keeps it and Pull brings it again.
- Commit (`kai_commit`, `kai.commit`, `ka.commit`, the File menu's Commit) closes the working
  change and starts an empty one on it, on this machine alone: it needs no server, and the watch
  thread then backs it up on the org's server as this device's head without moving main
  ([commit and publish](../../mirai-kai/references/org.md#commit-and-publish)); the text typed
  names the change that closes, never the one that starts, in the same operation. With no file
  changed, no description and none typed there is nothing to close and it says so. It toasts what
  it did (`ka.commit_text`). `kai.commit` with `amend` describes a change again (the Describe icon).
  `kai.switch` and `mirai kai switch <change...> -m` stand the working copy on a new change over
  the given ones and describe it.
- Each file of CHANGES has a check, all on by default; Commit with some off takes only those (a
  split, `kai.commit` with `files`), the description going to the closed half. Checks
  are kept by path, and the files are read again after the snapshot: a file that appeared since is
  checked. A conflict of the parents the change did not touch has no check. The check of CHANGES is
  on while any file is: a click then unchecks them all, and with none checks them all.
- A change is named by `@`, `@-`, a bookmark or a prefix of its id (`ka.revision_find`). A click on
  a change of the log unfolds its changed files (each of which opens its detail) and, for older
  commits, a labeled Switch button that stands a new working copy on that change (`kai_switch`). A
  row whose files are on the server only (`Kai_Row.here`, read once per revision with
  `remote.files_lacking` into `Kai_State.here`) says "on demand": its Switch brings them first, as a
  job.

## Team

- The team is the machine's, not the project's (`editor/kai_team.odin`): `Kai_Team.team` is the
  `remote.Team` of the editor's store (profile and orgs, each with its server). A launcher with no
  project opens it too. A store whose Kai state does not open leaves Team saying why; the other
  views work, and an action opens it again.
- One watch thread (`editor/kai_watch.odin`, `Kai_Team.watch`) has a `remote.Team` of its own: it
  reads every org and the refs of its repositories from their servers when it starts and when
  asked (Refresh `kai_team_refresh`, a write `kai_team_wrote`, a job that ended), and holds one
  session to the open project's org (with none, the first org) on which it watches, reads and
  holds: a moved ref, lock or member list is read on it as it moves. Per org it keeps `Kai_Server`
  (connected or offline, host, last answered, why); an offline server is asked again after
  `KAI_RETRY_MIN`, doubling up to `KAI_RETRY_MAX`. The locks of the project's repository stay when
  the server does not answer, marked stale. What the views show is read into the team's arena
  (`kai_team_read`, `Kai_Team_View`) only when `watch.moved` moved: a frame that changes nothing
  reads and allocates nothing.
- The watch thread backs up the newest commit of the open project on its org's server, on a
  thread of its own (`Kai_Backup`, `ka.backup_pending` then `ka.backup`), whenever the server
  lacks it: after a workspace operation (`kai_finish` asks `kai_watch_backup_ask`), after a sync
  and after a job's end. A backup the server refused waits for one of those, since asking again
  changes nothing; one it did not answer goes again after `KAI_RETRY_MIN`, doubling up to
  `KAI_RETRY_MAX`. A job with the server (`kai_watch_busy`) ends the backup that runs and
  starts none, since a publish uploads the same; the watch thread alone writes the backup's
  state, and the frames read its bytes. `kai.status` says it in `backup` (`none`: on the
  server, or nothing to back up, as for a reader or a project in no org; `running`; `waiting`:
  the server did not take it, with `backup_why`), and one made with the server away goes up
  when it answers.
- The watch thread also tells the org's server when this machine holds the files of the open
  project's main whole (`kai_watch_hold`, `remote.peers_hold`) and serves them to the members the
  server introduces while they download (a `Meet` event, `remote.peers_meet`):
  [members as sources](../../mirai-kai/references/sync.md#members-as-sources). `kai.status`
  reports `members_met` and `members_sent` (chunks this editor sent to members since it
  started), counters of the watch that its meetings only add to.
- Jobs with the server (`editor/kai_jobs.odin`, `Kai_Team.job`): publish, pull, a switch or a
  restore that brings files, a pull into a new folder, and the launcher's publish and pull of a
  closed project, one at a time, each on
  a thread with a `remote.Team` of its own. A job on the open project holds its workspace until a
  frame takes it back (`kai_job_poll`): the tab shows what was last recorded and `kai.status`
  says so. `Kai_Job` keeps state, reason (stale, offline, unauthorized, conflicts, locked,
  other), progress (chunks, bytes, total; `kai_job_rate` gives bytes/s and time left) and its
  server; `kai.job` reads it and `kai.cancel` stops it keeping what moved. The strip of a job
  (`kai_job_build`) shows its title with Cancel, a bar and "moved of ~total · rate · time left"
  (`kai_progress_build`; the total is the repository's size when the org knows it, else what the
  chunks so far promise) and, while it runs, the server it moves with, as the views knew it when
  it started; once it ends, what it said
  or why it failed with Dismiss. While a job holds the open project's workspace, Changes shows
  only the strip and Team stays usable.
- Requests to the server (`editor/kai_requests.odin`, `Kai_Team.request`): what moves no files
  (`kai.org` new; `kai.member`; `kai.repo`; `kai.invite`, `kai.token`, `kai.join`, `kai.lock`,
  a collab note) runs one at a time on a thread with a `remote.Team` of its own, so
  no frame waits for a server; closing the team cancels it. `kai_request_poll` takes what it did
  between frames: the views are read again, an invite or token is offered once, the locks it
  read replace the watch's. A gesture of the person starts it and returns, and a failure is a
  notice. A call of the API asks it with `api_kai_ask` and waits on its connection
  ([handlers that wait](../../mirai-agent-api/references/api.md#fields-and-waits)): the handler
  runs again, `api_kai_asked` gives it the request that ended (or fails the call with why), and
  a call that arrives while another request runs waits its turn. In a batch these methods are
  refused (`-32600`), since a batch cannot wait.
- THIS MACHINE shows the profile (person and device) with Edit (`kai.org` with `name` and
  `device`); with none yet, its fields alone.
- The Launcher's Team view (`kai_team_build(s, true)`) shows THIS MACHINE and the job strip,
  `Join` and `New organization` buttons (opening inline cards: name, server prefilled with
  `vcs.default_server`, optional operator secret), and a grid of clickable organization cards
  (filtered by the launcher search box) with their server's chip. Clicking a card drills into that
  org's detail view with a Back button.
- An org's detail (`kai_org_build`) shows its role, its server's chip, `MEMBERS` (admins change
  other members' roles, None, Reader, Writer or Admin, via dropdown and remove them via trash
  button, calling `kai.member`; who a repository is for and a member's role in one are `kai.repo`,
  which the panel has no gesture for),
  `REPOSITORIES` (public, org only or listed, and whether main is here, on the server or not
  published yet), for admins `INVITES` and `TOKENS`, and Forget on this machine (`kai.org forget`,
  after a confirm).
- Inside an open project, Kai -> Team (`kai_team_build(s, false)`) shows THIS MACHINE, the job
  strip and this project's linked org (or a 1-line note pointing to Changes or Projects -> Team
  when not in an org yet); New organization, Join and unrelated orgs never appear inside a
  project.
- `INVITES` lists the pending invites (for whom, role, hours left) each with Remove
  (`kai.invite remove`), then the Writer | Reader | Admin role switch, a field for who it is for and
  Make invite (`kai_invite_make`). `TOKENS` lists the org's tokens (label, scopes, days left) each
  with Remove (`kai.token remove`), then the scope toggles (read, cache-read, cache-write), a label,
  the days it lasts and Make token. The invite or token is shown once (`Kai_Team.secret`) in a
  read-only field beside a compact clipboard icon button (`User_Icon.Paste`) that turns into a
  green checkmark for `KAI_COPIED_SHOW` when copied.
- Join (`kai_join`) and New organization ask the server while the call waits.
- Publish to main (Changes) starts a publish job (`kai.publish`): it commits the working change
  whole, uploads what the server lacks and moves main. When clean and `@-` matches shared `main`,
  the button reads `Up to date` (disabled). A project in no org yet goes into one in the same
  call, Public or Org only, after whatever may refuse, keeping the typed description on failure.
  A publish that is refused, whatever refused it, leaves the working change open as it was. One
  refused as stale (main moved past this copy; `kai.publish` fails with error data
  reason `stale`, or its job fails with reason stale) shows the notice "Someone published
  meanwhile" under the actions instead of a failed strip: Pull and publish again (`retry`),
  Pull, or Dismiss.
- `kai.log` with `moves` lists the journal of the project's shared bookmarks as the org's server
  said last, and `kai.publish` with `revert` starts a publish job that takes the bookmark back to
  a change of that list in a new change
  ([revert](../../mirai-kai/references/org.md#revert-and-the-journal)); the tab has no gesture
  for either.
- Pull (Changes, `kai.pull`) starts a pull job: it brings main and takes it into the working
  copy, local edits and commits staying and a clash becoming a conflict the tab lists.
- Locks (`kai.lock`: with `files` it takes them, with `release` it gives them up, with neither
  it lists; `force` takes over or drops another's, an admin's) stop a publish that changes a file
  another holds, on the server ([locks](../../mirai-kai/references/sync.md#locks)). An edited
  file no driver merges is locked at once (`kai_lock_apart`), unless another holds it. Rules are
  an admin's, through `kai.repo` with `hold`. A changed file's row has a lock column
  (`kai_lock_of`): this device's lock in accent releases it, another device's names its holder in
  danger, and on hover a free file offers Lock. LOCKS lists every lock of the repository with its
  holder, this device's with release. While the server does not answer, a danger strip says the
  locks are as it said last.
- BOOKMARKS shows a New branch action (creating a bookmark on `@`), the workspace's bookmarks, the
  repository's shared ones and the newest backed-up commit of each other machine of the org, as
  person@device (each clickable to start a change on it, with no move arrow).
- The projects screen header includes a Refresh icon button (`kai_team_refresh`). Linked local
  project rows show the sync chip of their working copy and a Pull button when shared main has
  what the working copy lacks (a Pull_Folder job, `ka.project_pull_folder`: a new working
  change merging main with what main lacks, so local edits and commits stay and a clash is a
  conflict value; a merge whose files are main's, with nothing described, is main alone), else a
  direct Publish button (a Publish_Folder job, `ka.project_publish_folder`) when ahead of shared
  main (a
  Conflicts badge while the working copy has conflicts, which a publish refuses; a Local changes
  badge for a reader, who may not publish), or a calm Synced chip, as `ka.Workspace_Sync` says: a
  working copy that holds main's files alone and says nothing more is Synced. A row whose folder a
  job writes shows its progress with Cancel. All projects also lists unpulled org repositories under
  a head per org with its server's chip (counted in its tab), cloned with one click (a Clone job,
  `kai.clone` with `org`, `repository` and `folder`, into the folder its tip names; once done it
  appears in the local list without opening automatically, and the row shows progress meanwhile).
  Team beside the tabs opens the
  Launcher Team view.
- A right click on a local row opens Open, Pull main, Clean build cache
  (`build.cache_clean`, never `.mirai/kai`) and Remove local copy (`editor/projects_local.odin`).
  Removal is refused for the open or opening project, the engine and its projects, the home, the
  store's folder and a folder that is no project; a Kai workspace is snapshotted first
  (`ka.project_set_aside`), the confirmation names the folder and warns when no org has all it
  holds, and the folder goes to the Trash, so files Kai does not track can come back. A last
  workspace drops its link, so its repository is offered to pull again.
- When an opening fails, the error banner offers Clean cache & retry.
- The builds and imports of the editor read derived data from the org's shared cache on a miss
  and write what they build (`ka.org_cache_open`, a `cache.Org_Cache_Open` with its own team per
  job), when the project is a workspace of an org's repository.
- Collaboration invites between members go as notes through the org's server (`remote.note`) and
  arrive on the watching session (`editor/collab_invites.odin`).

## Conflicts

- A conflicted asset unfolds into its fields (`ka.conflict_fields`), ours and theirs, read from the
  sides of the conflict. Resolve writes it with theirs for the fields picked; Take ours and Take
  theirs write one side whole, which is how text and binary files resolve. The conflict then goes
  and a snapshot records the file (`ka.conflict_settle`); any other edit of the file resolves it
  too. `kai.resolve` is the same for an agent as `mirai kai resolve` is in a terminal, through
  one procedure (`ka.resolve`), which snapshots first: with nothing it lists the files in
  conflict and the fields of each asset, with `file` alone it lists that file and changes
  nothing, with `file` and one way it takes `whole` (ours or theirs), `theirs` (the fields that
  take theirs) or `mark` (the file as edited by hand), and `all` with `whole` settles every
  file. A field that is none of the file's conflicts is refused with the fields that are.
  `kai.status` lists the files in conflict among the changed ones. [What a conflict
  is](../../mirai-kai/references/model.md#conflicts) and how the asset driver merges are Kai's.

## Authors

- A change is signed by this machine's identity (`ka.identity_load`, in the store). Who else
  changed it goes through the queue `Kai_Authorship`: the steps of the history since the last
  snapshot push the turn of the agent that made them, and the host of a session pushes the key of
  each editor whose edits or files it applies (each says it in its Hello). A snapshot drains the
  queue into the coauthors of the working change and, for each agent's turn, an attachment of
  type `turn` naming a small object of the turn (`Kai_Turn`) the editor puts in the store
  (`ka.snapshot_authored`). What a turn is stays the editor's: Kai carries the attachment unread.

## Verification

- `editor_kai_snapshot_diff_conflict_and_undo` (`editor/kai_test.odin`): snapshot, what a change
  shows and the detail of each kind of file, a merge with a conflict resolved by field, undo and
  redo.
- `editor_kai_commit_takes_only_the_checked_files` (`editor/kai_test.odin`): `kai.commit` with
  `split` and Commit with files unchecked while the list changes, and with all checked the text
  naming the change that closes; the split itself is
  `a_change_splits_by_paths_and_undoes_in_one_operation` in `kai`.
- `editor_kai_is_optional_until_enabled` and
  `editor_kai_methods_record_read_and_settle_the_working_copy` (`editor/kai_test.odin`: status,
  the log of changes and of operations, amend, undo by steps and to an operation, redo, restore,
  resolve, prune, and each refusal saying what to do).
- `collab_coauthorship_and_agent_turns_record_in_change` (`editor/collab_live_test.odin`): the
  key of a guest and the turn of an agent recorded in the host's change.
- `editor_kai_publishes_through_the_server_and_a_launcher_clones_it` (`editor/kai_test.odin`):
  two editors with their stores and a `hub.Server` on 127.0.0.1; the first makes an org with the
  operator's secret and publishes through `kai.publish`; the second, a launcher, joins and clones
  it into a folder through `kai.clone` with its progress and server; a stale publish says so,
  leaves the working change open and `retry` goes; the journal lists main's moves and two
  reverts take main back and forth;
  locks through the API with the holder on a changed file; a collab invite delivered by note; a
  commit goes up by itself as this device's head and main stays; with the server stopped a
  commit works, `kai.status` says `backup` waiting with `backup_why`, the server offline and the
  locks stale.
- `editor_kai_team_methods_ask_the_server_off_the_frames` (`editor/kai_test.odin`): the first
  call of `kai.invite` returns before the server answered, a second call waits its turn, one in a
  batch is refused, and each reads its own answer when it is called again.
- `editor_kai_team_view_shows_the_org_and_its_controls`,
  `editor_kai_team_methods_refuse_hostile_params` and `editor_kai_jobs_and_team_leave_nothing_held`
  (`editor/kai_test.odin`): a still frame allocates nothing, in-project Team shows only this
  project's org while Launcher Team shows New organization / Join, invites use the clipboard icon
  button, Changes shows Up to date / New branch / expanded log Switch with no move arrow or `+`
  icons, every team method says how to fix params that do not fit, a token is shown once and
  dropped, one job at a time, and a job or the team's close leaves no workspace held.
- `projects_list_refreshes_and_publishes_linked_workspaces` and
  `the_launcher_keeps_its_tabs_below_the_bar_that_drags_the_window` (`editor/projects_test.odin`):
  Refresh icon button below bar height and a direct Publish job -> Synced.
- `removing_a_local_copy_snapshots_it_and_refuses_unsafe_folders` and
  `the_launcher_offers_pull_recovery_and_a_row_menu` (`editor/projects_test.odin`), with
  `a_workspace_behind_main_pulls_and_keeps_its_work` (`cook/kai`).
- `kai.status` with `ignored` records the files as always and lists also
  [what the workspace does not version](../../mirai-kai/references/model.md#what-is-not-versioned)
  and the line that leaves each out, as written; a list that does not read fails it with its line.
  A publish to a public repository that would add a path named like a secret fails as any refused
  publish does, with the paths in `why`; a backup it refuses waits with them in `backup_why`.
  `editor_kai_says_what_the_list_leaves_out_and_why_it_refuses`.
- In a session (`--store` of a temp folder, a server of `mirai kai serve` on 127.0.0.1):
  `kai.status`, `kai.diff`, `kai.log`, `kai.commit`, `kai.switch`, `kai.restore`, `kai.undo`,
  `kai.redo`, `kai.resolve`, `kai.bookmark`, `kai.publish`, `kai.pull`, `kai.job`, `kai.lock` and
  `kai.workspace` once each, and `capture` with `ui` of the Kai tab in
  each of its views. The rest of Kai is verified by [its
  skill](../../mirai-kai/SKILL.md#verification).
