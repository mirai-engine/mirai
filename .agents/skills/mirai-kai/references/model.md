# The model of Kai: commits, conflicts and operations

What `std/diff`, `kai` and `kai/client` keep of a project's history. Exceeding a bound returns
`Too_Large`, never truncates.

## Records

- Every Kai record is one [store](../../mirai-store/SKILL.md) object with its kind and version in
  the root meta. Hostile bytes return `Corrupt`.
- **Compatibility.** From v1.0 a newer Kai always reads the older records and store layouts. A
  signature covers a commit's bytes, so no record is ever migrated in place. The
  [format](../../../../docs/KAI_FORMAT.md) has the layouts and the contract, and golden vectors
  hold them.
- A commit's Ed25519 signature covers all preceding bytes. The server verifies it before any ref
  points to the commit; local reads skip it.
- `Commit_Id` persists across rewrites while the revision address is content-addressed; predecessors
  live in `Operation`, never in `Commit`. Coauthors are informational: the signing author is
  accountable.
- A commit carries a bounded list of [attachments](../../../../docs/KAI_FORMAT.md#records) (AI turn
  records, the code of a Nexus change, which is walked as the folder it is). Pushes upload them and
  sweeps keep them with the commit; pulls skip them unless read explicitly.

## Trees

- Folder entries are files, subfolders or conflicts, sorted by name. The folder keeps recursive
  counts, so knowing whether a tree has conflicts is one read.
- Every file entry has a `File_Id`, random as a snapshot first sees the file and kept through edits
  and renames. So `log`, `diff` and merges follow a file by identity: an edit on one side meets a
  rename on the other, and content likeness only guesses for files a snapshot saw go and come.
- Paths must be portable: relative, `/`, no `.` or `..`, no reserved names, no collisions of case or
  between file and folder. Symlinks, special files, other names and empty folders are not versioned:
  `status`, `commit`, `push` and `kai.status` say how many and why.

## Conflicts

