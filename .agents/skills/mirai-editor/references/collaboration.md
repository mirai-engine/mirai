# Collaboration

Code: `collab.odin`, `collab_api.odin`, `collab_project.odin` (the session's thread with the org's
server and the keys of the session), `collab_chunks.odin` and `collab_files.odin` (the files that
travel), `collab_play.odin` (the host's networked games) and `collab_invites.odin` (invitations
between the members of the project's Kai org).

- Several editors share one's scene. The **host** owns the file and orders the edits; a **guest**
  receives the whole scene on entering and keeps its copy in memory.
- A session is one of a **repository of the project's Kai org**: only members with a role of their
  own in it (`org_repo_peer`, `Reader` or more) see and join it, never outsiders, also on a
  `Public` repository. The org's server lists the sessions and introduces the editors; the session
  itself goes directly between them over UDP (`net`), never through the server.
- It is edit collaboration: each editor plays its own copy, or joins the host's networked game
  ([where each one plays](#where-each-one-plays)). It uses only the `net` transport (`mirai:net`),
  which belongs to the engine, not the `multiplayer` plugin's game network: collaborating does not
  depend on the project's plugins.

## Entering and leaving

- A session is hosted with `--share [port]`, Session > Host or `collab.host`, and joined with
  `--join <host>`, Join on a row of Session's LIVE list or `collab.join` (`host`: a name,
  name@device or at least 4 hex digits of its key; empty: the only session). The name comes from
  `--name`, the Name field of Session or `name` of the API. It is left with Session > Stop (host)
  or Leave (guest), or `collab.leave`, which restores the guest project. `--share` and `--join` wait
  up to `COLLAB_ASKED_WAIT` for the project's workspace to know its org.
- Hosting and joining require `Edit`, the store the editor started with (`--store`, else the
  machine's), a project with an assets folder that is a Kai workspace of an org's repository
  (`No_Org`) and no open session (`Busy`). `COLLAB_PEERS` editors fit. Joining replaces the project
  in the current window. Only join hosts whose code you trust.
- **Hosting** records the working copy (`kai_prepare`) and its thread (`Collab_Link`) backs it up
  as this device's head (`ka.backup`: main does not move), asks the server's echo where its UDP
  comes from, and opens the session on its watching connection (`remote.live_open`) with its key
  of the session and its addresses: its network (`address_lan`), what its router mapped
  ([port mapping](../../mirai-networking/references/port-mapping.md), waited for up to
  `COLLAB_MAPPING_WAIT`) or its global IPv6, and what the echo saw. The session lasts as long as
  that connection; a host that no longer writes in the repository ends it.
- Joining flushes all tabs, including uncommitted edits, before preparing and before replacing
  the local project. Save unnamed dirty documents first. The guest never switches the personal
  Kai workspace. The editor closes the project, keeping the window, RPC socket and tab list.
  Returning opens the local files from disk without the previous undo history.
- `Updating` finds the host by device key, downloads its revision into a private directory and
  builds the project locally. `Connecting` asks the server to introduce that exact device at
  that revision. Both peers send datagrams (`live_punch`). `Syncing` waits for the host's scene,
  then `Joined` enables editing. Cancel during preparation keeps the personal editor open.
- **Who is admitted.** Each end has a key of the session (`wire.dh_key`); the guest's claim is its
  Kai Ed25519 device key signing `COLLAB_CLAIM` and both session keys (`collab_claim`). The host's
  `net.Host` admits (`collab_authorize`) only a key the server introduced, of a guest with a role
  in the repository, whose claim is valid; one that arrives before the server's introduction
  waits (`Pending`) and is admitted once it comes. Its changes are recorded under that device key
  ([authors](kai.md#authors)).
- **Readers** see the scene, move and select; the host drops their `Edit`, `File` and
  `File_Inline`. A role taken away (`Event(.Org)`) is read again at once and the host lets the
  guest go (`Revoked`).
- **When the direct connection fails**, the guest says what to do: the host's router may need
  UPnP, a forwarded UDP port, IPv6 or a VPN; `nat_probe_ok` of `collab.status` says whether the
  server's echo saw this end's UDP.
- **Rejoining.** Each editor has an id (`Collab.client`, in the Hello): one that enters again while
  the host holds its previous connection takes its place and its color, and that connection is
  closed with what it had selected. Whoever leaves the session's list retains nothing.
- `collab.host` and `collab.join` return at once. Query `collab.status` for the phase; `Ended`
  gives the reason the session stopped and what to do.

## Invitations between members

- `collab_invites.odin`. A host's Session popup lists under MEMBERS the members the org's server
  says have a role of their own in the repository (`remote.presence`, which the team's watch reads
  on watching, on each `Presence` or `Org` event and after a reconnect: `kai_watch_presence`), but
  this device, the online first with a green dot (an editor of theirs watches the org now, however
  many connections it holds) and the offline after with a muted one. Invite on an online member
  sends in one click a note through the org's server (`remote.note`) that reaches that member's
  connected editors; an offline one cannot be invited from the popup, and with the server away
  disconnected editors appear offline. Members who join move to IN SESSION. A direct connection
  keeps them online while their personal project's watch is closed. Leaving clears the seat and
  a new invitation can be sent once their personal project reconnects.
- Each frame the editor takes the notes the team's watch received
  ([Kai in the editor](kai.md#team)) into `Collab.invites`, dropping those whose sender is no
  member of the org: one invitation per sender, the newest, up to `COLLAB_INVITES`. While one
  waits the Session button shows an accent dot in place of the green one, and the popup lists
  INVITATIONS (who invites, to which repository) with Accept (joins the sender's session; a
  refused join keeps the invitation), Decline (tells the sender by note and drops it) and Ignore
  (drops it, telling nobody, blocking nothing). Accept, by the popup or `collab.answer`, joins only
  while the open project is of the invitation's org and repository (`collab_invite_fits`): a join
  uses the open project's link, so an invitation of another org or repository says to open that
  project and stays.
- Without a session, the popup lists under LIVE the sessions others host of the open repository,
  as the watch read them (`kai_watch_sessions`, again on each `Sessions` event), each with Join.
- `collab.status` gives `sessions`, `members` (with `online` and `joined`) and `invites`;
  `collab.invite` offers to a member and `collab.answer` answers an invitation, each by a name or at
  least 4 hex digits of a key.
- Tests: `collab_invites_keep_one_offer_per_sender_and_mark_declines`,
  `collab_members_put_the_online_first_and_leave_this_device_out`,
  `collab_invites_fit_only_the_project_of_their_org_and_repository`,
  `collab_invite_answers_move_the_invitation` and
  `the_share_popup_lists_invitations_with_their_answers` (`collab_invites_test.odin`);
  `collab_notes_read_back_and_refuse_what_is_none` (the note's bytes) and a member shown online,
  a note delivered and everyone offline with the server away through a server in
  `editor_kai_publishes_through_the_server_and_a_launcher_clones_it` (`kai_test.odin`).

## The project

- The host backs up a Kai revision for the active build. The guest downloads the graph and
  missing objects through Kai, then exports their files into a fresh private directory.
  The temporary directory has no Kai workspace. A lock protects live checkouts while the next
  join removes abandoned directories. The machine store can retain downloaded content.
- Guest code runs locally with the user's privileges. The host must be trusted. The temporary
  project isolates files from the personal project. It does not sandbox native code.
  The guest compiles for its own platform. Git dependencies missing from the revision block
  joining. An editor library is not a portable entry in the derived data cache.
- Ordinary edits travel over the session. Play uses the loaded project until an explicit host
  Build succeeds. A failed compilation leaves the published revision unchanged. When the host
  loads changed code, it publishes the new revision and asks guests to reconnect. Their new
  editors fetch the project and receive a fresh snapshot. The previous undo history is lost.
  During a rebuild the guest tells Kai which revision it already holds. Its active directory
  stays open while Kai [exports](../../mirai-kai/references/model.md#workspaces) the new
  revision. The guest releases the previous directory after unloading its libraries.
  While reconnecting, guest adapters start shutting down. The fresh project takes only the
  previous guest's local build products and shader generation through `build_state_copy`.
  The Build checks the rebased records before reuse. The first join has no previous guest.
  The personal project, Kai metadata, agent chats and locks stay out of this transfer.
  A headless window keeps the connection choices for Codex and Claude in its API session.
  The next turn starts a new process in the new project. Custom commands stay project-local.
- `collab.status` reports the build revision, source digest and whether this is a temporary
  project. See `live_checkout_test.odin`, `live_window_test.odin` and `collab_live_test.odin`.

## What travels

- **The whole scene**, once on entering: what `scene.capture` writes, as one message over the
  reliable channel. The guest loads it with `scene.replace`: one that does not fit whole leaves its
  world as it was and ends the session. The files it needs are the temporary copy, at the host's
  revision ([the project](#the-project)).
- The network half of the session runs in its own thread (`worker_start`): an editor busy for a
  while (generating a game's world, a long frame) keeps responding and nobody gives it up for gone.
- Channels: `CONTROL_CHANNEL` (reliable: the scene, edits and messages), `PRESENCE_CHANNEL`
  (unreliable) and `CHUNK_CHANNEL` (reliable: the chunks of files). The session's UDP is wrapped
  (`remote.live_transport`) so the server's echo and the punches never reach the session.
- Reliable messages wait in each peer's queue (`Collab_Peer.out`) and stream into the channel as
  it drains (`message_send` with `sent`); the pieces they arrive in are joined in
  `Collab_Peer.incoming`. Collaboration never cuts a message itself: the transport does.
- **The differences**, every `COLLAB_EDIT_INTERVAL`: per component and entity, identified by
  `core.Id`, the fields of each row that changed (`core.Entity` fields as `Id`), the whole row when
  the others have none, whether it was turned off or on by itself and the `Id`s of the rows that
  left. Only the tables a scene stores. An entity reborn with its `Id` (a prefab operation replaces
  the world) does not leave: the rows of its previous handle do not delete it.
- **By field.** A field is what `saved_fields` lists of the component: each non-`transient` field,
  those of a nested struct one by one, an array whole. Whoever receives a difference writes those
  fields and leaves the rest of the row as it has it, so two editors that change different fields
  of one component of one entity both keep their change.
- They come out of the [document's journal](document.md#edits-and-undo), without a copy of the
  world: the rows the journal took since the previous read (commits, undo, redo), with what they
  held before and the `Id` of an entity that is no longer there; those the world and the journal
  do not share yet (an open gesture travels live); and those that were counted that way in the
  previous send (`Collab_State.told`, with what was told of them), so that a cancellation also
  travels. Each is compared with what the others have of it and only what differs goes; the off
  state travels when it differs from the one the others have.
- **Presence**, every 1/12 s over the unreliable channel: camera, up to 16 selection ids (in Edit
  only), whether it is in a Play or Simulate of its own, whether it plays the host's game and, if
  it serves a networked game, what its plugin offers of it (`Play_Provider.offer`).
- The other editors are drawn as the agents' [figure](editor.md#figures-of-whoever-works), in their
  color: the eyes at their camera and turned toward where it looks, with their initial and their
  name. They are forgotten after 3 s without data.
- Whoever is in their own Play or Simulate also carries a ring under the figure and shows no
  selection; whoever plays the host's game, the ring in the host's color.
- **Selecting holds nothing.** What another editor selected is outlined in their color
  (`collab_highlights`), also over the selection of whoever looks, and that is all: every editor
  and every agent edits it like the rest.
- **Each editor's agents** (`collab_agents.odin`, `Agents` message, reliable): figure, color,
  glyph, name and what the turn changed while awaiting review (up to `COLLAB_AGENT_IDS`). Each
  editor sends its own on changing and every so often while it has any, so whoever enters later
  sees them, and the host forwards them. The others draw the figure and outline what changed; the
  chat stays with whoever launched it.
- **Prefab instances** have no channel of their own: they are rows of their entities and travel
  as edits, and the prefab an operation wrote travels as the asset file it is. Between
  the two an editor may hold instances of a file it does not have yet: they read as stale and no
  end refreshes them by itself ([overrides](prefabs.md#overrides)).
- **Pings** (`collab_ping.odin`): [figures](editor.md#pings).
- **Asset files** (`collab_files.odin`). A writer can edit existing assets, including an
  imported material or a painted texture. Only the host can add, rename, move or delete project
  files, switch scenes, change the kind of the shared document, or change project settings and
  plugins. Guests can open asset documents, edit scene entities, set local preferences and
  [propose imports](#proposals-of-code-and-imports).
- **Transfer.** During an open stroke, files up to `COLLAB_INLINE_MAX` travel directly in
  `File_Inline`. Otherwise the sender puts the file in its store and sends its path, address,
  size and presence in `File`. On `CHUNK_CHANNEL` the recipient asks for missing chunks in groups
  of up to `COLLAB_CHUNK_ASK`. The sender serves only chunks of files it announced
  (`Collab_State.served`). The receiver checks their addresses. The `fetching` field of
  `collab.status` counts transfers in progress.
- **Acceptance.** The host checks the writer's connection, role and target path when a transfer
  starts and again before applying it. A guest cannot remove a file, write through a mount or
  link, replace the shared scene, or change an asset's identity, owner, flags, type, version or
  import metadata. Only after applying an edit does the host [credit its author](kai.md#authors)
  and forward it. Guests keep the changes in their registries in memory until they leave.
- **Late arrivals.** After the scene, the host sends the current state of paths changed through
  the editor since the shared revision (`Collab_State.changed_files`), including files already
  flushed to disk. Removals precede additions so a moved asset keeps its id. A new shared build
  establishes a new base.
- The tests in `collab_live_test.odin` include
  `a_guest_the_server_introduced_joins_directly_and_files_travel_as_chunks`
  and `a_reader_edits_nothing_and_a_revoked_guest_is_let_go`. The tests in `prefabs_test.odin`
  cover permissions, late arrivals and transfers across role and connection changes with
  `guests_edit_assets_but_only_the_host_changes_the_project_and_scene`,
  `a_late_guest_gets_flushed_moves_and_deletions_in_memory` and
  `only_the_same_writer_can_finish_an_asset_edit`.
- Bar avatars in [panels](panels.md#layout).

Edits:

- Playing does not cut collaboration: Play and Simulate run on a copy, so the differences come
  from the document and those of others are applied while someone plays. If the host replaces the
  scene, the run of whoever receives it stops ([Play](editor.md#play)).
- A guest sends its edits to the host, which applies them and forwards them to all, sender
  included: all converge to the host's order, which decides a field two editors changed. Before
  applying what arrives, each editor sends its own. What was applied is taken by the journal field
  by field, without a step or reader: it does not come back as its own.
- A guest already has what comes back of its own edits, or something newer, and skips it; except in
  the rows another editor wrote while they were on their way (`Collab_State.crossed`), where the
  host put its edit after theirs: there it writes it again, but for the fields it is editing now.
- The edits of others do not enter the history of whoever receives them, nor in a gesture it had
  open: the step of that gesture holds its own fields. Each editor's undo undoes its own steps and
  keeps what the others wrote afterwards, also in the field it wrote
  ([undo by author](document.md#undo-by-author)); what it changes travels like any edit.
- A guest writes nothing: its host writes the document and the asset files
  ([the file is the state](document.md#the-file-is-the-editors-state)).

## Proposals of code and imports

`collab_proposals.odin`. A guest that writes in the repository offers its host files; nothing is
written on the host until someone there accepts them. Guest agent turns work in copies of
the project Odin sources outside the checkout. A guest import runs in a fresh directory and
offers its generated assets. Imports generating shader programs require the host. Agents cannot
propose deletions. Host agents and accepted code set `build_pending` and show Build in Session.

- **Sending.** `live_submit(s, kind, changes) -> string` (`""`: on its way, else why not), a guest
  only, Joined, with `Writer` or more. `Live_Kind` is `Code` (Odin under `game/` or `editor/`)
  or `Import` (asset files). `Live_Change`: `path` relative to the
  project's root with `/`; `before` zero for a new file, else `store.address_of_bytes` (BLAKE3)
  of the bytes it replaces; `data`, read before the call returns. Nothing is deleted.
- **Paths.** Relative, `/` only, no part empty, `.`, `..`, hidden (`.x`), ending in a dot or a
  space, with `\:*?"<>|` or control bytes, or a name Windows reserves (`CON`, `COM1`...); at
  most `LIVE_PATH_BYTES`. Checked by the guest and again by the host (`live_path_check`).
- **Limits.** `LIVE_CHANGES` files and `LIVE_PROPOSAL_BYTES` per proposal, which travels whole as
  one `Proposal` message on the reliable channel. The host holds up to `LIVE_PROPOSALS` waiting,
  `LIVE_PROPOSALS_EACH` from one author and `LIVE_HELD_BYTES`; past them, and for a Reader or a
  malformed message, it answers `Rejected` with the reason at once.
- **Review.** The host's Session popup lists PROPOSALS (author, kind, the first files as new or
  changed) with Accept and Reject; `collab.proposals` lists them with `stale` per file and, with
  `id`, each file's diff (3 lines of context, up to `LIVE_DIFF_BYTES`, `(binary)` for bytes);
  `collab.review` (`id`, `answer`, optional `reason`) answers one. A guest sees its last
  `LIVE_SENT` and their answers under YOUR PROPOSALS and in `sent`.
- **Accepting** checks again the author (the same editor and device key, in the session with
  `Writer` or more), every path, that no folder on the way is a link or a file and that the
  target is a plain file, and that each file still holds `before` (an import as the registry
  holds it, code on disk); any failure writes nothing and the proposal keeps waiting. Then code
  is written to disk atomically and the host is told to build it (`Build compiles them`): it is
  never built here. An import is written through `file_set`, so the registry reloads it and the
  other guests receive it as any asset file. The author is recorded as a coauthor
  ([authors](kai.md#authors)) and told the answer (`Proposal_Answer`). A write that fails midway
  rejects the proposal saying how many files were written.
- Tests: `live_paths_refuse_escapes_hidden_parts_and_the_wrong_kind`,
  `guest_agent_edits_reach_host_review_before_the_build`,
  `a_guests_proposals_are_written_only_once_the_host_accepts_them` and
  `a_proposal_cut_or_forged_is_refused_whole` (`collab_proposals_test.odin`).

## Compatibility

- Both ends require the same `COLLAB_VERSION`. Hello carries the pinned revision, a project
  source digest and a hash of the names and type layouts of the World tables. A mismatched
  editor cannot receive the scene or join the host's game. Use matching engine versions.

## When the host changes scene

Only the host replaces the shared scene. Each snapshot has a sequence number per connection.
The host accepts edits from a guest after it acknowledges the latest snapshot in order.

## The host's networked games

While the host shares its scene, its Play always serves the networked game
([networked Play](../../mirai-networking/references/multiplayer.md#networked-play)), even without
online players. The host freezes the starting scene in `.mirai/play/play.scene`.

1. A guest chooses **Join game**. It waits for the host's router to answer, then requests the
   snapshot for the game number in the host's offer (`Play_Scene_Request`).
2. The host replies with the bytes it saved when Play started (`Play_Scene`). A guest that joined
   the session later gets the same bytes and scene ID, even after more edits. An empty reply means
   the game or its snapshot is gone.
3. The guest validates the snapshot and loads it directly into a new Play World in its editor.
   Its editable World, document, history and files stay in place. A reply for another game or a
   cancelled join cannot start Play.
4. The client connects to the session address with the game's port or the port mapped by the
   router. Stop, disconnect, failure or the end of the host's game returns the guest to Edit.
   While joined, a local `play.start` cannot replace or reuse the guest's game. A turn may
   still start its own run.

## Where each one plays

- Each editor plays its own copy: a Play or Simulate is a world of its own, which neither travels
  nor changes anyone's, and nobody else sees it. Edits keep traveling while it plays.
- A guest joins the host's game with **Join game** of its figure's menu or `play.join`, as a
  `multiplayer` client with its own seat and its prediction, and leaves with **Leave game**, Esc or
  Stop. Joining starts from Edit.
- The bar marks each other editor according to where it plays: the network icon in its color if it
  serves a game, in the host's color if it plays the host's, and Play if it plays alone. The header
  of its menu says so (`serves a game`, `plays the game of …`, `plays alone`); `collab.status`
  gives it in `playing`, `serving` and `in_game`.

## Limits

- An editor that restarts for a Build loses the session.
- Only the host's networked game is joined, and a game is seen by whoever plays it: the Play of
  another editor is not shown.
- `collab.status` and the `collab` summary of `engine.status` report role, phase, editors and
  counters.
