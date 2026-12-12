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
  or Leave (guest), or `collab.leave`, and the scene stays as it is. `--share` and `--join` wait
  up to `COLLAB_ASKED_WAIT` for the project's workspace to know its org.
- Hosting and joining require `Edit`, the store the editor started with (`--store`, else the
  machine's), a project with an assets folder that is a Kai workspace of an org's repository
  (`No_Org`) and no open session (`Busy`). `COLLAB_PEERS` editors fit. Joining **replaces** the
  guest's scene.
- **Hosting** records the working copy (`kai_prepare`) and its thread (`Collab_Link`) backs it up
  as this device's head (`ka.backup`: main does not move), asks the server's echo where its UDP
  comes from, and opens the session on its watching connection (`remote.live_open`) with its key
  of the session and its addresses: its network (`address_lan`), what its router mapped
  ([port mapping](../../mirai-networking/references/port-mapping.md), waited for up to
  `COLLAB_MAPPING_WAIT`) or its global IPv6, and what the echo saw. The session lasts as long as
  that connection; a host that no longer writes in the repository ends it.
- **Joining** finds the host's session (`live_list`), stands the working copy on the host's
  revision (`kai_switch`; a job brings the files this machine lacks from the org's server), then
  joins (`live_join`): the server tells the host (`Session_Meet`) and the guest where each other
  is, both send a few datagrams (`live_punch`) and the guest connects with the claim of its device
  key. Phases: `Connecting` (asking the server), `Updating` (the switch), `Syncing` (the scene),
  `Joined`.
- **The guest's own edits.** What it changed and did not commit stays in the change it had (Kai's
  operation log keeps it; `kai.undo` once out of the session takes it back): `kept` of
  `collab.status` names it and a notice says so. No three-way merge happens on joining.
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

- `collab_invites.odin`. A host's Session popup lists under MEMBERS the other members with a role
  in the repository (read again once the team's view moved), each with Invite: one click sends a
  note through the org's server (`remote.note`), which reaches the editors of that member
  connected to the server; one that reaches none says so. It reads Invited until the member
  declines (Declined, and Invite again); offers last as long as the host's session.
- Each frame the editor takes the notes the team's watch received
  ([Kai in the editor](kai.md#team)) into `Collab.invites`, dropping those whose sender is no
  member of the org: one invitation per sender, the newest, up to `COLLAB_INVITES`. While one
  waits the Session button shows an accent dot in place of the green one, and the popup lists
  INVITATIONS (who invites, to which repository) with Accept (joins the sender's session; a
  refused join keeps the invitation), Decline (tells the sender by note and drops it) and Ignore
  (drops it, telling nobody, blocking nothing).
- Without a session, the popup lists under LIVE the sessions others host of the open repository,
  as the watch read them (`kai_watch_sessions`, again on each `Sessions` event), each with Join.
- `collab.status` gives `sessions`, `members` and `invites`; `collab.invite` offers to a member
  and `collab.answer` answers an invitation, each by a name or at least 4 hex digits of a key.
- Tests: `collab_invites_keep_one_offer_per_sender_and_mark_declines`,
  `collab_invite_answers_move_the_invitation` and
  `the_share_popup_lists_invitations_with_their_answers` (`collab_invites_test.odin`);
  `collab_notes_read_back_and_refuse_what_is_none` (the note's bytes) and a note delivered
  through a server in `editor_kai_publishes_through_the_server_and_a_launcher_clones_it`
  (`kai_test.odin`).

## The project

- The project travels through Kai, not through the session: the guest's working copy stands on
  the host's revision before it enters.
- **What the host changes during the session** reaches the guests through the revision it stands
  on: when its working change moves (a commit, a snapshot), at most once a
  `COLLAB_REVISION_EVERY`, its thread backs it up and opens the session there, and the host sends
  `Project` with that revision. A guest switches its working copy to it once the switch it runs
  ends; what the session gave it in memory stays. What Kai wrote reloads as any file changed on
  disk. A guest's document has no file of its own, so the scene file the host writes does not
  apply its edits a second time.
- A guest's own imports and file changes do not travel to the host as files; the asset files
  edited in the session travel as below.
- Tests: `a_guests_local_edits_stay_in_their_change_as_it_stands_on_the_hosts_revision`
  (`collab_live_test.odin`).

## What travels

- **The whole scene**, once on entering: what `scene.capture` writes, as one message over the
  reliable channel. The guest loads it with `scene.replace`: one that does not fit whole leaves its
  world as it was and ends the session. The files it needs are its working copy, at the host's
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
- **Asset files** (`collab_files.odin`): what changes an asset file in an editor (an agent's
  material, a painted texture, an undo) travels to the others (`file_changed`, `file_set`). A file
  of a stroke still open (`edits.open`) up to `COLLAB_INLINE_MAX` goes with its bytes
  (`File_Inline`): nothing is stored while dragging. Otherwise the sender puts it in its store and
  `File` carries its path, address, size and whether it is there; the others ask the sender for
  the chunks their stores lack on `CHUNK_CHANNEL` (`collab_chunks.odin`: `Get` of up to
  `COLLAB_CHUNK_ASK`, answered by `Data` as the sender's store keeps them, checked against their
  addresses), so a file of any size travels. An end serves only the chunks of files it told of
  (`Collab_State.served`); a chunk it does not serve is answered as lacked. The host takes a file
  once it has it whole, writes it with its step, records who changed it ([authors](kai.md#authors))
  and passes it on; a guest keeps it in the memory of its registry while it is in the session and
  forgets it when it leaves. To whoever enters, the host sends after the scene the files its
  registry holds. `fetching` of `collab.status` counts those on their way; one whose sender left
  or did not serve it is told.
- Tests: `a_guest_the_server_introduced_joins_directly_and_files_travel_as_chunks` and
  `a_reader_edits_nothing_and_a_revoked_guest_is_let_go` (`collab_live_test.odin`).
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

## Compatibility

- The handshake carries `COLLAB_VERSION`. The Hello carries the world layout: a hash of
  `COLLAB_VERSION` and of names and sizes of the `World` tables.
- If the layout differs, the host refuses the Hello (`Denied_Version`) and the guest's session
  ends saying to build its editor, whose files are the host's revision by then, and join again.

## When the host changes scene

If the host replaces its document (open, new scene), it sends the new scene to the guests; if a
guest replaces its own, its session ends.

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