- A conflict is a value in the tree (alternating side and base terms, Jujutsu's algebra): equal
  terms cancel, one side collapses and nested conflicts flatten, so rebases compose without blocking
  work.
- Checkouts write the driver's partial result (text markers, or ours on disagreeing asset fields)
  and record its hash. Snapshots keep the conflict while the bytes match; an edit that leaves no
  `<<<<<<< ours`, `||||||| base` or `>>>>>>> theirs` line resolves it, one that leaves some is
  recorded in the sides of the conflict, and `kai resolve <file> --mark` takes the file as it is.
  Conflicted commits can be described, rebased, split and undone; a push refuses them.

## Drivers and diff

- A `Driver` is a pure, deterministic merge and anchor relocation, tried in registration order
  before the built-in text and binary ones (`Unsupported` passes to the next). Lock checks probe it
  with a nil output, so a driver recognizes its input before merging.
- Text merges keep line endings. Binary files (NUL in the leading bytes) conflict on concurrent
  edits.
- Mirai assets merge by row id and field, preserving the hierarchy; what breaks an invariant falls
  back to a whole-file conflict as ours ([editor
  UI](../../mirai-editor/references/kai.md#conflicts), [asset
  merge](../../mirai-assets/references/cli.md#merge)).
- Structural anchors follow entities and fields through the owning driver; line anchors follow text.

## Operations and undo

- Every state transition is an `Operation` with its parents and the resulting `View` (visible heads,
  working copies, local branches). One operation = one store commit = one undo.
- Each workspace writes only its own ref, one at a time: an operation takes the repository's turn
  (`repo_enter`, a file lock in the store that ends with its process), reads the newest view, checks
  and records. So of two that take one branch at once the second is refused. Operations a program
  wrote with no turn merge on read; a workspace whose branch that gave to another hears it.
- `undo` is itself an operation that restores the prior view while keeping later commits; any new
  operation clears redo.
- **Edits are not operations of yours.** What a command recorded of the files (`Snapshot`, `Files`)
  is skipped by `undo` and `redo`, which take back or do again the last command and keep every edit
  made since, as a change of `@`: right after an edit, `undo` takes back the command before it.
  `kai restore @-` drops the edits. How a conflict was settled goes and comes back with the
  operation that made the conflict.
- It takes back only what its own workspace did, from the newest;
  what another workspace built on or rewrote since refuses it (`Depended`). `undo --to` reverts
  everything since an operation, edits too, in one undo and cannot cross a prune. Undoing a
  published commit warns and does not touch the team server.
- Leaving an empty, undescribed `@` abandons it. Rewrites rebase descendants.
- **Later versions.** A record that is here and does not read, as one a newer Kai wrote, ends
  `store_live` with an error, and then no sweep drops anything.
- **Retention.** `mirai kai clean` keeps the operations of the last 30 days
  (`OP_RETENTION`), then sweeps with the asset library as roots. Push, pull and sweep walk only what
  is new (`Span`).

## Branches

- A workspace is on one branch, main at first, or on none. The view names the working commit `@` as
  the place of its branch; the branch stands at the parent of `@`, so a commit moves it along and a
  rewrite of `@` never loses it.
- `kai branch <name>` starts one there and takes your changes along; the branch it leaves stays
  where it stood. `kai switch <branch>` goes onto one, this
  machine's or the team's, and never makes one: changes not committed stay on the branch left,
  as a commit of their own, and the command says so.
- `kai merge <branch|commit>` takes one into the current branch: that moves forward when it has
  nothing of its own, else a commit on both, named `Merge hero into main`, holds them. What was not
  committed becomes a commit of the branch first. A merge in conflict waits in `@`, already
  described, and `kai commit` ends it.
- `kai revert <commit>` takes back what one commit did, in a new one named `Revert: <its message>`;
  the later ones stay, conflicts wait as in a merge, and `kai push` shares it like any other. It
  refuses a merge: revert the commits it brought, or `restore` the files of the commit before it.
- `kai drop <commit>` takes one nobody has yet out of the log and puts the later ones on its parent.
  It refuses a merge, and one a later commit would conflict without, so no closed commit is left in
  conflict; `revert` does those. `drop`, `commit --amend` and `commit --split` refuse a commit a
  shared branch holds, as the server said last. The server keeps the backup of a dropped commit.
- **A branch main takes in goes.** Whenever `main` moves forward, by a merge, a commit or a pull, a
  branch whose tip the new main contains and the old one did not is removed, and the command says
  so; `undo` brings it back. None goes while the commit `main` moves to holds a conflict, nor later
  by itself. A branch just made at main, one with commits main lacks and one open in another folder
  stay. The [server](team.md#shared-branches-and-device-heads) does the same as main is published.
- Switching to a commit goes onto the branch that stands there, if one is free (the current one,
  then main, then by name). Elsewhere the workspace is on no branch: `status` says so, commits are
  still kept, logged and backed up, and `kai branch <name>` gives them one.
- A branch is open in at most one workspace; the refusal names its folder. A folder that is gone
  holds none. `kai branch <name> --remove` refuses main and a branch some workspace is on; the
  commits stay in the log.
- `undo` and `redo` take the branch back with the commit. They leave one that another
  workspace is on, or moved or removed since: this workspace is then on none, and the command says
  so.
- A branch left on a commit another workspace still works on gets an empty commit of its own on top
  (`branches_apart`), so that workspace is not silently put on it.
- A store from before branches opens as it is: its only workspace is on main. With several, none
  is until `kai branch main` in one of them.
- `kai branch <name> --protect` keeps a branch when main takes it in, until `--unprotect`.
- Names shared with the team: [team.md](team.md#shared-branches-and-device-heads).

## Workspaces

- Metadata and the single-process lock (`Locked`) live in `<root>/.kai`. Several workspaces of
  one repository work concurrently in separate folders.
- The working copy is always commit `@`, your changes (no staging). Snapshots hash only files whose
  stat changed. The editor names the paths it touched; if a watch overflows the snapshot walks
  everything.
- The state holds the tree the files came from. A snapshot merges the edits made since into the
  working commit and writes what differs, so a switch cut midway, or a commit another workspace
  rewrote, goes on from what is on disk. When something stands in the way the files wait: every
  command says so and works on, and `undo` or clearing it ends the wait.
- A checkout never replaces what no commit holds: a file saved since the last snapshot is recorded
  and merged first, and a link stays. It takes a file away as `*.old.kai-tmp` before it looks at it
  (`file_swap`, which a close uses too), and gives it back when no commit holds it, as
  `<name>.<hex>.saved` if the name was taken meanwhile; the next scan does so after a cut. It writes
  files, folders and state so that a power cut recovers (on Windows only the state). It clones
  matching files from sibling workspaces when the file system can. Obliterated files stay off disk
  ([removed for good](team.md#removed-for-good)).
- `workspace_detach` exports one immutable revision, with optional overlays, for an isolated task
  without touching the source workspace. Exports reuse the store's
  [read buffers](../../mirai-store/SKILL.md#invariants) and can fetch what is missing
  ([pull](sync.md#pull)).
- **A branch in a folder of its own.** `mirai kai branch <name> --in <folder>` opens a branch, new
  or not, in another folder of the same repository, without the git plugin checkouts. `--close`,
  from the project's folder, commits to the branch what is not committed there, takes out the files
  a commit holds and those Kai keeps by name, and names what stays; the branch stays too. No folder
  opens inside another workspace, and one that holds another workspace or a checkout of another
  version control does not close. A close cut midway leaves `.kai/closing`: that folder is
  used for nothing else, and the next `--close` ends it.
- **Sandboxes** (`mirai session start --sandbox`, ended by `session stop`) record the operation they
  start from and go back to it in place, copying nothing. A backup already pushed stays on the
  server. None begins with another workspace inside the project, and none ends while it would take
  back one, or a checkout, that came in since.
- **Partial workspaces** (`clone --only`, `kai only <path...> | --all | --drop-unused`) hold the
  listed paths plus `.kaiignore` and the manifest. Omitted entries stay in snapshots, commits and
  publishes as `STAT_ABSENT`: absent is never deleted. `kai clean` keeps in the store the files
  they have on disk and gives up the absent ones the server confirms it holds (`span_workspace`).

## What is not versioned

- **Structural** (`kai/ignore.odin`): `.mirai` at the root, `.kai` and `.git`/`.hg`/`.svn`/`.jj` at
  any depth, the checkouts of git plugins and operating system litter.
- **`.kaiignore`:** one versioned file at the root, in exact lowercase. Exclusions only: no `!`, no
  `**`, no `\`, no lone `*`, no `.` or `..`; up to 1024 rules and 64 KiB. It ignores ASCII case, so
  every platform leaves out the same.

  | Line | Leaves out |
  | --- | --- |
  | `name` | File or folder of that name at any depth. |
  | `folder/` | Folder of that name at any depth. |
  | `a/b`, `/a` | Root-relative path. |
  | `*` | Any character run within one path segment. |

- Name in it the bulk exports that can be extracted again, never art a person made. A pull without
  them is complete for play and editing; only a reimport needs them.
- A bad file halts snapshots with the line at fault (`Error.Ignore`), so unintended files never
  enter history. `mirai new` and `kai init` write a default with secret patterns and tool folders.
- A file that comes to be ignored leaves the tree (`D`) and stays on disk. Checkouts respect the
  rules of source and target (all sides of a conflicted `.kaiignore`), never overwrite or delete an
  ignored file, and refuse with `Error.Blocked` before recording anything if a target file collides
  with a link or a folder that holds what no commit does. `mirai kai status --ignored` lists paths
  and rules, and what cannot be versioned.

## Surfaces

`kai` (local repository), `kai/remote` (server calls without a workspace) and `kai/client`
(workspace operations) are shared by `kai/cli`, the [editor](../../mirai-editor/references/kai.md)
and the `kai.*` methods; `cook/kai` forwards the client with Mirai's `Host`. Server calls open, run
and close a connection on demand (no daemon). A failure leaves cause and fix in `t.why`.

## The standalone kai

- `mirai build kai` makes `bin/mirai-kai`, the program `kai`: every verb below and
  [`serve`](server.md) over any folder, with no engine, project or manifest. `kai/cli` is the one
  command line; `mirai kai` gives it Mirai's `Host`, cache policy and server (`cli.Setup`).
- `-define:KAI_PROGRAM=kai` sets what the messages call it (`kai.PROGRAM`) and the names of its
  variables: `KAI_SERVER`, `KAI_TOKEN`, `KAI_S3_*` where Mirai's are `MIRAI_KAI_SERVER`,
  `MIRAI_KAI_TOKEN`, `MIRAI_S3_*`.
- It shares the [store of the machine](../../mirai-store/SKILL.md#invariants) with Mirai, so both
  are one device with one login. Its `clean` expires no cache, since they are Mirai's.
- With no `Host`, files merge as text or whole, a repository takes its folder's name, and `resolve`
  takes a side of a file.

## Verbs

Use `mirai kai` for the CLI forms and `mirai rpc describe kai` for the editor schemas.
The CLI supports personal projects, optional teams, private overlays and proposals.

- `signup --handle` creates an account, `login` and `approve` [link a
  device](team.md#accounts) and `whoami` shows the account. `push` creates a private personal
  project by default. Use `--team <team>` or `--public` on the first push to change these defaults.
- `access` manages visibility and transfers. `members` manages project grants and invitations.
- `status` shows the branch, the commits (`A`/`M`/`D`/`R`/`C`), where the project is against the
  team's branch and what undo and redo would do; it snapshots, `--ignored` does not.
- `diff` compares text by line and assets by field. `log <path>` lists the commits that touched a
  file or folder, under the names it had. `log --ops` lists operations and `log --pushed` the
  [journal](team.md#the-journal) of the shared branches.
- `log --backups` lists device backups. `clean --remote <id|all>` retires them.
  `artifacts` manages [builds of a commit](server.md#builds-by-commit).
  `team stats <team>` shows the last sweep of a team's stores.
- `push --wip` backs up the uncommitted `@` as a [device head](team.md#uncommitted-work).
  `pull --wip [device]` merges work from another machine.
- `watch [--once]` prints what moves in the project's [team](sync.md#watch-and-notes), or only the
  first change.
- Use `--json` for structured output where indicated. `watch --json` prints one line per event.
- `commit` closes `@` (or the given files) and backs it up as a device head; `--offline` skips
  the backup. `--amend` adds your changes to the last commit instead, and `-m` describes it again;
  `--amend <commit> -m <text>` only describes an older one (`describe` of `kai.commit`).
- `branch` lists branches, starts one, opens one in [another folder](#workspaces) and removes one
  ([branches](#branches)).
- `switch` goes onto a branch or a commit; `merge` takes one into the branch; `restore` copies files
  into `@`.
- `push` commits, uploads and moves the shared branch of the one the workspace is on; `pull`
  brings the shared commits into `@`; `clone` starts from a repository in a new folder.
- `kai.job` polls transfers and `kai.cancel` stops them.

## States

| State | Refused | Guidance |
| --- | --- | --- |
| No workspace | All except `init` | `mirai kai init` |
| Different store | All | Pass matching `--store` |
| Unlinked workspace | `pull`, `lock` | `mirai kai push` |
| Clean on main | `commit` | Edit a file or add a description |
| Behind main | `push` (`Stale`) | `mirai kai pull` then push (or `--retry`) |
| Open conflict | `push` | `mirai kai resolve` then push |
| Reader role | `lock`, `push` (`Unauthorized`) | Ask an admin for writer role |
| Server unreachable | `lock`, `push` (`Unreachable`) | Local work and cached `pull` go on |
