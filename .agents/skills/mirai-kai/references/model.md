# The model of Kai: changes, conflicts and operations

What `std/diff`, `kai` and `cook/kai` keep of a project's history, and why each rule exists. The
bounds of every record are constants of `kai/types.odin`; past one is `Too_Large`, never a cut.

## Records

- Every Kai object is one object of the [store](../../mirai-store/SKILL.md): its kind and
  version in the meta of its root, then a `#packed` little-endian head, count-prefixed flat arrays
  and a string pool. A stored struct has no pointers and its reserved bytes are zero, so one
  content has one address and a record can be copied in blocks. The kinds (`Object_Kind`) are a
  project's history (`Folder`, `Conflict`, `Change`, `Mount`), a repository's log (`View`,
  `Operation`),
  a workspace's `Stat_Index`, and what a machine keeps for itself (`Note`, the texts of its
  profile; `Told`, what a server said last: [machine](org.md#the-machine)).
- What a decode reads is checked in full. Hostile bytes are `Corrupt`; a record of another
  version is refused and never migrated: an incompatible change updates all its consumers in the
  same task.
- A change's signature covers every byte before it. The server verifies it (`change_verify`,
  through `history_lacking`) before a ref names the change, so a change nobody signed never
  stands on a server; a local read never verifies it.
- A change keeps its `Change_Id` across rewrites; its revision is the address of its object. The
  operation that rewrote it records the predecessor, never the change, so a revision is
  content-addressed and never depends on the history of rewrites.
- A change is signed by its author's device key. Who else made it goes in its coauthors; the
  author is accountable, coauthors only record.
