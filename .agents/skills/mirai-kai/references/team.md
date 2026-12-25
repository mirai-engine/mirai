# The machine, the team and invites

Code: `kai/{machine,told,team}.odin`, `kai/authority`, `kai/remote/machine.odin`,
`kai/client/team.odin`.

## The machine

- Each machine has one Ed25519 device key whose seed lives in the owner-only `kai-identity` at the
  machine root (`store.machine_root`), created exclusively on first use and shared by every store
  layout. An unreadable file is preserved and refused, never replaced.
- `Machine` (`kai/remote`) keeps local copies of what the server last said (`Told`): the team
  documents, the refs of each repository and the links from local to team repositories. They let a
  machine work offline, are never synced and have no authority. `machine_team_forget` drops them
  without touching the server. `mirai kai team me` sets the person and device names.

## The team

- A team is one server document (`authority.Team`): members with roles, who left, repositories with
  their access, and the hashes of open invites and tokens. It is one document, not a record per
  member, because its rules span records under a single conditional write: at least one admin
  (`Last_Admin`), repository names unique whatever their case, an invite and its member at once.
- Names are 1..64 UTF-8 bytes without control characters; repository names must also be valid folder
  names on every system. Removing a member also removes the invites and tokens they created.
- `mirai kai team new <name> --server host:port#key [--operator hex]` creates a team with this
  device as admin. It needs the operator secret unless the server runs `--open`
  ([limits](server.md#the-server)).
- `Team_Read` returns the full document to admins. Others see only the repositories they can read,
  without invites or tokens; role `None` sees only members who share a repository; an outsider gets
  `Missing` unless a repository is public.

## Roles

| Role | Reads | Writes |
| --- | --- | --- |
| `None` | Public repos, repos listing it | Per-repo granted writes only |
| `Reader` | What branches, live sessions and proposals of team repos show, and locks | None |
| `Writer` | Team repos whole and locks | Uploads, shared branches, locks, cache, new repos |
| `Admin` | All repos, invites, tokens, audit log | Members, roles, repos, invites, tokens, force locks, protected paths, obliterate |

- The server reads a connection's role again at most every 2 s (`ROLE_SECONDS`): that bounds how
  long a removed member or a dropped token keeps access.
- **Role in a repository** (`authority.team_repo_role`, the one rule): team `Admin`; else the
  repository's own role for that member; else the team role if it reaches `min_role` and the access
  is not `Listed`; else `Reader` if `Public`; else none. An unreadable repository is `Missing` to
  team readers and `Unauthorized` to outsiders, everywhere the server answers.
- Outsiders of a public repository see only published branches and the history they reach: never
  device heads, locks, the journal or introductions to peers. Each repository has its own store on
  the server, so chunks never leak across repositories.
- **Who writes nothing in a repository gets no backup of it**, member or not: no device head is
  listed, and `Graph`, `Get`, `Missing` and `Packed` treat any chunk that nothing shown reaches as
  one the server does not hold (`kai/hub/shown.odin`). A token that reads the team gets all of it.

## Who a repository is for

Access (`Team`, `Public`, `Listed`), `--least <role>` and per-member roles (`none` excludes a team
member) are set by admins with `mirai kai team repo <team> access <repo> ...` (`kai.repo`). Writers
can list new repositories; only admins change the access of listed ones.

Making one public is refused while its shared branches reach, or ever did, a file named like a
secret (`kai/secrets.odin`). The client looks first and `--force` skips that; the server looks too,
and passes only what was [removed for good](#removed-for-good).

## Shared branches and device heads

- Each repository keeps one document (`authority.Refs`): shared branches, device heads,
  [locks](sync.md#locks), the journal of the last 256 moves and the obliterated files.
- `Branch_Move` is a compare-and-swap that needs forward ancestry (`Diverged` otherwise; there is
  no `--force`), the complete closure on the server and no blocking lock. A device adds and
  ends only its own heads.
- **A branch main takes in goes.** When a publish moves `main`, each branch whose tip the new main
  reaches and the old one did not is removed in the same write, if it is still at that tip: one
  published to meanwhile stays (`branches_taken`, `kai/hub/refs.odin`). Other machines drop theirs
  as their own main moves ([branches](model.md#branches)).
- `mirai kai branch <name>@team --remove` takes away one nobody goes on with, as any writer who may
  move it: at once when main holds it, else with `--force`. Never main, nor one published to since.
- `mirai kai branch <name>@team --protect` (an admin's) keeps the team's branch: main takes it in
  without ending it, and nobody removes it until `--unprotect`.
- **The same name here and on the team.** A name means this machine's branch when it has one, else
  the team's, and switching to it makes yours there. `<name>@team` is always the team's. Neither
  moves over commits the other lacks: `pull` merges and `publish` only goes forward. Starting a
  branch is refused when the team's of that name has commits yours lacks.
- **One head per line of work.** A device keeps a head for each line no branch holds, whatever
  workspace or clone made it, so no commit takes another line's backup away. At most
  `HEADS_DEVICE_MAX` (64) per device and repository: past them a backup is refused and says to
  publish or merge a line.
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

`@` is a commit that each snapshot writes again, so `kai wip-push` sends it as a head like any
other: no branch moves and no operation is written.

- What goes up is a copy that says so (the attachment `KWIP`). `wip-pull` looks at those of machines
  alone: it takes no branch, whatever its name, and no backup of a commit, which `pull` takes.
- With no changes `wip-push` ends what it had sent before, so nobody goes on with dropped work, and
  says how many backups of other changes stay. New Nexus code (`NXAS`) alone is a change.
- The next `wip-push`, the backup of its commit and a publish of it each end the older one
  (`heads_replaced`, `heads_settle`). `kai heads` does not call it abandoned while a workspace goes
  on with its commit.
- `kai wip-pull <person@device>` takes what that head did to its parents into `@`, uncommitted, with
  its author as a coauthor and conflicts where both edited. One `undo` gives your files back. The
  start of the machine's key, 4 hex digits or more, names it too. A commit has one `NXAS`: when both
  sides changed it apart nothing is taken (`Code_Apart`).
- It needs what the work stands on (`Stale` otherwise): `pull` brings main, and
  `pull <person@device>` the commits of that machine with the work in them. In a partial workspace
  the files it wrote come to disk, whatever the list says.

## The journal

- `mirai kai log --published [branch] [-n N]` prints the last moves of the shared branches;
  for main, also the branches that went into it.
- What is published only moves forward. To go back, `kai revert <commit>` one
  commit, or `kai restore <commit>` the files of an earlier one, and publish.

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

## Commit and publish

- **Commit** closes `@` (or splits the named paths) locally, without the server.
- **Backup.** A commit is uploaded by itself as a device head without moving `main`; there is
  no `push` command. `mirai kai commit` and `drop` wait 2 s for the connection (`--offline` skips
  it); the editor backs up from its watch thread ([editor
  team](../../mirai-editor/references/kai.md#team)).
- **Publish** checks conflicts, unpushed git plugin pins, role, secret names and ancestry BEFORE
  touching the operation log. A refusal leaves `@` as it was. On success `@` closes in one
  operation, and a move of `main` drops this device's locks on the published paths; another branch
  keeps them.
- **Public secret guard.** Publishes and backups to a public repository ask the server for its live
  visibility and refuse any unpushed commit, even one deleted later, that adds a path matching
  `SECRET_PATTERNS` (`.env`, private keys, keystores, credentials). The fix is `.kaiignore` plus
  `mirai kai undo`.
- `publish --team` or `team repo add` links a project to a team.

## Invites and joins

- Admins create single-use invites (`mirai kai team invite <team> [--role R] [--name person]`;
  writer and 72 h by default, 30 days at most). The server stores only the hash of the secret; the
  text (`kai8...`: team, secret, server address and key) is printed once.
- `mirai kai join <text>` pins the server key from the invite and redeems it sealed, which adds the
  device and deletes the invite atomically. Admins can revoke open invites.

## Tokens

- For bearers that are not members (build machines), with scopes `Read`, `Cache_Read` and
  `Cache_Write`: `mirai kai team token <team> new|remove`, 30 days by default, 366 at most, printed
  once as `kait...` and stored as a hash.
- **Read only** (`new --read-only`, the scope `read` alone): a machine in no team clones with
  `mirai kai clone <team> <repository> --token <text>` and pulls with the token in
  `MIRAI_KAI_TOKEN`. It sees no member and publishes nothing.
- CI passes `MIRAI_KAI_TOKEN` for the shared cache too ([the cache](sync.md#the-cache)). No token
  commits to a team or moves a branch.
