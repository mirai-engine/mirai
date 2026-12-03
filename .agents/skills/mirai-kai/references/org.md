# The machine, the org and invites

Who a machine is, what an org records and how a machine joins one (`kai/team.odin`,
`kai/org.odin`), and why each rule exists. The bounds are constants of those files; past one is
`Too_Large` or `Invalid_Argument`, never a cut.

## The machine

- A machine is one Ed25519 device key: its seed is `kai-identity`, an owner-only file at the root of
  the store, made the first time a team opens (`machine_identity`). A file that is there and does
  not read is kept and refused, never replaced, so a permission problem never makes a new device
  (`an_unreadable_device_secret_is_kept`). It is made exclusively, so of two processes that open a
  new store at once one writes it and both read it (`a_machine_key_made_twice_at_once_is_one`).
- There is no user key, recovery key or account. A person is a name the devices of that person
  share in each org; losing a machine is removing its key from the org and inviting the new one.
- The machine keeps for itself, under `kai-machine` refs that no peer is served: its profile (the
  person's and the machine's names, `team_profile_set`, which every org it makes or joins lists),
  the org repository each local repository is a workspace of (`team_link`) and the addresses each
  peer was last reached at. Open invites are `kai-invite` refs.
- `Team` is the open state the CLI, the editor and a server share; a failing procedure fills
  `t.why` with what failed and how to fix it. On a server `t.tenants` gives each org its own store
  ([server](server.md#the-server)).

## The org record

- An org is one `Org` record: its id, name, version, the address of the version before (`prev`),
  the signer, members sorted by key and repositories sorted by id. A member is a device key, a
  role, the person's and the device's names and an optional address (`host:port` where every
  member reaches it: a server's). A repository is an id, a name and whether it is public. A name
  is 1 to 64 bytes of UTF-8 without control characters (`name_valid`); a repository's is also a
  folder's on every system, where a pull puts it: no separator, colon or wildcard, not `.` or
  `..`, no dot or space last and no Windows device name (`repo_name_valid`).
- Each version names `prev` and is signed by an admin of the version before, or by one of its
  writers when it only adds repositories (the name, the members and the repositories there keep
  as they were); the first is signed by an admin it lists (`org_signs`). An admin edits a copy of
  the newest and writes the next version (`team_org_edit`, `team_member_set`, `team_member_remove`,
  which keeps at least one admin, `team_repo_set`).
- A peer takes a record (`org_accept`) only once every version from it back to one it holds, or
  to the first, is in its store and each follows the one before: a forged or stale record never
  stands, and a removed admin cannot sign a version past its removal because the version that
  removed it is in every chain after. At most `ORG_CHAIN_MAX` versions lie past the one held.
  Once a machine holds the org, a chain that reaches the first version without one it holds is
  refused, and a fork from an older version stands only while each of its signers may still sign
  by the version held now: a stranger's own first version and a removed admin's fork take nothing.
- Two admins that sign the same version apart are settled alike everywhere: the higher version
  wins, then the lower address. Every version stays in the store (`store_live` keeps them), since
  a peer walks back through them.
- Why one record and no log: membership is small, changes rarely and is read whole by every peer
  at every connection; a record that names its predecessor gives the same tamper evidence as a
  signed log with one read and no fold.

## Roles

| Role | Reads | Signs |
| --- | --- | --- |
| `Reader` | every repository of the org | nothing |
| `Node` | every repository; keeps them whole and the derived data writers publish | nothing |
| `Writer` | every repository | shared bookmarks, derived data, versions that change only repositories |
| `Admin` | every repository | any version: members, roles, repositories; invites |

- Shared bookmarks and derived data are judged by the org record the peer holds now: a record a
  writer signed and a peer has not taken yet is refused once the writer lost the right.
- A public repository shows its shared bookmarks and their history to anyone on a server's web
  view; members read every repository either way.

## Shared bookmarks

- The shared bookmarks of a repository are one `Repo_Refs` record: org, repository, `seq`, the
  record before, the signer and its bookmarks sorted by name. Any writer signs the next one with a
  higher `seq` (`repo_refs_publish`, `team_publish`); a peer takes a record only when its signer
  writes the org now and its `seq` is newer than the one held, then the lower address
  (`repo_refs_accept`).
- They live under `kai-repo-<org hex>` refs, one per repository. A workspace's own bookmarks stay
  in its operations; a shared one is not an operation and moves for the whole org.
- A publish to a public repository lists the paths named like secrets (`secret_paths`) so the
  person removes them and publishes again ([commit and publish](#commit-and-publish)).
- `project_join` makes a workspace's repository a repository of an org in one version of its
  record, so no reader ever sees a repository without its public setting.
- `project_clone` makes a folder (empty, not there yet, or one a pull of the same repository left)
  a workspace of an org's repository at once; `clone_checkout` writes main's files the first time
  every object of it is here and says `Missing` until then.

## Commit and publish

The two actions the Kai tab, `mirai kai` and the `kai.*` methods show, with one meaning.

- **Commit** (`cook/kai` `commit`; `mirai kai commit [-m text] [path...]`, `kai.commit`, the tab's
  Commit) closes the working change, or only the files given (a split, the rest staying in the new
  working change), and shares it: `commit_share` signs this device's newest commit of the
  repository as a `Repo_Refs` record of its own with one bookmark `commit` (`vcs.commit_share`,
  under `kai-commit-<org hex>/<repo hex><key hex>`). Main does not move. The agent tells it with a
  `Commit` head ([wire](sync.md#the-wire)) to the org's connected machines at once and to the others
  when they connect; a peer takes it (`commit_accept`) only when its signer writes the org now,
  the head is told by that device's key, it holds one bookmark `commit` and it is newer than the one
  held of that device. The machines that keep the repository pull it whole, and
  `repo_bookmarks` lists it after the shared bookmarks as `person@device` (`Shared_Bookmark.by`),
  which `revision_resolve` takes, so another machine starts a change on it. A reader's commit and
  one of a project in no org stay on the machine, and the text says so (`commit_text`): committed
  and shared with N machines, or waiting for one.
- One record per device, which only that device signs, is why two machines that commit at once
  never race, as they would over one shared record; the shared bookmarks stay one record that the
  publish moves.
- **Publish** (`cook/kai` `publish`; `mirai kai publish`, `kai.publish`, Publish to main and the
  Launcher's Publish) runs `publish_prepare` (commits the working change when it changed a file or
  has a description, or takes its parent when there is nothing to close; refuses a change in
  conflict) and `publish_move`, which moves the bookmark
  through the agent (`vcs.agent_publish`, `kai/publish.odin`). In an org with nodes it signs the
  next `Repo_Refs` without moving the ref here, tells every node and waits until each tells the
  record back, which a node does only once all it names is here (`peer_refs_whole`): only then
  does main move here. A node not connected within `PUBLISH_WAIT`, a connection that ends, a node
  that takes nothing for `PUBLISH_QUIET` and another machine's publish meanwhile fail it with what
  to do, and main stays where it was, as after a push that fails. In an org with no node it moves
  main, and the org's machines take it from this one. `publish_text` says what went up and where.
- `publish_prepare` refuses before it closes anything: a working copy that does not hold where the
  bookmark is now (`publish_descends`: another machine published since, so the publish would drop
  it; `mirai kai update` or the tab's Update takes it, then a publish goes) or one whose bookmark is
  not all here yet; with an agent it first lets the connected members' records of the bookmarks
  arrive and this store take them (`vcs.agent_refs_settle`, which `mirai kai update` waits for
  too), so it checks against what the org holds, not what this store last heard; a record here
  that its puller has not taken yet still waits.
  `shared_bookmarks_settle_once_what_a_member_told_is_taken`. A plugin from git pinned at a commit
  no remote-tracking branch of its checkout holds is refused too, with the `git push` that fixes it
  (`cook/install` `pin_unpushed`): the machines that pull the project could not fetch it. There is
  no `--force`; `mirai kai bookmarks move` moves a shared bookmark anywhere.
  `a_publish_that_would_drop_main_is_refused`.
- A project in no org says its repository id and the command that links it (`link_missing_why`):
  an org of this machine that lists the repository, one with another repository of the project's
  name (pull that one, or add this one beside it), or the orgs to add it to.
  `a_project_in_no_org_says_how_to_link_it`.
- `mirai kai publish` and `mirai kai bookmarks move` start an agent for their run (`publish_move`
  with a nil agent starts one); in an org with no node `publish_settle` tells the machine's running
  agent ([its file](sync.md#the-agent)), which serves the members, or else waits up to
  `PEERS_WAIT` for a member and gives it what it asks before it stops. `mirai kai publish` prints
  what it uploads to stderr every 2 s (MB, objects, MB/s). A commit of a process with no agent
  tells the running one (`agent_local_changed`), which says how many machines it reached. The editor
  uses its own agent and uploads on a thread of it (`Kai_Task_Kind.Publish`), so frames go on;
  `kai.publish` then says `waiting` and `kai.peers` gives how the last publish went.

## Invites

- Only an admin invites (`team_invite`): it keeps an `Invite` object with the org, the role, a
  random 32-byte secret, the expiry (`INVITE_HOURS`) and the person's name (this machine's with
  `--mine`, else whoever joins names itself), and prints one text, `kai2` and base32 of the org,
  the inviting device's key, the secret and the addresses to dial.
- The joining machine (`agent_join`) dials the addresses in order expecting that key: a machine
  that does not prove it is refused, so a beacon or a DNS lie cannot pose as the inviter. It
  proves the invite with an HMAC of the handshake hash under the secret in the last handshake
  message ([handshake](sync.md#the-handshake)), so the secret never travels and a recording of
  one handshake proves nothing in another.
- The inviting agent checks the names the joining machine gives, then takes the invite
  (`team_invite_take`, which removes and commits first: one invite, one device, and an invite whose
  removal does not hold admits nobody; expired ones go on the way), writes the next version of the
  org with the new member and sends `Welcome` with its address. The joining machine pulls the record
  back to the first version and holds only if it lists its key.
- Offline 1-use invites via an org server (`agent_invite`): when the org lists a `.Node` server
  with an address, the admin signs a 1-use `Invite_Grant` carrying `sha256(secret)`, role,
  optional person name and `expires`, and sends it to the server (`Invite_Grant`). If accepted,
  the `kai2...` token targets the server's key and address so the invitee can join even while the
  admin's machine is off; if unreachable, it falls back to a direct local invite.
- Redeeming an offline invite (`agent_join`, `agent_admit`): the invitee proves `secret` in the
  handshake and sends a self-signed `Invite_Claim` with `secret`, its key and names. The server
  verifies `sha256(secret) == grant.secret_hash`, checks `expires`, removes and commits the 1-use
  grant first (`grant_take`), stores the paired `(Invite_Grant, Invite_Claim)` as a verified
  `Admission` under `kai-admit-<org hex>` (`admission_accept`) and replies `Welcome` with both
  the org head and admission address so the invitee pulls repositories at once.
- Zero server forgery: every peer (and `team_org` via `org_effective_head`) accepts an `Admission`
  only when the `Invite_Grant` is signed by a current admin, the `Invite_Claim` is signed by the
  claimed key, and `sha256(claim.secret) == grant.secret_hash`. A server (`Node`) cannot forge
  membership. When an admin next connects or edits the org, it folds verified admissions into
  `Org.members` (`team_admissions_merge`) and prunes their refs.
- A `Node` that names no `--public` address is listed at the address it dialed from and the port
  it listens on, so the org's machines dial the server without anyone typing it.
- Why no pairing code: the invite text is the secret and travels on a channel the people already
  trust (a chat, a call); the device key in it makes the first connection authenticated without a
  code to compare.
