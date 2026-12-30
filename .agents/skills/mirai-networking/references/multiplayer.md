# Plugin `multiplayer`

Joins the world with [`net`](networking.md): the server decides, clients predict and go back to
correct. Import `multiplayer "plugins:multiplayer/runtime"`. `Net_Session` lives outside the
`World`, so a rollback does not touch it. Guides: [networking](../../../../docs/game/networking.md),
[players](../../../../docs/game/networking/players.md),
[messages](../../../../docs/game/networking/messages.md) and
[matches](../../../../docs/game/networking/matches.md).

## What the game declares

- **Entity:** `Replicate`. It carries its pose, its velocities, the `Move_Input` of what drives it,
  and each `@(component,replicated)` it has, now or later. Who sees it and how often are fields of
  it (`types.odin`), which a `server` step of the game may change in play (it is `shared`).
- **Component:** `replicated`, or only for its `"owner"` or the `"others"`. `"object"` replicates
  the entity by itself. The tag `local` leaves a field out; `precision`, `bits`, `min` and `max`
  make it cheaper. An entity carries at most `COMPONENTS` of them (`net` `MAX_FRAGMENTS`, less its
  pose, motion and driver).
- **Disabled** on the server disables the replica and keeps it. Its pose, motion and driver wait
  until it is on; its components go on. An entity held by its section is ended.
- **Presentation.** `Pose.hidden` mirrors `render.Hidden` without a fragment or a type change. A
  client takes it when the server changes it: a local hide stays in between. Of a predicted
  replica, the change is compared with what its tick had (`Correction_Field.Hidden`).
  A new replicated component takes its declared defaults before the wire fields. Existing rows
  retain their local fields. `Audio_Source` sends playback, bus, spatial mode and parameters.
  A nonzero `start_tick` anchors a source at the current pitch: a loop joins in phase, and a
  one-shot past its end is `ended` without a voice. A `Particle_Emitter` sends the asset, preset,
  active and loop flags and its latest trigger: `burst_seq`, its `burst_kind` (a start, a restart
  or a burst), `burst_tick`, and `cycle_tick`, where a cycle without loop began. Every client, also
  one that predicts the entity, plays a trigger newer than the last its clock took, unless it is
  older than `TRIGGER_RECENT`; its own are in the clock already. Multiple triggers between updates
  coalesce. Clocks and bindings stay local.
- **Shown tick.** What measures from a replicated tick (a clip, a sound, a trigger) uses
  `core.tick_shown`, the tick of the server the replica is shown at (`Pose_Target.behind`), never
  `Time.tick`: an interpolated replica is in the past, and what hangs from it with it.
- **One-shots.** `multiplayer.play_sound` sends an unreliable `Cue_Net` from a server step.
  Optional `at` is in metres with centimetre precision. Volume and pitch each span 0 to 2.
  `about` limits recipients to observers of that replica. Set `skip_owner` for a sound its seat
  or driver predicted. A listen host shares the inbox path. Replay neither sends nor plays it.
  `audio.play` and marker sounds stay local.
- **How a client makes it:** by the `Id` of the scene, by its prefab, or empty. A component with a
  reference to an entity that has not arrived waits for it.
- **References.** An `Entity` field that names a part of a replicated entity (the mesh below a
  body) travels as that object and the names of the path down to it (`references.odin`), and each
  end finds its own part. When nothing here has the name, a row whose own field names something
  alive without an object stays, as its scene or prefab placed it, and takes its other fields. One
  that names something made in play that neither replicates nor hangs from what does is
  `net.reference` on the server.
