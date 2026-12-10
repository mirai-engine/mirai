# The machine, the org and invites

Who a machine is, what an org holds on its server and how a device joins one
(`kai/machine.odin`, `kai/told.odin`, `kai/org.odin`, `kai/authority`, `kai/remote/team.odin`,
`cook/kai/team.odin`), and why each rule exists. The bounds are constants of those files; past
one is `Too_Large` or `Invalid_Argument`, never a cut.

## The machine

- A machine is one Ed25519 device key: its seed is `kai-identity`, an owner-only file at the root
  of the store, made the first time it is asked (`machine_identity`). A file that is there and
  does not read is kept and refused, never replaced, so a permission problem never makes a new
  device (`an_unreadable_device_secret_is_kept`). It is made exclusively, so of two processes that
  open a new store at once one writes it and both read it
  (`a_machine_key_made_twice_at_once_is_one`).
- There is no user key, recovery key or account. A person is a name the devices of that person
  carry in each org; losing a machine is removing its key from the org and inviting the new one.
- `Team` (`kai/remote`) is what a machine keeps of its orgs, in its store, which nothing sends
  anywhere:
  - its profile (the person's and the machine's names, `team_profile_set`, which every org it
    makes or joins lists), a `Note` under `kai-machine/profile`;
  - per org, the server it lives on (`host:port#key`) and its document as that server said it
    last, a `Told` record under `kai-server/org-<org hex>` (`team_org`, `team_role`);
  - per repository it read, the refs document as the server said it last and the revisions it
    names, a `Told` record under `kai-server/refs-<org hex>-<repo hex>` (`team_refs`,
    `team_bookmark`), whose history the sweep keeps;
  - per local repository, the org repository it is a workspace of (`team_link`, a
    `kai-machine/repo-<local hex>` ref).
- What a machine keeps is a copy, never the authority: the views, a pull of what an earlier one
  brought and a publish's checks read it while the server is away, and every change of an org is
  asked of its server and read back (`team_org_refresh`, `team_refs_sync`). `t.generation` moves
  whenever what a server said changes here, so a view knows to read it again. `team_org_forget`
  drops an org from the machine (its records and links); the org stays on its server.
- A failing procedure fills `t.why` with what failed and how to fix it, in the temp allocator.

## The org

