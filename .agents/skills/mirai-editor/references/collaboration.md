# Collaboration

Code: `editor/collab*.odin`. Several editors share one scene over `mirai:net`, without the
`multiplayer` plugin: the **host** owns the files and the order of edits, and **guests** hold the
scene in memory. A session belongs to a repository of a Kai team: only members with a role in it see
it, never outsiders, even if it is public. The server is the coordinator of both ends: it introduces
them and can [relay](../../mirai-kai/references/sync.md#live-sessions).

## Entering and leaving

- Host with `--share [port]`, Session > Host or `collab.host`; join with `--join <host>`, the LIVE
  list or `collab.join` (a name, `name@device`, 4 or more hex digits of the key, or nothing if there
  is one session). Both need `Edit` and a project linked to a team (`No_Org`). Leaving restores the
  guest's local project. The calls return at once: poll `collab.status`.
- **Host.** It refuses unresolved Kai conflicts and backs up its revision, which guests build. If
  the server connection drops there is a grace to return; losing write access closes the session.
- **Guest.** It saves its tabs, closes the local project, builds the host's revision (`Updating`),
  takes the scene (`Syncing`) and can then edit (`Joined`). Admission needs a key of the session
  that its device key signed, from a peer the server introduced. It goes directly, by the server
  while nothing else gets through, and directly again when that works; without any answer it tries
  once more from another port.
- A `Reader` views, selects and plays alone. Revoking access disconnects. Rejoining with the same
  device key takes back the seat and color.

## Invitations between members

The host invites members from the Session popup or with `collab.invite`; `collab.answer` accepts or
declines. Accepting needs the matching project open.

## The project

- A guest works in a private checkout of the host's Kai revision, with assets read from the machine
  store: there is no `assets/` folder nor Kai workspace, so `player.start` and network Play with
  several processes are refused.
- **Trust.** Guests compile their own library and never run binaries from the host, but the host's
  code and tests run on their machine with their privileges: join only hosts you trust.
- **Host rebuilds.** If the layouts of world and session stay, guests build behind the session
  (`updating`) and swap in place. A change of layout or of the asset tree reconnects with new keys
  and a fresh scene. A controlled restart keeps guests waiting up to 90 s.

## What travels

- On entering, the whole scene, then the files the host changed since the shared revision. Only the
  host switches scenes.
- **Edits** go by field, taken from the [journal](document.md#edits-and-undo) by `core.Id`, open
  gestures included. Different fields of one component merge; on the same field everyone converges
  to the host's order.
- Remote edits never enter the local undo: each undoes their own
  ([undo by author](document.md#undo-by-author)). Selections and agent figures travel; selections
  lock nothing and chats stay local.
- **Assets.** Writers may edit existing assets, not delete, move, switch scenes or change settings
  or plugins. The host checks role, path and validity before applying and [credits the
  author](kai.md#authors). Guests write nothing to disk. A sender serves only files it announced,
  and the receiver checks their hashes.

## Proposals of code and imports

- **Code.** An agent in a session calls `agent.workspace` for a detached source folder at the turn's
  revision, and `finish` builds and tests before submitting. An IDE calls `collab.propose` with an
  absolute `folder`, its `revision` and Odin `paths` under `game/` or `editor/`; no generated files,
  links, moves or deletions.
- The host takes proposals one at a time: merges, builds and tests in a detached folder, swaps if it
  passes, and advertises the new revision. Publishing to Kai stays a separate action.
- **Imports** of a guest wait in `collab.proposals` for `collab.review` (`Accept` or `Reject`).
  Those that generate shaders need the host.

## Compatibility

Both ends need the same `COLLAB_VERSION`, revision, source digest and world layout.

## The host's networked games

While hosting, the host's Play always serves a networked game
([networked Play](../../mirai-networking/references/multiplayer.md#networked-play)) from the scene
frozen when it began. A guest enters with **Join game** (`play.join`) into a separate world, without
touching the document. The offer carries the invitation of the game, and the guest also tries the
address at which it reaches the host. The server never carries a game. While
joined, a local `play.start` is refused.

## Where each one plays

Solo Play and Simulate run on a private copy and document edits keep flowing. `collab.status` says
who serves, joined or plays alone.