- **`Collection(T,capacity)`:** a list of fixed slots by id, which sends only what changed.
- **Message:** `@(net_message)` with one
  [direction](../../mirai-core/references/generator.md#attributes); `multiplayer.send` and
  `core.Inbox(T)`. A client gets one about an entity when its replica reaches that tick. A replay
  does not send again.
- What does not fit is a [problem](#problems), and `Net_Settings` has the limits and tolerances.

## What another library simulates

Physics and network only share tables of `core`:

- `Pose_Target` (written by the network): places a predicted body, or makes an interpolated one
  follow, which pushes what it touches.
- `Motion` (written by physics): velocities and which bodies move together.
- What a library changes by operations goes through the journal:
  [fractures](../../mirai-physics/references/engine-destruct.md#network) and
  [terrain](../../mirai-world/references/terrain.md#network).
- [Minds](../../mirai-world/references/behavior.md#minds) run only on the server.

## Operation journal

`Journal` (`journal.odin`) carries deterministic operations of a library (a dig, a break) instead of
their result.

- The server gives them an order and each end applies them at their tick, once, also through
  rollbacks. One that arrives late asks to go back.
- A client can apply its own first; the server accepts or refuses.
- When a checksum differs or something is missing, that part of the state is asked whole. Whoever
  joins gets a base.
- A change of scene empties it.

## Authority and players

- **Who decides:** a step asks `core.owned`
  ([network](../../mirai-core/references/core.md#network)), or carries `server`.
- **A player is a seat** (`input.Seat`) that replicates; that of a connection has a `Net_Seat`,
  which only the server has. The client proves who it is with a secret kept in its profile, and the
  server stores only its hash. Every end has the name and `away` of each player, those at a listen
  host too, in `Seat_Player`, on the same seat.
- **Leaving** disables the seat for `absent_seconds`, and the same secret takes it again. The
  network never destroys the body: that is of `spawn` or of the game.
- **The owner of a body** is the connection of the seat that drives it.
- **Clients send actions**, never devices, plus where the camera looked (`input.Seat_View`). Aiming
  and moving use that view on every end, never the transform of a camera.
  Missing ticks repeat held actions. A late release stops the repeat until a fresh sample
  arrives. Late presses never start an action.

## Opening and closing

`net_begin` opens by `Session_Request.open` or by the arguments of the player: `--server [port]`,
`--dedicated`, `--invite [lan]`, `--connect <invite|address>`, `--new-player`, `--until-empty`,
`--status <file>`, `--latency`, `--jitter` and `--loss`
([arguments](../../mirai-core/references/host.md#plugin-arguments)).

- A networked run is in real time, and an input script waits until it has joined. Failing to open or
  to join exits with `PLAYER_NET`.
- Without a renderer the port opens once the launch scene is loaded and ready, so a server that
  answers has its world. A client gives up after `connect_timeout`: start it once the server says
  its port, as `mirai play test --packaged` does.
- `--invite lan` does not touch the router. The ping is twice `--latency`.
- Only the server saves.

### Installed matches

A shipped game reads `mirai.play` beside it (game, release and hub). The launcher passes an
invitation by stdin, never by argument, and no secret of Kai enters the game. It looks at a public
match before downloading its release and checks again when joining. `Match_Menu` gives the screens
their data and runs in pause; the key of a player in its lists is the whole connection, so an old
click never kicks whoever took its slot ([screens](../../../../docs/game/networking/matches.md),
[deployment](../../mirai-kai/references/server.md#deployment)).

The worker of an online match ([online.odin](../../../../plugins/multiplayer/runtime/online.odin))
takes one request at a time, the lease first. What a host asks about its friends
([friends.odin](../../../../plugins/multiplayer/runtime/friends.odin)) waits its turn there, and its
failure never touches the lease.

## Scene change

The server ends what was in the world, keeps connections and seats, and names the new scene. Each
client loads it and answers, and only then sees objects (`Entered`). A client that lacks it leaves
with `Scene_Missing`. A client does not change scene by itself (`net.scene`). Loading a save is a
change of scene.

### Sections

What is in a section goes only to clients that have it loaded, or to a section its box crosses. An
object can arrive before the section and takes its place when it loads. What the server destroyed or
moved is also removed there. An entity in too many sections is `net.sections`.

`Net_Gone.section == 0` names the root. As the session opens and at each scene replacement (a
loaded save too) the server compares the world with the document of the scene: what it lacks is
gone already, and the rest it follows through the Id table. It broadcasts removals and sends the
accumulated list when a client acknowledges that world. This also covers entities without
`Replicate`. A scene without a document (of the editor) counts from what the world has then.
Runtime spawns are outside the list. A removal keeps the prediction history: the client remembers
it (`GONE_KEPT`) and takes the entity out again of the older copies a correction restores.

## Networked Play

The Play selector starts a listen server in the editor or a dedicated one apart, and one more
process per client, on a frozen copy of the scene
([editor](../../mirai-editor/references/editor.md#networked-play)).

- `play.start` takes `online` and `ping_ms`. `play.network.status` gives links, rollbacks and the
  last corrections with the field that differed: start there when something jumps.
- The peers of a scenario or of a turn (`Open_Request.stepped`) count the time of their session and
  of their link in the ticks `play.step` runs, and real time only between steps.
- The router is touched only for a shared session. A guest of Kai Live plays in its own editor,
  without another process.

## The tick

```text
input    receive, compare with what was predicted, go back and replay, adjust the clock
fixed    first: connections, messages, remote inputs; client: snapshot, show the others
fixed    last: publish what changed
frame    fade corrections
late     send and receive
```

- **Clock:** the client follows that of the server, pause and scale included. A game that pauses
  keeps its sockets alive.
- **On a client an entity is** simulated there (`Each`, or lent to it); *predicted* (what it drives,
  what touches it or soon will, and its predicted spawns); or *interpolated*, a bit in the past,
  with pose and components of the same tick. Changing between the last two fades.
  A remote driver with `Move_Input` stays interpolated even on the same platform unless
  `Replicate.predict` is set. Swept bounds still predict loose bodies. Locomotion quantizes yaw,
  facing and movement velocities to 0.001 so rounding the look does not continually rewind it.
- **A state that confirms** what was predicted at its tick writes nothing (`components_known`): the
  present is ahead of it. What names nothing here yet is not compared. A component that waits for a
  reference to an object leaves the replica until it arrives.
- **Correction** restores a prediction slot and repeats the fixed ticks after the server tick.
  Past the budget of time it places the entity where the server says. A real-time client catching
  up at the frame time clamp drops its replay credit and earns it again on shorter frames.
  The ring shares unchanged tables and storages and saves sparse row changes against a common
  layout. Stamps capture local writes and structural changes too. `Replicate.predict` selects a
  simulation timeline and does not filter history. Device input and streaming sources come from
  each tick's slot.
  A new scene resets the ring. Across a section topology or readiness change, a resolved
  reference or a replaced content generation the client takes the server state in the present.
  A first load keeps the ring. Replay sees only work available at its recorded generation.
- **What a `fixed` step owes to this:** depend only on the `World` and its input, and guard what
  leaves the world with `Time.resimulating`
  ([Time](../../mirai-core/references/core.md#core-storages)). `sync_test` runs the last ticks again
  and reports `net.sync_test` on a difference.

## Predicted spawns and input delay

- `multiplayer.predict_spawn(&spawns,e,seat)`, in a step that runs on both ends, shows a projectile
  at once. The one of the server adopts it; one that nobody confirms expires.
- With input delay the seat gets its actions late, the same on both ends.
  Analog axes use the wire step of 1/1024 on both ends before movement is simulated.
  A body camera shows queued look immediately. Its simulation still takes the delayed sample.
- The look travels as a sum, so a lost packet does not lose the turn. Each end tracks
  the sum it consumed locally. Only simulation-imposed turns replicate back to the owner.

## Lag compensation

The server judges an instant hit at the tick the shooter saw.

- Weapons of [abilities](../../mirai-abilities/references/abilities.md#network) do it by themselves,
  hit zones included.
- By hand: `Rewind` on the target, `multiplayer.rewind_tick` for the tick, `rewind_pose` for where
  the target was and `phys.raycast_at` for a ray at that pose. **`raycast_at` sees that entity
  alone**: cut the distance first with a ray of the world, or shots cross walls
  ([guide](../../../../docs/game/networking/lag-compensation.md)).
- Nothing moves in the world, and a teleport is not interpolated. What the client says it saw is
  accepted within `rewind_tolerance`.

## Delegated authority

With `Simulation.Lent` the server lends an entity (`authority_grant`, or on request) and its holder
uploads it.

## Connection events

`Net_Connections` gives `Connected`, `Disconnected` with its reason, and `Entered`, when it is ready
for the world, also after a change of scene.

## Problems

`net.*` and `multiplayer.rewind`, with the setting to raise. `play.network.status` and `--status`
list them. `net.inputs_early` names a player without control: its inputs come before the history.

## Verification

- `mirai check plugins/multiplayer/runtime`.
- `mirai test plugins/multiplayer/runtime [file_test.odin] --no-gpu`, its `api_test`,
  `plugins/multiplayer/editor` and `plugins/destruct_multiplayer`.
- Real loop, without a window:

```sh
./mirai play templates/game --headless --frames 600 --server --until-empty \
  --status bin/server.status
./mirai play templates/game --headless --no-gpu --frames 300 --connect 127.0.0.1 \
  --latency 100 --status bin/client.status
```
