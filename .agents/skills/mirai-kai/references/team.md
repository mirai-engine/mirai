# The machine, the team and invites

Code: `kai/{machine,told,team}.odin`, `kai/authority`, `kai/remote/machine.odin`,
`kai/client/team.odin`.

## The machine

- Each machine has one Ed25519 device key whose seed lives in the owner-only `identity` beside the
  default store (`~/.kai/identity` or `$KAI_HOME/identity`, or `<store>/identity` for an explicit
  `--store`), created exclusively on first use. An unreadable file is preserved and refused, never
  replaced.
- `remote.Machine` caches the active account, its teams, accessible repositories, directories
  and refs. Local workspace links include the server and repository ID.

## Accounts

- **Create.** `mirai kai signup --handle ana [--name N] [--server host:port#key]` creates an
  account, with `--operator` on a closed server. Nothing else does, but `join` with `--handle`: a
  push with no account is `Unauthorized` and says to sign in. The recovery code gives the account
  back in the web app. `signup` shows it once and needs an interactive terminal, so the code never
  reaches a log. In the editor, Projects > Account shows it until the person confirms it is saved.
  In code, `machine_register` only makes the account and returns the code: keep or show it, then
  call `machine_resume`, which never makes an account.
- **Sign in.** On another device, `mirai kai login` shows a code and, when the server has a web, a
  link. Approve it with `mirai kai approve CODE`, in the browser, or in Account > Link device. The
  editor opens the link by itself, as `login` does in a terminal of a machine with a screen, but not
  over SSH or with `--web`.
- **Inspect and revoke.** `mirai kai whoami` shows the login, `mirai account me` the devices, and
  `mirai account revoke KEY` ends one in Kai and Mirai at once. Its key never joins an account
  again.
- **From the API.** `account.pair` gives `code` and `approve_url`, or `signed_in`, and `account.me`
  says when it was approved. `account.register`, `account.approve` and `account.revoke` need a local
  gesture in Projects > Account. No reply carries a recovery code.

## The team