- An org is one document on its server (`authority.Org`, `org/<org hex>`): its id (random, 16
  bytes), name, who writes its cache (`Cache_Policy`), the device that made it freely on an open
  server (`maker`, zero when the operator's secret made it), members sorted by key, the keys that
  left (`departed`), repositories sorted by id, and the open invites and tokens as hashes. A member
  is a device key, a role (`kai.Role`: `None`, `Reader`, `Writer`, `Admin`) and the names of its
  person and its machine; the server is no member. A repository is an id, a name, who reads it
  (`Repo_Access`: `Org`, `Public` or `Listed`), the least role of the org that has its own role in
  it (`min_role`), the repository it belongs to (`owner_repo`) and the roles it gives members one by
  one (`roles`, sorted by key, each a member's).
- Built today: `access` `Org` and `Public`. A repository of `Listed` access, a least role, an
  owner, roles of its own and the list of who left are kept by the format and read by
  `org_repo_role`, and no request sets them yet ([requests](sync.md#requests-and-refusals)).
- A name is 1 to 64 bytes of UTF-8 without control characters (`name_valid`); a repository's is
  also a folder's on every system, where a pull puts it: no separator, colon or wildcard, not `.`
  or `..`, no dot or space last and no Windows device name (`repo_name_valid`,
  `repository_names_are_folder_names_everywhere`). No two repositories of an org share a name,
  whatever its case.
- An org keeps at least one admin: a change that would leave none is `Last_Admin`. A member that
  leaves or is removed takes the invites and tokens it made with it.
- `mirai kai org new <name> --server host:port#key [--operator hex]` (`team_org_create`) makes
  the org on that server with this device its first admin, named by the profile. A server not
  `--open` makes one only for who holds its operator's secret, an open one gives one free org to a
  device and three a day to an address, and either keeps at most `--max-orgs`
  ([server](server.md#the-server)).
- `Org_Read` gives an admin the whole document. Anyone else learns of the repositories they read
  alone, with their own role in each, and never the invites and tokens; a member of role `None`
  learns of the members it works with in a repository alone (those with a role of their own in
  one it has a role of its own in), a device that is no member of none, and who is in no org of
  the server gets `Missing` when none of its repositories is public.
- `mirai kai org list` and `org show <org>` show the orgs as the servers said last (`org show`
  reads the org and its refs again first; it says who each repository is for, this machine's
  role in it and, to an admin, the members it lists). `org member <org> <member> --role
  none|reader|writer|admin` and `org member <org> <member> --remove` are an admin's (a member is
  named by `person@device`, its name, its device or a prefix of its key), `org repo <org> remove
  <repository>` takes a repository out (its workspaces keep their files and history).
- Why one document per org: the rules that span its parts (an org keeps an admin, an invite and
  its member change together, no two repositories share a name) hold under one conditional write,
  and one read answers a whole question. Membership is small and changes rarely.

## Roles

| Role | Reads | Writes |
| --- | --- | --- |
| `None` | public repositories, those that give it a role | what a role given in a repository lets it |
| `Reader` | the org's repositories, their holds | nothing |
| `Writer` | the org's repositories, their holds | uploads, shared bookmarks, locks, the cache, new repositories |
| `Admin` | every repository, the invites and tokens | members, roles, renames, removals, invites, tokens, locks of others, rules |

- The server reads the role of the device a connection proved from the org's document again at
  most every `ROLE_SECONDS`, so a removed member loses its rights within seconds.
- The role of a key in a repository is one rule (`authority.org_repo_role`,
  `a_role_in_a_repository_is_what_the_org_and_the_repository_say`): an admin of the org is an
  admin of each; a role the repository gives the member stands; else the member's role in the
  org, when it is a role and at least the repository's least one and the repository is not for
  its listed members alone; else what a public repository gives anyone, `Reader`, or nothing.
  So a member of role `None` reads no repository it was not given
  (`a_member_of_no_role_reads_nothing_it_was_not_given`): it reads, writes, holds and hears of
  nothing but what is public or lists it, and the org's cache is of who has a role in the org.
- A repository its asker does not read is the same to it whether the org lists it or not
  (`authority.repo_seen`): `Missing` to who reads the org, `Unauthorized` to anyone else.
- Everything the server answers of a repository goes by that role
  (`a_member_reads_only_the_repositories_it_may`): the org's document, the refs, the history and
  the chunks, the events of a watch (`watch_delivers_events_only_for_readable_repos`), the
  [web view](server.md#the-web-view).
- A public repository shows what was published to anyone, a device of no org over the wire and a
  browser on the web view: its bookmarks, the history they reach and its files. Who reads it
  only so (`authority.org_repo_peer` is false: no member, or a member with no role of its own in
  it) is given nothing of its members: `Refs_Read` leaves out the device heads (a head is its
  owner's backup of every commit, published or not), the holds and the journal, and `Graph`
  serves a change only when a bookmark reaches it, any other being to it one the server does not
  hold (`a_public_repository_shows_what_was_published_and_no_more`). A chunk is asked for by the
  hash of its bytes, which its asker learns from an object it was served or by holding those
  bytes already.
- The server introduces to one another (`Holds`, `Sources`, `Meet`) those that work in a
  repository alone: a member with a role of its own there, from the org or from the repository's
  list. Reading a public repository as anyone does introduces nobody.
- Each repository has its own store on the server, so whoever reads one is served nothing of
  another (`a_chunk_of_one_repository_is_not_served_through_another`). A bearer of a token that
  reads the org reads every repository it lists, whole.

## Who a repository is for

- A repository is for the org (`org`: its members, each by its role in the org), for those and
  anyone to read (`public`), or for the members it lists (`listed`). Its least role is the role
  in the org from which a member counts in it (none: any role). It lists members with a role of
  their own, whatever theirs in the org: `none` there keeps out a member the org would let in.
- All of it is set with commands, an admin's, and kept in the org's document, never in a file of
  the repository (`a_repository_is_for_whom_an_admin_says`):
  - `mirai kai org repo <org> access <repository> public|org|listed [--least <role>]` says who
    it is for (`repo_access_set`; `kai.org` with `repository`, `access` and `least`).
  - `mirai kai org repo <org> access <repository> <member> --role none|reader|writer|admin`
    gives a member its role there, and `--remove` takes it back, so the member is there what
    the org makes it (`kai.org` with `repository`, `member` and `role` or `remove`).
  - `mirai kai org member <org> <member> --role none` keeps a member in the org with no role in
    it: it reads and writes only the repositories that list it. An invite of role `none` admits
    one so.
- A writer lists a new repository, for whom it says; one for the members it lists begins with
  its lister in it, with its role in the org. Only an admin changes who a listed one is for.
- Access is a device key's; every view names it `person@device`.

## Shared bookmarks and device heads

- Beside its objects, a repository has a refs document on the server (`authority.Refs`,
  `refs/<org hex>/<repo hex>`): its shared bookmarks sorted by name (`main` and any other a
  publish names, each with who moved it and when), the head each device backed up, sorted by key,
  with when it moved, its holds sorted by path ([locks](sync.md#locks)) and the journal of the
  last `MOVES_MAX` (256) moves of its bookmarks, oldest first (`moves`: the bookmark, from, to,
  who, when and why) and what was removed from it for good (`obliterated`,
  [removed for good](#removed-for-good)). Its `authority.Uploads` document lists the devices that
  send it objects now ([sweep](server.md#sweep-and-retention)).
- A bookmark moves only from where its mover saw it (`Bookmark_Move` with `expect` and `next`):
  of two publishes at once one holds and the other is told where the bookmark went
  (`a_bookmark_moves_only_from_where_its_mover_saw_it`), and only when no hold keeps a path it
  changes from its mover ([locks](sync.md#locks)). A device's head is moved only by that
  device (`Head_Set`), so a backup never races.
- What is published only moves forward: the server moves a bookmark only to a change that comes
  from where it is, whoever asks, and refuses anything else as `Diverged` with what to do
  (`a_bookmark_moves_only_forward_on_the_server`); there is no force and no reset. It answers
  from a graph of the repository it keeps in memory (`history_step` over `kai.Graph_Index`), which
  reads from the store only the changes it did not index yet. A device's head has no such rule.
- Going back is one more move forward ([revert](#revert-and-the-journal)).
- `repo_bookmarks` (`cook/kai`) lists the shared bookmarks, then the head of every other device
  of the org as `person@device` (`Shared_Bookmark.by`; a device the org no longer lists goes by
  the start of its key), as the server said last. `revision_resolve` takes those names, so
  another machine stands on what a device backed up (`mirai kai switch Ben@laptop`, which brings
  its files) or takes it into its working copy (`mirai kai pull Ben@laptop`). `mirai kai bookmark`
  prints both lists.
- A member's head never ends by its age. A head ends when a bookmark reaches it already, or
  `DEPARTED_DAYS` (30) after its device left the org (recorded in `Org.departed`, `DEPARTED_MAX`
  kept, the oldest goes first; a device that is a member again is taken out;
  [sweep](server.md#sweep-and-retention)): what only it reached leaves the server at a later sweep.
  What a bookmark reaches stays.

## Revert and the journal

- `mirai kai log --moves [bookmark] [-n N]` (`cook/kai` `moves`; `kai.log` with `moves`) lists
  the journal as the server said last, newest first: the bookmark, the change it moved to, whether
  the move published, made the bookmark or reverted, who and when, and the change it was at
  before.
- `mirai kai publish [bookmark] --revert <change>` (`revert`; `kai.publish` with `revert`) takes
  the bookmark back to how it was at a change the journal lists: it writes a new change over
  where the bookmark is with the tree of that place, uploads it without moving this device's head
  and moves the bookmark with `why` `Revert`. The server checks the tree is one of a place the
  journal keeps for that bookmark and records the move as a revert; a change the bookmark was
  never at is refused with the command that lists them. The working copy stays as it was until a
  pull takes the revert, and another revert takes the bookmark to what the first left.
  `a_revert_takes_main_back_in_a_new_change`.

## Removed for good

- `mirai kai org repo <org> obliterate <repo> <path> [--change <id>] [--including-tip] --confirm
  <repo>` (`cook/kai` `obliterate`, `remote.obliterate`, `authority.obliterate`): an admin's. It
  takes every version of the path the bookmarks and heads reach, or the one of the change whose id
  begins with `--change`, and the server adds them to `Refs.obliterated` (sorted, at most
  `OBLITERATED_MAX` (4096)), records a move of `main` with `why` `Obliterate` and from and to the
  same change, and leaves a line in the org's log. No history is written again and `main` never
  goes back: a path still in `main` is refused unless `--including-tip`, which first publishes a
  change over `main` without it. A version removed already counts nothing.
- What is removed is a declared tombstone, never a hole: the walks of the sweep, of `serve
  --verify` and of `history_lacking` leave it out (`Span.obliterated`), so a change that names it
  is whole and its chunks go at the sweep the request runs at once, with `reclaim`. A bookmark or
  a head moved to a change whose tree still names one is refused `Gone`, and so is an upload of it
  (`Missing` or `Put` of its root).
- A member's machine reclaims its store at the end of the next pull that learns of more removed
  versions (`store_live` with `Tombstones`: the roots of that repository walk with them left
  out). A switch, an undo or a restore to a change that names one leaves it off the disk and says
  `<path> was permanently removed by admin` (`Workspace.left`).
  `an_obliterated_file_leaves_server_and_member_stores_without_rewriting_history`.

## The org's log

- Every write of the authority that another member sees leaves one line in the org's log: the
  org made, a member set or removed, a repository set or removed, an invite or a token made,
  dropped or used, a move of a bookmark, a rule set, a hold of another taken over or dropped. A line
  is the time in ns, the key of who did it, the repository (`-` for the org itself) and what was
  done, with changes named by the start of their change ids. A write that is refused or changes
  nothing leaves none, and a device's own head and its own locks are not in it
  (`audit_log_records_every_authority_write`).
- The log is documents of the backing as any other (`kai/authority/audit.odin`), in numbered
  segments `log/<org hex>/<n>`: the last is written again whole with the next line by
  compare-and-swap, and past `AUDIT_SEGMENT` (256 KiB) the line begins the next segment, so
  nothing is appended in place and a full segment never changes. The line is written after the
  document it tells of, and its failure is the write's error.
- `mirai kai org audit <org> [-n N]` (`Audit_Read`, `cook/kai` `audit`) prints its last lines,
  oldest first, with who as `person@device` and the repository by its name: an admin's. A read
  answers at most `AUDIT_READ_MAX` (512 KiB) of whole lines.

## Commit and publish

The two actions the Kai tab, `mirai kai` and the `kai.*` methods show, with one meaning.

- **Commit** (`cook/kai` `commit`; `mirai kai commit [-m text] [path...]`, `kai.commit`, the
  tab's Commit) closes the working change, or only the files given (a split, the rest staying in
  the new working change), on this machine. It asks no server and moves no bookmark; `commit_text`
  says when the commit stays on the machine (a reader's commit and one of a project in no org
  have nothing to back up).
- **Backup**: every commit then goes up by itself to the org's server as this device's head of
  the repository, when the server answers: the org's machines see it as `person@device`, and
  main does not move. `backup_pending` names the newest commit the server, as it said last, does
  not hold (none for a reader or a project in no org); `backup` sends it
  ([push](sync.md#push)) and `backup_text` says what went up. `mirai kai commit` backs up right
  after it commits and prints what went up, or "Not backed up yet: ... It goes up with the next
  commit or publish."; the editor's watch thread backs up on its own after a workspace operation,
  a sync or a job's end ([editor](../../mirai-editor/references/kai.md#team)). A commit made with
  the server away goes up with the next.
- **Publish** (`publish`; `mirai kai publish [bookmark] [-m text]`, `kai.publish`, Publish to
  main and the launcher's Publish) asks first whatever may refuse it, closes the working change,
  uploads it as this device's head, and moves the bookmark (main by default) from where it read
  it to the change ([publish](sync.md#publish)). The move ends this device's locks of the paths it
  published ([locks](sync.md#locks)). `publish_text` says what went up and where.
- What refuses a publish, each with what to do, and the working change open as it was: a file in
  conflict (`mirai kai resolve`); a plugin from git pinned at a commit no remote-tracking branch
  of its checkout holds, with the `git push` that fixes it (`cook/install` `pin_unpushed`: the
  machines that pull the project could not bring it); a reader's role; a working copy that does
  not hold where the bookmark is now (`publish_descends`: another machine published since, so the
  publish would drop it; `Stale`, and `mirai kai pull` or the tab's Pull takes it); a file another
  holds (`Locked`, naming who and how it ends). Then
  `publish_closed` gives what the bookmark moves to: the working change as the publish closes it
  when it changed a file, has a description or merges, or its parent when there is nothing to
  close. The operation log changes only after the server moved the bookmark. There is no
  `--force`: the server refuses a bookmark that would not move forward (`Diverged`) even from a
  client that skips this check.
  `a_publish_that_would_drop_main_is_refused`,
  `a_publish_that_is_refused_leaves_the_working_change_as_it_was`.
- Nothing goes up to a public repository that adds a path named like a secret
  (`secrets_refuse`; `SECRET_PATTERNS` in `cook/kai`: `.env`, `.env.*`, `*.pem`, `*.key`,
  `*.p12`, `*.pfx`, `*.jks`, `*.keystore`, `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`,
  `credentials.json`, `.npmrc`, `.netrc`), on every route: a publish and the backup of each
  commit (`mirai kai commit`, the editor's backup thread and its retries) ask the org's server
  whether the repository is public now, never what this machine kept of the org, and a first
  `publish --public` asks before it makes or links the repository. Every change the server's
  bookmarks and heads do not reach is asked (`secret_paths`, by the names alone, no structural
  rule), so a commit that added one is found though a later change removed it, as its bytes
  would go with the history. The refusal names up to three paths, the commit that added each when
  it is not the working change, and what to do, within `REFUSAL_BYTES_MAX` (what the editor keeps
  of a job's or a backup's text, cut only between characters): a line of
  [`.kaiignore`](model.md#what-is-not-versioned) takes a path out of the next commit and leaves it
  on disk, and `mirai kai undo` takes back a commit that added one. A new project's list leaves
  out every one of those names. `public_publish_refuses_secret_paths`.
- A project in no org says its repository id and the command that links it (`link_missing_why`):
  an org of this machine that lists the repository, one with another repository of the project's
  name (pull that one, or publish this one beside it), or the orgs to publish it to.
  `a_project_in_no_org_says_how_to_link_it`.
- `project_join` (`mirai kai publish --org <org> [--access public|org|listed]`, which then
  publishes; `mirai kai org repo <org> add public|org|listed`, which only lists and links) asks the
  server to list the workspace's repository in the org, named as the project, then links the
  workspace to it; `project_clone` makes a folder (empty, not there yet, or one a pull of the same
  repository left) a workspace of an org's repository, and the pull that follows writes the files of
  main; a workspace of any other history is refused.

## Invites and joins

- Only an admin invites (`team_invite`; `mirai kai org invite <org> [--role R] [--name person]`,
  the role `none`, `reader`, `writer` or `admin`, writer by default): the server draws a random
  32-byte secret, keeps its hash with the role, the person's name when one is given (else whoever
  joins names itself), the admin that made it and its end (`INVITE_SECONDS`, 72 hours; at most
  `INVITE_SECONDS_MAX`, 30 days), and says the secret once. The text is `kai8` and the base32 of
  the org, the secret and the server's name (`host:port#key`): all a machine needs to join
  (`invite_text`, `invite_parse`).
- The joining machine (`team_join`; `mirai kai join <text>`, the editor's Team, Join) connects to
  that server expecting its key, so nothing else can pose as it, and redeems the secret inside the
  sealed connection (`Invite_Redeem`) with its person's and its machine's names. The server admits
  the device with the invite's role and removes the invite in the same write: one invite, one
  device, once, within its time; of two devices that redeem one invite at once, one write holds
  and the other finds it gone (`an_invite_admits_one_device_once_within_its_time`). A used or
  expired invite says to ask for a new one.
- The admin's machine need not be on: the invite lives on the server. `mirai kai org show` lists
  the open ones; an admin takes one back before it is used (`Invite_Drop`, through `kai.invite`).
- Why no pairing code: the invite text is the secret and travels on a channel the people already
  trust (a chat, a call); the server's key in it makes the first connection authenticated, and
  only its hash is kept anywhere.

## Tokens

- A token lets its bearer do what its scopes say with no membership: a build machine, or a tool
  that reads the org or its cache. `Scope` is `Read` (every repository of the org),
  `Cache_Read` and `Cache_Write`. A token is of one org alone: following a whole server is its
  operator's ([replicas](server.md#replicas)).
- An admin makes one (`mirai kai org token <org> new [--scope read,cache-read,cache-write]
  [--label text] [--days N]`: read and cache-read for 30 days by default, at most 366), lists
  them (`org token <org>`) and ends one (`org token <org> drop <hash prefix>`). The server keeps its
  hash, scopes, maker, end and label, and says the secret once, as a `kait` text of the same layout
  as an invite's.
- A connection gives its device the token's scopes in that org with `Token_Use`
  (`remote.token_use`), for at most `TOKENS_PER_SESSION` tokens; a token past its end or dropped
  opens nothing (`a_token_gives_its_scopes_until_it_ends`), and an open connection loses its
  scopes within `ROLE_SECONDS`, when its role is read again.
- A build machine in no org of the project it builds takes its `kait` text from
  `MIRAI_KAI_TOKEN` (`cook/kai.TOKEN_ENV`): its imports and cooks then take from and give to that
  org's cache as the token's scopes allow ([the cache](sync.md#the-cache)). A token is the cache's
  alone on the client: no command pushes or pulls with one.