- A change carries a short, bounded list of attachments: objects of the store its writer
  names with a type that writer owns (the editor attaches the record of an agent's turn). Kai
  never reads them: a push sends them with the change, a server keeps them as it keeps the
  change's tree, and a sweep keeps them while the change stands. A pull brings the change without
  them (`fetch_files` reads a tree). The list is ascending and without repeats, so one change has
  one form; any other list is `Corrupt`.

## Trees

- An entry of a folder is a file, a folder, a conflict or a mount (see [mounts](#mounts)).
- A file is an object of its bytes, cut on content by the store, so an edited file shares every
  chunk the edit did not touch. A folder is an object whose entries are sorted by name; its meta
  carries the files, bytes and conflicts under it. The same files give the same tree, two trees
  that differ in one file share every folder off its path, and whether a tree has a conflict is
  one read of its root.
- A path must be valid on every system: relative, with `/`, no `.` or `..`, no reserved name,
  and two paths that differ only in case, or a file and a folder of one name, are refused at
  snapshot by `tree_build`, which compares the sorted names of each folder. Links and special
  files are never tracked.
- Tree diff and merge compare folder addresses first and read only folders that differ, so their
  cost follows what changed and not the size of the project.
- Wherever Kai assumes an order of paths (a diff, the stat index and its merge, a list a binary
  search reads, the files `tree_build` takes) it is the order of their bytes. A folder's walk
  gives `a/x` before `a-b`, so `tree_diff` sorts what it found; a path still comes before every
  path under it, which a checkout needs to remove a file before writing the folder of its name.

## Mounts

- A mount (`kai/mount.odin`, `Mount_Pin`) is a whole repository of the same org at one revision
  of it, at a path of the project, or one file of it (`MOUNT_FILE`). The tree holds its record;
  `tree_files` and `tree_diff` list it as one entry of kind `Mount`, and a checkout writes the
  files of what it pins (`mount_expand`). The mounted repository has the org's id on every
  machine and lives in the parent workspace's store; the parent's workspace keeps its working
  change, so it has no folder or state of its own.
- What the parent's `.kaiignore` says does not reach into a mount: the mounted folder's own
  `.kaiignore` does. A snapshot sends an edit under a mount to the mounted repository's working
  change on the pin, and the parent's tree pins that change; a commit and a publish close it
  first (`workspace_mounts_close`). Status lists the mount's path as one change.
- A merge takes a pin whole: the one side that moved it, the descendant when both did, and a
  conflict on the entry when they diverged (`pins_merge`).
- A mount whose repository this device does not read, or whose files did not come, is absent:
  its index row is `STAT_ABSENT`, nothing is written at its path and every snapshot keeps the
  entry as it is. A pull that brings what it pins writes it (`workspace_hydrate`).
- `mirai kai mount add <path> <repository> [bookmark|person@device]` mounts main (or what it
  names) at a path that holds nothing; `mount remove <path>` takes it out with its files; `mount
  list` names each with what it pins (`kai.mount`). A publish sends each mounted repository and
  moves its bookmark of the same name before the project's: two moves, not one atomic step, so a
  publish cut between them leaves the mounted repository ahead and the next one finds it there.
  A pull and a switch bring what the mounts pin of every repository this device reads. A lock of
  a path under a mount is the mounted repository's.
- A private part of a project is a mount of a repository the project's own repository owns
  (`owner_repo`): `mirai kai private <path> [--role R] [--members m1,m2]` (`cook/kai`
  `private`) makes the file or folder at path a `Listed` repository for the org's members of
  role R and up (admins alone without it), the members named (as writers) and whoever runs it,
  and mounts it in place (`workspace_mount_new`; a file is a `MOUNT_FILE` mount). A path a line
  of `.kaiignore` leaves out is taken from disk, and a line that names that path alone from the
  root leaves the list; one that names it at any depth stays, as a mount precedes the list. Who
  reads the project and not the part pulls it absent; a member listed edits it and publishes both
  in one command. `mirai kai public <path>` puts its files back in the project
  (`workspace_mount_inline`), refused while a line of `.kaiignore` would leave them unversioned;
  the repository stays, as older changes pin it.
- Tests: `a_mount_is_the_files_of_what_it_pins_and_its_edits_go_to_its_repository` in `kai`,
  `mount_pins_reproduce_history_and_hide_unreadable_repo` and
  `a_private_file_in_a_public_repo_is_invisible_to_outsiders_and_reproducible_at_old_revisions`
  in `cook/kai`.

## Conflicts

- A conflict is a value, never a state that blocks work. Its terms alternate side, base, side,
  ..., side, as Jujutsu keeps them. A base equal to a side cancels with it on write, a conflict
  that comes down to one side is that side, and a conflict inside the terms of a merge is
  flattened into them: the stored terms are always simplified, so one conflict has one address,
  and rebasing composes conflicts without losing one.
- A tree merges folder by folder: equal subtrees are not read, an absent folder is an empty one,
  a folder left empty is absent. A file with more than one distinct side goes to the
  [drivers](#drivers-and-diff); one none resolves becomes a conflict entry.
- A checkout writes the driver's partial result at the path (text with markers, an asset with
  ours where the sides disagree) and records the address it wrote. While the file still holds
  those bytes a snapshot keeps the conflict; any edit, by a person, the editor's per-field
  picker or an agent, resolves it. Nothing asks to resolve before working, so a merge never
  stops an agent.
- A change with a conflict can be described, rebased, split, published and undone like any
  other.

## Drivers and diff

- A driver merges the sides of one file and moves an anchor from one version of it to another. It
  is a pure, deterministic procedure of its inputs, so the same terms give the same bytes on
  every machine. The drivers given are asked in order, then the built-in text and binary ones; a
  driver that does not know the file says `Unsupported`, and no driver reads a file past
  `DRIVER_BYTES_MAX`.
- Text merges by lines with `std/diff`: a histogram diff over lines interned to ids in one table
  sized to the inputs, whose memory is linear in the lines. A range whose lines repeat too often
  to anchor becomes one replace hunk, so a hostile file costs a bounded search. The three-way
  merge keeps bytes and line breaks as they are. Binary files (a NUL in the first bytes) conflict
  when both sides changed them.
- Mirai assets merge in `cook/kai` through `asset.scene_merge`: a document by row id and field by
  field, a scene keeping its hierarchy valid, and what both sides changed apart a conflict whose
  partial result keeps ours; a result that breaks the rules of its kind where ours kept them
  conflicts whole as ours. `Error` is a failure to merge (memory): its file conflicts too and
  materializes as ours, never stopping the rest of the tree. Resolving a conflicted asset by field
  is `cook/kai/conflicts.odin`, shown in the
  [editor](../../mirai-editor/references/kai.md#conflicts); the merge rules of the asset are
  [asset merge](../../mirai-assets/references/cli.md#merge).
- An anchor is a file, lines or a structural key (an entity and a table or field).
  Lines follow the file's diff; a structural anchor follows the first driver that knows the file
  and stays while its entity does.
- A new driver is a `Driver` registered in `cook/kai` (or the project that owns the format). It
  needs hostile-input tests.

## Operations and undo

- Every change to what a repository shows is an operation: it points to its parent operations, to
  the view after it and to the changes it rewrote. One operation is one batch of the store made
  visible by one commit, so a cut midway leaves the repository as it was, and one undo takes the
  whole operation back.
- A view is the visible heads (no visible change descends from another), each workspace's working
  copy and the bookmarks; a bookmark two operations moved apart holds the terms of a conflict,
  with the same algebra as files.
- Each workspace writes only its own ref, in `kai-local-<repo>`, which nothing sends: its
  operation heads, stat index and private state are local. Operations two workspaces wrote apart
  are merged by the next one that reads both (`op_heads_merge`): each view merged against their
  common operation, so working in two folders of one repository needs no coordination.
- Undo is an operation. The view it writes takes back what the undone one did and keeps what came
  after, so an undo can be undone, and undoing is never the undo of the editor's document.
- Undo and redo walk the log to any depth. Each undo takes back the newest operation no undo took
  back yet (`op_undo_target`), so N undos go N operations back; a redo takes back the newest
  undo that stands (`op_redo_target`), so it is itself an undo of an undo and the stored kinds
  need no other. Any other operation after an undo leaves nothing to redo (`Missing`). `cook/kai`
  `undo` and `redo` take the steps (fewer when the log ends first), write the files that differ
  and say what the last step did; `undo` with `to` takes back every operation since the one
  `op_find` names by a prefix of its address, each as an undo of its own would, in one undo
  (`op_undo_to`): one redo does them all again, the log marks each as undone, and it does not
  cross a prune (`Pruned`). An undo that
  takes from the view a change a shared bookmark of the org names says so (`Undone.published`):
  the org keeps it and a pull brings it again. `undo_walks_back_and_redo_walks_forward`.
- The log is readable: `op_log` gives the operations a repository stands on, newest first, each
  with its address, time, kind and description (`mirai kai log --ops`, `kai.log` with `ops`,
  where an undo names what it took back).
- A working change left with no edit and no description when the working copy moves off it
  leaves the view (`working_abandon`): a log shows no empty change nobody described.
  `a_working_change_left_empty_goes_from_the_view`.
- A rewrite (describe, rebase, restore, split) moves every descendant onto the new revision and
  rebases its tree; a bookmark on an abandoned change moves to its first parent. A split by whole
  files keeps the first half's id and its description and puts the rest in a new change on it that
  takes the working copy, whose files do not change.
- The graph index is derived: dense arrays extended as changes become visible, a topological order
  by construction, generations to stop a walk, and merge bases found from both sides.
- A shared bookmark is not an operation of a repository: it is in the repository's refs document
  on the org's server ([bookmarks and heads](org.md#shared-bookmarks-and-device-heads)), moved
  for the whole org.
- Retention: a prune is an operation whose parents are the one it follows and every operation a
  workspace's ref names. The log keeps what the workspaces' refs name and the operations not older
  than the newest prune's time less `OP_RETENTION` (30 days); undo does not cross a prune. The
  store's sweep follows refs and not the links inside Kai records, so whoever sweeps names as live
  what `store_live` names: the operations kept and their views, and everything any other ref
  reaches, walked by the kind of the object it names (`walk_children`, `kai/reach.odin`): the
  closures of the changes the views name, and the history of the revisions each `Told` record
  names (what a server said last of a repository's bookmarks and heads). That walker is the one
  place that says what a Kai object names, so a new kind is added there once. On a machine `mirai
  kai workspace prune` and `kai.workspace` with `prune` run `cook/kai`'s `prune`, which also names
  what the asset library holds; a server sweeps its own stores
  ([sweep](server.md#sweep-and-retention)).
- `Span` (`kai/reach.odin`) is the other walk: what some revisions reach that others do not,
  each object once per kind it is named as, by what it is (changes, folders and conflicts, files
  and attachments, and the changes and folders that are not here): bytes walked as a file are
  still read where an entry names them as a record
  (`an_address_named_as_two_kinds_is_walked_as_each`). A push, a pull, a server's check of a ref
  (`history_lacking`) and its sweep walk with it, so their cost follows what is new and not the size
  of the history.

## Workspaces

- A workspace is a folder whose files are the working copy of one change. What it keeps lives in
  `<root>/.mirai/kai` (its state and a lock one process holds while it works there: `Locked` for a
  second process) and never in the tree. Several workspaces of one repository are normal: a second
  agent works in its own folder.
- The working copy is a change (`@`): there is nothing to stage. A snapshot records the files as
  they are; the stat index (size, time, inode and address per file) says which changed, so only
  those are read, hashed and put, in parallel, and one commit writes the operation. A file
  modified within `SETTLED_NANOSECONDS` of being read is racy and hashed again, because a second
  edit in the same tick of the file system's clock would not show.
- An editor pushes the paths it changed (`workspace_touched`), so a snapshot stats only those and
  never scans the folder; a watch that overflows makes the next snapshot read it whole
  (`Touch_Mode.Full_Scan`, which no later report undoes until that snapshot).
- A switch (checkout) writes only the files that differ, and records its target first: removals
  and conflicts in order, then the folders of the files, then the files at once on the jobs of the
  workspace's worker or, from `PARALLEL_MIN` files, of a system of its own (`files_parallel`, as
  a snapshot hashes). A file goes in place where nothing is and through a temporary file and a
  rename over what is there, and its row comes from one listing of its folder. Recording the
  target first means one cut midway is finished by the next status or snapshot
  (`a_switch_cut_midway_recovers_on_status`); the conflicts it writes become the state's only
  once the state is saved, so one cut leaves the state in memory as on disk. A file a sibling
  workspace's saved stat index says it holds, settled and still of the row's size, time and
  inode, is cloned without reading it
  where the volume can (APFS `clonefile`, `FICLONE`) and copied where it cannot; any other comes
  from the store. A snapshot takes its new index into memory only once it is saved. A file the
  server removed for good (`Workspace.obliterated`) is left off the disk and listed in
  `Workspace.left` ([removed for good](org.md#removed-for-good)).
- What a workspace leaves out of its snapshots is [what is not versioned](#what-is-not-versioned):
  rules in code and the project's list, asked of each entry in one place (`folder_scan`).
- A sibling workspace (`vcs.workspace_add`, `cook/kai` `project_workspace_add`, `mirai kai
  workspace add <folder> [--project P]`) is another folder of the repository of a project, which an
  editor may hold: it reads that workspace's state without its lock, starts a new change on the
  parent of its working copy and clones its files (`Workspace_Options.sibling`). The checkouts of
  the plugins from git are not made there. `workspace_forget` (`project_workspace_remove`, `mirai
  kai workspace remove <folder>`) takes one out after a snapshot: its working change stays a
  visible change when it holds an edit or a description, its state leaves the folder and its files
  stay; the last workspace of a repository is refused, and the next prune drops the forgotten
  workspace's ref (`repo_prune`). `a_workspace_added_beside_another_is_forgotten_and_pruned`.
- A sandbox (`cook/kai` `sandbox_enter`/`sandbox_leave`, `mirai kai sandbox start|reset|stop
  [--project P]`) is a working copy an agent changes at will that goes back in place: start
  snapshots and records the operation it stands on in `.mirai/kai/sandbox`; reset and stop give
  the workspace that operation's view (`vcs.workspace_reset`, one `Restore` operation an undo takes
  back; only the sandbox uses it) and write the files that differ, nothing copied; stop also removes
  the file. The other workspaces keep their working copies, and a commit the sandbox backed up stays
  this device's head on the server. Refused in a sandbox already, outside one and while another
  process holds the workspace. `a_sandbox_takes_the_project_back_where_it_began`.
- A partial workspace writes only the files of the paths of its list (`Workspace_State.only`,
  state v2; `kai.only_holds`: a file at or under one, and `.kaiignore` always; `cook/kai` adds the
  manifest). The rest is absent: a checkout leaves its row `STAT_ABSENT` with the entry's address
  and writes nothing, every snapshot, commit and publish keeps the entry as it is, and a file put
  at an absent path is found as any. A mount outside the list is absent as an unreadable one.
  Only the files of the list come from the server (`fetch_files` and `files_lacking` with `only`,
  `kai.span_paths`). `mirai kai pull <org> <repository> [folder] --only a,b` starts one;
  `mirai kai workspace only <path...>` makes the list and writes what it takes in, `--all` takes
  every file, `--drop-unused` takes off the disk what the list leaves out and nobody changed,
  and the files of each mount it leaves out
  (`workspace_only`, `workspace_drop_unused`, `cook/kai` `only_set`, `only_drop`).
  `sparse_pull_fetches_only_selected_paths_and_commits_preserve_absent_files`.

## What is not versioned

- **Structural rules** are code (`kai/ignore.odin`, `ignore_entry`) and hold for every workspace,
  whatever its list says: `.mirai` at the root (what the engine makes on each machine, with
  Kai's own state), a `.git`, `.hg`, `.svn` or `.jj` at any depth, the checkouts its owner names
  (`Workspace_Options.checkouts`: for a project, `plugins/<name>` of each plugin from git its
  manifest lists in `sources`, read by `cook/kai` `checkouts_read` when the workspace opens and
  after a clone writes its files) and operating-system litter (`.DS_Store`, `Thumbs.db`,
  `desktop.ini`). `vcs.structural(path)` is the one answer to "is this the project's own?" that
  the editor's watch and a session copy ask.
- **The list** is one file, the root entry spelled `.kaiignore` byte for byte on every system,
  versioned as any file and never left out itself. A root entry that differs from it in case
  alone (`.KAIIGNORE`) is refused with `Error.Ignore` rather than read on one system and missed on
  another; a tree's list is its entry of that exact name (`ignore_entry`, `ignore_read`,
  `ignore_of_tree`). It only excludes: no line takes a path back in, there is no list per
  folder, per machine or per person, and no other file decides what is versioned. `mirai new`,
  `mirai kai init` and the tab's Enable Kai write `IGNORE_DEFAULT` when the project has none
  (`cook/kai` `ignore_default`: every name `SECRET_PATTERNS` lists, the folders of editors and of
  package tools); a pull into a new folder writes none, as main brings its own.
  `a_list_spelled_in_another_case_is_refused`.
- **Grammar.** One pattern a line; spaces at its ends, blank lines, lines that begin with `#` and
  a byte order mark before the first line say nothing. ASCII letters match in either case on every
  system, so every machine versions the same files.

  | Line | Leaves out |
  | --- | --- |
  | `name` | A file or a folder of that name at any depth, with what the folder holds. |
  | `folder/` | The same, a folder alone. |
  | `a/b`, `/a` | A path from the root: a line with a slash before its end. |
  | `*` | Any run of characters within one name, none included; it never crosses a slash. |

  Refused, each by its line: a line that begins with `!`, a `**`, a backslash, an empty name,
  `.` or `..` between slashes, bytes that are not text, a line of more than `PATH_MAX` bytes and
  a pattern of `*` alone (it would leave out every file). Refused as a whole list: more than
  `IGNORE_RULES_MAX` (1024) patterns, more than `IGNORE_BYTES_MAX` (64 KiB), a list that is no
  file or does not read, a misspelled name. Such a list stops the snapshot (`Error.Ignore`), so
  nothing it meant to leave out goes in. `vcs.workspace_why` is the one text of an error of a
  workspace: of `Error.Ignore` the line and what it holds, or what is wrong with the whole list
  (`ignore_said`); every verb of `mirai kai`, the tab, its jobs and backups and the `kai.*`
  methods say it, and between frames the editor says a refused snapshot once, until one goes
  through. The bounds hold for what a snapshot takes; a tree's list, which a conflict may make
  of several sides, is read whole.
  `a_list_matches_names_paths_folders_and_stars`, `hostile_lists_are_refused_by_line`.
- **Ignored means out of the tree.** A path a line comes to name leaves the working change at
  the next snapshot, shown as `D`, and stays on disk; a line taken out brings its files back in.
  A snapshot of reported paths reads the folder whole when the list itself changed. Ignored is
  not absent: nothing in the tree or the stat index stands for an ignored path.
  `an_ignored_path_leaves_the_tree_and_stays_on_disk`.
- **A checkout never writes nor removes an ignored path.** A switch, a pull, an undo, a redo and
  a restore ask the lists of both trees they go between, each whole and apart (`checkout_plan`,
  `ignore_of_tree`): what either leaves out is this machine's file, so standing on an older
  change that versioned `.env` does not overwrite the one here, and taking a change that ignores
  it does not delete it. A list in conflict gives the lines of every side. The stat index drops
  the row of a path it leaves so, and a snapshot of reported paths asks the list of each row too,
  so nothing left out comes back into a change. A sandbox's reset and stop leave ignored paths as
  they are for the same reason. `a_checkout_over_an_ignored_path_leaves_the_file_untouched`,
  `every_checkout_route_keeps_what_a_list_leaves_out`,
  `a_list_in_conflict_keeps_what_any_side_leaves_out`, `a_checkout_asks_each_list_whole`.
- **A checkout never removes a folder that holds what is not versioned.** Where the target puts
  a file and the disk has a folder that a list leaves out, or that holds an ignored path or
  another version control's folder (litter aside), the checkout refuses with `Error.Blocked`
  before it writes or removes anything (`checkout_blocked`); its target stays saved, so every
  snapshot says the same until that folder is moved away, and the next one finishes it.
  `a_checkout_never_removes_a_folder_that_holds_what_is_not_versioned`.
- `mirai kai status --ignored` (`vcs.workspace_ignored`) lists instead what the walk leaves out,
  sorted by path, a folder once, with the line of the list as written or the structural rule
  that leaves each out; it records nothing. `kai.status` with `ignored` records the files as it
  always does and lists them too.

## Surfaces

- `kai` has the procedures of a repository and its workspaces with no server; `kai/remote` those
  that ask a server and need no workspace (the machine's orgs, members, invites, refs, push and
  pull of a history); `cook/kai` those that need a workspace (opening one over a project,
  the log and what a change did, snapshots with authors, commit, amend and split, switch,
  restore, undo and redo, conflicts, backup, publish, pull, locks, pulling a repository into a
  folder). `mirai kai`, the editor and the `kai.*` methods call those alike, so a verb means the
  same in the three; a procedure that one of them needs and the other does not have moves into
  one of them.
- Nothing of Kai runs between two calls: a call that needs the server opens a connection, asks and
  closes it. A failure fills `t.why` with what failed and how to fix it, and that text is the one
  a person or an agent reads.
- The forms of each command are `mirai kai` without arguments; the tab and what the editor pushes
  are in the [editor](../../mirai-editor/references/kai.md).
- A command prints what it did, and one that fails prints only why and what to do, and exits 1.

## Verbs

A verb of `mirai kai` and the `kai.*` method of the same name run the same procedure; the tab's
buttons ask for the methods.

| Verb | What it does | Method |
| --- | --- | --- |
| `init` | Makes the workspace of a project's files in the machine's store. | `kai.init` |
| `status [--ignored]` | Snapshots; lists the changed files (`A`, `M`, `D`, `R` with where it came from, `C` in conflict), where the copy is against main and what an undo and a redo would take. Never "no changes" with a conflict open. `--ignored` lists instead [what is not versioned](#what-is-not-versioned) and the rule that leaves each out. | `kai.status` |
| `diff` | What a change did (`@` by default), a text by its lines and an asset by the fields its driver tells apart; `--stat` only names. | `kai.diff` |
| `log` | The changes, newest first, with id, author, local time, description and the shape of the graph; `--ops` the operations instead, `--moves` the moves of the shared bookmarks. | `kai.log` |
| `commit` | Closes the working change with its description and backs it up; with paths only those files. `--amend` describes a change again; `--split` splits one by whole files. | `kai.commit` |
| `switch` | Stands the working copy on a new change over the one named; over several, their merge. | `kai.switch` |
| `restore` | Writes the files of a change into the working copy, whole or by path; a path that names no file of either change is refused. | `kai.restore` |
| `undo`, `redo` | Take back the newest operations, or every one since an operation in one undo (`--to`), and do them again. | `kai.undo`, `kai.redo` |
| `resolve` | With nothing, or a file alone, lists what is in conflict and the fields of an asset's, and changes nothing; a file with one way takes a side, takes theirs for the fields named, or marks it resolved as edited by hand. One procedure (`cook/kai` `resolve`) for both surfaces. | `kai.resolve` |
| `bookmark` | Lists the workspace's bookmarks, the org's shared ones and each machine's backed-up head; sets or deletes a local one. | `kai.bookmark` |
| `sandbox` | A working copy that goes back in place ([workspaces](#workspaces)). | none: `mirai session start --sandbox` |
| `workspace` | Adds or removes a sibling folder; `only` sets the paths a partial workspace writes; `prune` drops old operations and sweeps the store. | `kai.workspace` (prune) |
| `publish` | Commits, uploads and moves a shared bookmark (main); `--org` puts a project in an org first; `--revert <change>` takes the bookmark back to a place of its journal in a new change. | `kai.publish` |
| `pull` | Brings what the org shares and takes it into the working copy; with an org and a repository, makes a folder a workspace of it. | `kai.pull` |
| `lock` | Lists the locks; takes one per path, or releases with `--release`. | `kai.lock` |
| `mount` | Lists the mounts; `add` mounts a repository of the org at a path, `remove` takes one out ([mounts](#mounts)). | `kai.mount` |
| `private`, `public` | Makes a file or folder a private part of the project, listed for whom it names, or takes it back ([mounts](#mounts)). | none |
| `join` | Redeems an invite: this device becomes a member of the org. | `kai.join` |
| `org` | The machine's name (`me`), orgs, members, repositories, invites, tokens and the web view's link. | `kai.org`, `kai.invite`, `kai.token` |
| `serve` | Runs an org server ([server](server.md)). | none |

`kai.job` reads the transfer that runs (a publish, a pull, a switch, a restore or a mount that
brings files) and `kai.cancel` stops it; a command in a terminal draws its progress and stops with
Ctrl+C.

## States

What a verb does depends on where the project is, and a verb that cannot act says why and what
does, leaving the project as it was (`each_verb_acts_or_says_why_in_each_state`):

| State | What refuses | What it says to do |
| --- | --- | --- |
| No workspace in the folder | every verb but `init` | `mirai kai init` |
| A workspace of another store | every verb | the `--store` it was made with |
| In no org | `pull`, `lock`, `publish` without `--org` | `mirai kai publish --org <org>` |
| Main, nothing changed | `commit` | change a file or describe it |
| Behind main | `publish` (`Stale`) | `mirai kai pull`, then publish again |
| A file in conflict | `publish` | `mirai kai resolve`, then publish again |
| A reader | `lock`, `publish` (`Unauthorized`) | an admin makes the device a writer |
| The server does not answer | `lock`, `publish` (`Unreachable`) | wait for it; `commit`, `undo`, `switch` and a `pull` of what an earlier one brought go on |

`status`, `diff`, `log`, `commit` (with something to close), `switch`, `restore`, `undo`, `redo`
and `resolve` act in every state of an open workspace, an `undo --to` where a verb began
takes back what it did, and one `redo` does it again.