- `mirai kai team new <handle> [name]` creates an optional team with your user as admin. It needs
  an [account](#accounts), as `kai.team` with `new` does.
- Authority v2 stores users, teams and repositories separately. The catalog indexes handles,
  devices and owner-scoped names. A team must retain at least one admin.
- A user can have multiple devices. Revoking one device leaves the user's grants in place.

## Roles

- Owners and team admins have admin rights. Explicit project grants take precedence over other
  team roles. Inherited access applies when the repository allows it. See `authority.repo_role`.
- A reader can inspect shared history. Writers may push, lock files and create device backups.
  Public readers outside the project cannot access device backups or private overlays.
- `mirai kai members add @ana --role writer` grants access directly to the project.
  `mirai kai team member <team> @ana --role writer` edits team membership.

## Who a repository is for

By default, `mirai kai push` creates a private personal project. Use `--team <team>` for team
ownership and `--public` for public source. Use `mirai kai access public`, `access private` or
`access transfer <team|personal>` on an existing link. The server checks branch and
open solution history before making a repository public. There is no override.

In the web app, **Nuevo repositorio** creates an empty repository under your account or a team
you administer. Clone it or run `mirai kai init` and `mirai kai push` in a folder of the same name.
Match the owner and visibility on the first push with `--team <team>` and `--public` as needed.

## Shared branches and device heads

- Each repository keeps one document (`authority.Refs`): shared branches, device heads,
  [locks](sync.md#locks), the journal of the last 256 moves and the obliterated files.
- `Branch_Move` is a compare-and-swap that needs forward ancestry (`Diverged` otherwise; there is
  no `--force`), the complete closure on the server and no blocking lock. A device adds and
  ends only its own heads.
- **A branch main takes in goes.** When a push moves `main`, each branch whose tip the new main
  reaches and the old one did not is removed in the same write, if it is still at that tip: one
  published to meanwhile stays (`branches_taken`, `kai/hub/refs.odin`). Other machines drop theirs
  as their own main moves ([branches](model.md#branches)).
- `mirai kai branch <name> --remote --remove` lets a writer remove a server branch once main
  contains its commits. Add `--force` to discard commits outside main. Main itself always stays.
- Admins can run `mirai kai branch <name> --remote --protect` to keep a server branch after merge
  and prevent removal. Use `--remote --unprotect` to end protection.
- `mirai kai branch` lists each name once and compares the local and server tips. A plain name
  selects the local branch first. Use `<name>@remote` for the server tip in `diff`, `merge`,
  `restore` and `switch`. Switching by bare name when only the server has it creates a local
  branch. Pull merges and push only goes forward. Starting a branch fails when the server branch
  of that name has commits yours lacks.
- **One head per line of work.** A device keeps a head for each line no branch holds, whatever
  workspace or clone made it, so no commit takes another line's backup away. At most
  `HEADS_DEVICE_MAX` (64) per device and repository: past them a backup is refused and says to
  push or merge a line.
- **A head ends only for what stands in its place**, in the write that adds the new one and by the
  commits the server holds then (`heads_ended`, `kai/hub/refs.odin`): a branch, the new head or
  another of the device reaches it, or, of those the device names as amended or split, the new head
  has a later version of each of its commits. What an undo took back or a removed workspace had
  stays.
- Commits left on a branch no workspace is on are backed up too. `kai branch <name> --remove` ends
  that backup at once and says so; what your other branches stand on and only it held gets a head
  of its own in the same write. After an `undo` the next commit sends it again. With the server
  away it says the backup may stay: `undo` and removing the branch again ends it.
- `mirai kai branch` lists other devices' heads, valid for `switch` and `pull`: the newest as
  `person@device`, the others as `person@device/<commit>`.
- A member's head never expires by age. The sweep retires it once a branch reaches it, or 30 days
  (`DEPARTED_DAYS`) after its device left the team.

## Uncommitted work

`@` is a commit that each snapshot writes again, so `kai push --wip` sends it as a head like any
other: no branch moves and no operation is written.

- What goes up is a copy that says so (the attachment `KWIP`). `pull --wip` looks at those of
  machines alone: it takes no branch, whatever its name, and no backup of a commit, which `pull`
  takes.
- With no changes `push --wip` ends what it had sent before, so nobody goes on with dropped work,
  and says how many backups of other changes stay. New Nexus code (`NXAS`) alone is a change.
- The next `push --wip`, the backup of its commit and a push of it each end the older one
  (`heads_replaced`, `heads_settle`). `kai log --backups` does not call it abandoned while a
  workspace goes on with its commit.
- `kai pull --wip <person@device>` takes what that head did to its parents into `@`, uncommitted,
  with its author as a coauthor and conflicts where both edited. One `undo` gives your files back.
  The start of the machine's key, 4 hex digits or more, names it too. A commit has one `NXAS`: when
  both sides changed it apart nothing is taken (`Code_Apart`).
- It needs what the work stands on (`Stale` otherwise): `pull` brings main, and
  `pull <person@device>` the commits of that machine with the work in them. In a partial workspace
  the files it wrote come to disk, whatever the list says.

## The journal

- `mirai kai log --pushed [branch] [-n N]` prints the last moves of the shared branches;
  for main, also the branches that went into it.
- What is published only moves forward. To go back, `kai revert <commit>` one
  commit, or `kai restore <commit>` the files of an earlier one, and push.

## Removed for good

- Admin-only, and it sweeps at once. It marks every version of a path as removed (up to
  `OBLITERATED_MAX` files) and logs it. A path still in `main` needs `--including-tip`, which first
  publishes a commit without it.

  ```text
  mirai kai team repo <team> obliterate <repo> <path> [--commit <id>] [--including-tip] \
    --confirm <repo>
  ```
- The marks are tombstones that the sweep, `--verify` and history checks accept: history is never
  rewritten. A ref to a tree that names one, or an upload of one, fails `Gone`, and no `Get` serves
  one. Members reclaim them at their next pull and checkouts skip them with a warning.
- Their chunks leave the server though an upload is under way, but for those a file that stays has
  too. Asking again sweeps again when some are left.

## The team's log

Every write of the authority that others see appends time, actor, repository and action to immutable
segments. Device heads and own locks are omitted. Admins read it with
`mirai kai team audit <team> [-n N]`.

## Commit and push

- **Commit** closes `@` (or splits the named paths) locally, without the server.
- **Backup.** A commit is uploaded by itself as a device head without moving `main`.
  `mirai kai commit` and `drop` wait 2 s for the connection, and with no server the commit goes up
  with the next one or a push; the editor backs up from its watch thread
  ([editor team](../../mirai-editor/references/kai.md#team)).
- **Push** checks conflicts, unpushed git plugin pins, role, secret names and ancestry BEFORE
  touching the operation log. A refusal leaves `@` as it was. On success `@` closes in one
  operation, and a move of `main` drops this device's locks on the published paths; another branch
  keeps them.
- **Public secret guard.** Pushes, backups and proposals to a public repository check unpushed
  history for [secret paths](../../../../docs/KAI_FORMAT.md#branch-selection-and-public-history).
  Deleting a file later leaves the original commit in history. Undo the local commit and exclude
  the file in `.kaiignore` before committing again.

## Invites and joins

- Project admins use `mirai kai members invite`. Team admins use `mirai kai team invite <team>`.
  Both accept `--role`, `--days`, `--uses` and `--label`. The server stores the code hash.
- `mirai kai join <code|url> [--server host:port#key]` redeems a project or team invitation. A
  device with no account there gives `--handle` (`kai.join` takes `handle`) to make one, which has
  no recovery code until Kai Web makes it. A link of the official host goes to the official server;
  one of any other host needs `--server`.
  Clone with `mirai kai clone <owner>/<repo> [folder]`.

## Tokens

- For bearers that are not members (build machines), with scopes `Read`, `Cache_Read` and
  `Cache_Write`: `mirai kai team token <team> new|remove`, 30 days by default, 366 at most, printed
  once as `kait...` and stored as a hash.
- **Read only** (`new --read-only`, the scope `read` alone): a machine in no team clones with
  `mirai kai clone <team>/<repository> --token <text>` and pulls with the token in
  `KAI_TOKEN`. It sees no member and publishes nothing.
- CI passes `KAI_TOKEN` for the shared cache too ([the cache](sync.md#the-cache)). No token
  commits to a team or moves a branch.
