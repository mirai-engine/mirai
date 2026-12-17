# Plugin `multiplayer`

Connects the data world with [`net`](networking.md): authoritative server, client prediction, and
rollback (`plugins/multiplayer/runtime`; `import multiplayer "plugins:multiplayer/runtime"`,
`wire "mirai:net"`). Shares only [`core` tables](#what-another-library-simulates) with physics.
`Net_Session` is `@(storage,life="world_host")` (outside `World`, survives rollback; fetched outside
the loop via `host.app_world_storage(app, world, Net_Session)`). Types and defaults: `types.odin`.

## What the game declares

The generator builds the protocol catalog identically at both ends (verified by handshake hash).

- **Entities (`Replicate`):** First replication captures `Pose` (1 mm pos, 15-bit quat, scale,
  parent, persistent `Id`, `scene.Prefab_Instance`, [sections](#sections), `off`/`absent`/`disabled`
  bits), `Motion_State` (if `core.Motion`), `Move_Input` driver (if `input.Move_Input`), and all
  `@(component,replicated)` components (enabled or disabled).
- **Dynamic types:** Each distinct set composes a protocol type from creation's fragment list
  ([types](networking.md#protocol-and-descriptors)). Removed components travel as `Pose.absent`;
  never-seen ones widen the type in place (`object_retype`, keeping the replica and holder).
  `Each`-simulated entities replicate creation only.
- **Tags & visibility:** `replicated="owner"` (owner only), `replicated="others"` (non-owners),
  `replicated="object"` (auto-replicates without `Replicate`: `Server`, `Always`). `local` skips
  a field; `precision`, `bits`, `min`, `max` pick serializers. `single` components (`Sky`, `Sun`)
  omit `Pose.off`.
- **Disabled entities:** Server `core.Disabled` keeps the object alive (`Pose.disabled`, consumes
  `max_objects`/`state_words`); updates pause until re-enabled while scope tracks position.
  `scene.Section_Held` on server ends the object; client respects its own `Section_Held`.
- **Spawning & references:** Clients resolve replicas by scene `Id`, `scene.spawn` (`transient`,
  deferred via `scene.Prefab_Pending` if unread), or empty entity. Unresolved `Entity` refs strip
  their component (`Joint` stays unanchored) until the target arrives.
- **Tuning & scope:** `update_hz` staggers publish turns; `simulation` (`Server`, `Lent`, `Each`),
  `audience` (`Near`, `Always`, `Owner`), `predict`, `radius` (extends `Near` without grid
  rebuild). `Visibility` (`mask` on entity, `sees` on `input.Seat`) filters on table change only.
- **Network parent:** Closest ancestor with `Replicate` (recomputed on `core.Hierarchy`/`Replicate`
  layout change); child inherits parent visibility and spawns after it.
- **Limits:** Exceeding `COMPONENTS`, `MAX_STATE_WORDS`, or `wire.TYPE_CAPACITY` reports
  `net.object`; unserializable component/message blocks session open (`net.protocol`).
- **Collections:** `multiplayer.Collection(Item, capacity)` gives fixed `u32`-id slots (0 = empty,
  no alloc); `collection_set` returns `Invalid` (id 0) or `Full`. Mutate via `core.get`/`core.add`.
- **Messages:** `@(net_message)` (server-sent; `from="client"`, `from="owner"`, `reliable` streams
  any size). Send with `multiplayer.send(&outbox, val, about?, to?)` (returns `false` during
  `Net_Outbox.replaying`). Read via `core.Inbox(T)` (`core.Message(T)`), filled in
  `net_tick_head`. Client holds entity-targeted messages until the replica reaches that tick
  (`Server_Object.said`). `Net_Outbox` (`transient`) retains queued/backpressured `Full` reliables
  across rollbacks; other failures report `net.event_send`.
- **Settings (`Net_Settings`, 0 = default):** `max_clients` 32, `max_objects` 1024, `timeout` 10 s,
  `connect_timeout` 5 s, `view_radius` 128 m, `port` (`DEFAULT_PORT`), `absent_seconds` 300 s (<0
  none), `rewind_entities` 64, `sync_test` 0, `max_resimulate` 0.3 s, `resimulate_budget` 1 s/s,
  `critical_ticks` 0.5 s; tolerances: pos 0.05 m, vel 0.5, rot 0.07 rad, scale 0.001. Invalid
  port or field reports `net.settings`.

```odin
import multiplayer "plugins:multiplayer/runtime"
import "mirai:core"
import "mirai:std/base"

@(component, replicated)
Inventory :: struct {items: multiplayer.Collection(u32, 16)}

@(net_message, from="client", reliable)
Use_Item :: struct {id: base.Entity_Id, slot: u32}

@(step="fixed", loops="game")
on_use :: proc(
    inbox: core.Inbox(Use_Item),
    outbox: ^multiplayer.Net_Outbox,
    inv: ^core.Table(Inventory, .Write),
) {
    for msg in inbox.items {
        if row, ok := core.get(inv, msg.about); ok {
            _ = multiplayer.collection_set(&row.items, msg.value.slot, 1)
        }
        multiplayer.send(outbox, msg.value, about=msg.about, to=msg.sender)
    }
}
```

## What another library simulates

Shared `core` tables (single writer each):

- **`core.Pose_Target` (net writes):** Pose, velocities, monotonic request counter. Predicted omits
  `follow` (snaps on correction); interpolated sets `follow` (kinematic body pushes contacts).
  Physics consumes at tick start (`physics_pose_targets`); free transforms use
  `core.pose_targets_place`. Same-frame corrections chain from the last request (`replica_now`).
- **`core.Motion` (physics writes):** Velocities, COM, and `island` (drives criticality grouping).
- **`core.Simulation_Hash`:** Enabled via `core.Sync_Check` when `sync_test > 0`.
- **Physics & bridges:** `Collider`, `Joint`, `Joint_State` replicate directly
  ([joints](../../mirai-physics/references/engine.md#for-networking-and-saves)).
  `destruct_multiplayer` ([fractures](../../mirai-physics/references/engine-destruct.md#network))
  and `terrain_multiplayer` ([terrain](../../mirai-world/references/terrain.md#network)) use
  [operation journals](#operation-journal). `behavior` runs server-only via `Animation_Played`
  ([minds](../../mirai-world/references/behavior.md#minds)).

## Operation journal

`Journal` (`journal.odin`, per-world host storage) networks deterministic library ops (fractures,
terrain digs). Library supplies `Journal_Op.body` + region/checksum and applies handed items.

- **Order & replay:** Server sequences ops per `Journal_Key` reliably; clients apply at server
  tick (`journal_due` / `journal_result`). Entries record first-applied and done ticks so rollbacks
  replay exactly once without `World` cursors. Late ops request `rewind`.
- **Prediction:** Client applies locally and sends `journal_ask`; server holds until its tick
  (`journal_asks`), accepts or rejects (`journal_refuse`).
- **Parts & resync:** Checksum mismatch, gap, or refused/expired prediction requests region/base
  parts (`journal_resync` with `since`); server also offers bases on join (`journal_offer`).
  `journal_serves`/`journal_part` LZ-compresses and streams on `JOURNAL_CHANNEL` (bounded by
  `JOURNAL_QUEUE`), ordered among ops via `Net_Journal_Part`. Retries wait `JOURNAL_ASK_TICKS`.
  Scene replacement clears the journal (`journal_world`).

## Authority and players

- **Roles:** `authority_follow` syncs [`core.Network`](../../mirai-core/references/core.md#network)
  (clearing `core.Remote` on role change) and marks `core.Remote` on lent server objects and
  unpredicted client replicas. Gameplay gates authority with `core.owned`.
- **Seats & identity:** On connect, client sends one `Net_Player` (128-bit secret from persisted
  `Net_Identity`, or per-world with `--new-player`/`Open_Request.new_player`); empty or duplicate
  closes with `Denied_Player`. Server seats it in a replicated (`Always`, `core.Keep`)
  `input.Seat` (`remote`) with a server-only `Net_Seat{connection, player}` holding only the
  SHA-256 hash; `input` knows no connection or player.
- **Absence & reconnect:** Disconnect disables the seat (`core.Disabled`, `Seat_Absent`) for
  `absent_seconds` (unlimited in loaded saves); same secret reclaims it (preserving game-disabled
  state); live duplicate kicks old connection with `Replaced`. `multiplayer` never destroys player
  bodies; `spawn` (`Seat_Body` / `spawn_seat_bodies`) or game code owns their lifetime.
- **Ownership & input:** Body owner is its driving seat's connection (`owner_of`, tables resolved
  once per publish in `Owners`); connection view tracks owned bodies, not seats. `Seat.body`
  replicates so every client knows each seat's body. Clients create no local seats (`input_seats`);
  they play at their owned replica (local slot 0) while `client_seats` marks others `remote`.
  Clients evaluate contexts/bindings locally and send actions (never devices) to the server, which
  derives edges; driven bodies replicate `Move_Input` so locomotion matches on both ends.
- **View as input:** `input.Seat_View` (where the seat's camera looked as the tick began, from
  `input.Slot_Views` that `camera_blend` writes) travels in `Remote_Actions` with the actions, is
  kept in `Taken` and runs again in corrections: `camera_drive` moves bodies by it and `inp.aim`
  aims from it (its `eye` is where the camera was from the body) on every end, never by this
  end's camera transforms.

## Opening and closing

`net_begin` (`input`, `begin`) opens from `Session_Request.open`, else `app.launch` flags
([plugin arguments](../../mirai-core/references/host.md#plugin-arguments)): `--server [port]`,
`--dedicated`, `--invite [lan]`, `--connect <invite|addr>`, `--new-player`, `--until-empty`,
`--status <file>`, `--status-ticks <n>`, `--latency <ms>`, `--jitter <ms>`, `--loss <pct>`. Bad
flags or `--server`+`--connect` exit `host.PLAYER_USAGE`.

- Switches to real time (`host.app_real_time`), holds client input scripts (`app.script_hold`)
  until joined, logs status/disconnect reasons, and exits `PLAYER_NET` on bind/join failure or
  headless disconnect (`--until-empty` exits normally when empty).
- `--latency`/`--jitter`/`--loss` wrap the socket in [`Conditioner`](networking.md#transport)
  (ping = `2 * latency`). `--status` logs tick-aligned session + object snapshots (`rtt_ms`,
  `sent`, `received`, `problems=`).
- **Entry modes:** Direct (`--server`/`--connect <addr>`) or invitation (`--server --invite` ->
  `invite_code(session)` once the router answers). `--invite lan` skips router mapping.
  `invite_give` injects a key without mapping. Keys are zeroed on close. Only servers may
  `save` (clients return `Unavailable`).

### Installed matches

A shipped multiplayer build reads `mirai.play` at its root (game and release IDs in hex, then
`host:port#hub_key_hex`, one line each). Host storage `Match_Launch` caches the build and
transfers one pending request across a player restart. The original scene path must outlive
frame scratch. The launcher passes an invite by private stdin (`--match-stdin`). The
`--game-id` and `--release-id` arguments bind admission to the installed version.
No Kai device secret goes into the game.

`Match_Menu` is transient world storage. Only world fields support writable UI bindings.
`match_menu_step` runs during pause, consumes the action and kick flags, then refreshes the
roster. Use the full generational connection as the list key. The host checks that handle
before disconnecting anyone, even when a slot was reused since the click. Keep navigation
and screen ownership in the game's `.ui`.
See [match screens](../../../../docs/game/networking/matches.md).

The launcher uses `mirai-play/2` Inspect to confirm an open public match and fetch its game, release
and match IDs without disclosing routes or reserving a ticket. It downloads the target of
that signed release only after confirmation. Play Join checks admission again. Code copying
is explicit. A friend invitation stores only the token, so the launcher reconstructs the
full join code using its pinned server. An alias in a pasted code is accepted for the same
hub key. The launcher and the game each dial their own configured address. See
[deployment](../../mirai-kai/references/server.md#deployment).

## Scene change

- **Server:** Ends prior world objects (detached), keeps connections/`Keep` seats/`Remote_Inputs`,
  holds connections ([scope](networking.md#replication)), sends reliable `Net_World`. On
  `Net_World_Ready`, releases connection and emits `Entered`.
- **Client:** Calls `scene.request` if not already in that scene, drops replicas/history, and
  acknowledges. Missing scene disconnects with `Scene_Missing` (`net.scene`). Local scene swap
  while synced reports `net.scene`. Stale `Net_Link`/`core.Remote`/`core.Pose_Target` are stripped.
  Cross-world game messages are discarded. Loading a server save triggers a scene change.

### Sections

Replicas in `scene.Scene_Reference` sections replicate only to clients that loaded them.

- Entity joins host groups ([groups](networking.md#replication)) for its owning section plus any
  non-enclosing overlapping sections whose boxes contain it; exceeding `OBJECT_GROUPS` or
  `Net_Settings.replication.groups` reports `net.sections`.
- Clients report loads/unloads via `Net_Section`. Replicas bind the section's `Id` when loaded,
  else spawn an un-ID'd copy (`scene.spawn_member` -> prefab -> empty) and swap on load.
- Server state wins: `Net_Gone` (`scene.section_gone`) removes scene entities destroyed or moved
  out of a section on clients that loaded it.

## Networked Play

`plugins/multiplayer/editor` implements `Play_Provider`
([extensions](../../mirai-editor/references/extensions.md#a-plugins-game-and-player-processes),
[editor](../../mirai-editor/references/editor.md#networked-play)).

- **Play menu:** Network selects Listen (Play serves) or Dedicated. The latter starts a separate
  `mirai-player --attached --dedicated --server <port> --invite lan` with no tile or local seat.
  The editor validates the invitation from stdout before starting client 1 on the server's
  frozen scene. Edits made during startup stay in the document for the next game. The editor
  maps the port only for a shared session. Stop, a failed launch or server exit ends the group.
  A slow server can be stopped with Escape. Losing an extra client leaves the game running.
- **Online players** (`play.start` with `online`, `ping_ms`) or shared hosting write
  `.mirai/play/play.scene`, open a server on the first free port from `Net_Settings.port` with an
  invite key, and launch `mirai-player` per online client over `127.0.0.1` (`--latency` = ping/2)
  using the editor library. `play.network.status` exposes `Net_Play` and `invite`, and the
  session of the run of the call (or of `player` N of a turn): links, rollbacks and the recent
  corrections of `Net_Session.diagnostics` (`diagnostics.odin`). Those rings are fixed, live in
  the session outside the `World` (no copy carries them, a rollback keeps them) and note without
  allocating: each state that differs (`replica_differs`) and each rollback (`client_rollback`).
- **Agents & guests:** Each in-process run opens its own `Session_Request`. Agent servers and
  loopback clients wait `NET_PLAY_STEPPED_TIMEOUT` between steps. Each extra client uses a
  fresh identity. A collaborator's `play.join` uses the normal profile and timeouts in the
  guest editor. It loads the [host
  snapshot](../../mirai-editor/references/collaboration.md#the-hosts-networked-games) into its own
  client World without opening a player process.

## The tick

```text
input  -1000     open net; apply datagrams; compare/rollback predicted; adjust client clock
input   -800     client: rewind to oldest library Net_Rewinds tick and replay
fixed -100000    push Net_Connections & core.Net_Messages; server: remote inputs; client: snapshot
                 World & place interpolated replicas at display tick
fixed  100000    publish dirty/due objects; host sends
frame  -10000    client: decay Draw_Offset correction smoothing
late   100000    host send/receive; status output
```

- **Clock:** `net_begin` feeds `Time.tick` + `Frame_Time.accumulator` to
  [`clock_advance`](networking.md#time-and-inputs) and sets `Frame_Time.dilation` (-1 until synced;
  0 on close; never dilated under `step=true`). Server `core.Clock` travels with ticks; client
  requests it via `core.Clock_Requests` (game requests on client report `core.clock_network`).
- **Paused games:** Caller invokes `pump` each frame to keep sockets alive, mark server clock
  paused, and buffer events up to `PENDING_EVENTS` (overflow: `Net_Stats.events_dropped`,
  `net.events_pending`).
- **Server publishing:** Dirty stamps/layouts, moving motion + rest transition, `Pose.off`,
  owner/priority/scope updates go on turns; frame-full items retry next turn. Client actions arrive
  as `Remote_Inputs` (`multiplayer.remote_input` -> `input.seat_receive`; `Repeated` holds buttons
  without repeating taps/mouse; overflow reports `net.input_axes`), plus wrapped look +
  `look_behind` (`remote_look` in `server.odin`) and `Clock.display` (`Remote_Input.view`).
  `phys.Collider` replicates whole; unresolved `Entity` refs suspend `Joint`/re-evaluate on bind.
- **Client replica modes (`replica_wanted`):**
  - *Simulated here:* `Each` or `Held` (no `Pose_Target`, no correction).
  - *Predicted:* Driven body, same `core.Motion.island` or swept-bounds reach within
    `critical_ticks`, `Replicate.predict`, or predicted spawns (past `predicted_capacity`:
    `net.predicted`, stays interpolated).
  - *Interpolated (`follow`):* Shown at `clock_interpolation_tick` minus per-replica delay (the
    cadence of its states less one, kept across a jump); pose, components, and `Move_Input` match
    one tick (`replica_show`). Kinematic body overrides local manipulation while interpolated.
    Without a replicated velocity a state takes the one from the state before, none when it moved
    past `SNAP_DISTANCE` (a `Transform` written without `core.place`).
  - *Timeline switch (`replica_switch`):* Turning predicted rewinds to newest server state; turning
    interpolated places at display tick; both fade via `Draw_Offset` (`SWITCH_HALF_LIFE`).
- **Prediction & rollback:** Per-tick incremental `World` ring copy (dirty tables/rows/storages;
  `physics_state_copy_kept`). Mismatch past `Net_Settings` tolerances replays via
  `host.app_world_replace` + `host.app_tick_replay` within `max_resimulate` and
  `resimulate_budget` (OOM: `net.rollback`). Too old/over budget calls `replica_place_now`
  (`unverified`) and drops old records. Library rewinds use `multiplayer.rewind(&rewinds, tick)`.
- **SyncTest (`sync_test > 0`):** Re-runs recent ticks on input alone, hashing tables + physics;
  divergence reports `net.sync_test` and restores live world.
- **Game rules:** `fixed` steps must depend only on `World` + `Input`; external sinks must skip
  when `core.Time.resimulating` ([`Time`](../../mirai-core/references/core.md#core-storages)); gate
  decisions with `core.owned` (or `core.Network`/`is_server`/`is_client`).

## Predicted spawns and input delay

- **Predicted spawns:** In `fixed`, mark entities spawned on both ends with
  `multiplayer.predict_spawn(&spawns, e, seat)` (or `predict_kept` for library-owned entities).
  `spawns_take` assigns deterministic `spawn_id` (connection, tick, kind, per-kind index) and
  `Predicted_Spawn` on client. Server replica adopts by `Id`
  (`replica_adoptable`/`replica_adopt`), surviving rollbacks (`replicas_relink`/`spawns_settle`);
  unconfirmed ones expire after history.
- **Input delay:** Client delays local seat actions by clock input delay
  (`Net_Settings.replication.input_delay`), submitting immediately so tick runs less ahead.
  Delayed seat uses `input.seat_receive` (`net_input_take`/`net_input_delay`), matching server
  edges. `Taken.delay` preserves delay across rollbacks; `Input_Packet.look_behind` aligns
  `remote_look`. The seat is resolved before camera selection and movement.
- **Relative look:** Each packet carries the cumulative `Look_Action.Look` vector modulo
  2³² in units of 1/1024. The server takes the difference once, including motion from late
  packets without repeating their other actions. An owner-only `Look_Cursor` follows the
  driven body. Replay consumes the difference from its restored value, including for games
  that read the seat directly and keep their own camera angles.

```odin
@(step="fixed", loops="game")
fire_projectile :: proc(
    seats: ^core.Table(input.Seat, .Read),
    spawns: ^multiplayer.Net_Spawns,
    cmds: ^core.Commands,
) {
    for row in 0..<core.count(seats) {
        seat := core.at(seats, row)
        if !input.pressed(seat^, .Fire) {continue}
        proj := core.spawn(cmds)
        multiplayer.predict_spawn(spawns, proj, core.entity_at(seats, row))
    }
}
```

## Lag compensation

`rewind.odin`. Server evaluates instant hits at the past `Clock.display` tick the shooter saw
(interpolated targets; predicted targets were seen in the present).

- Client reports `view_behind` per input; server stores `Remote_Input.view` and clamps to estimated
  latency if off by more than `Net_Settings.rewind_tolerance` (`views_corrected`; <0 trusts client
  within `REWIND_SECONDS`).
- `rewind_mark` captures jumps of each marked entity and its ancestors before propagation.
  `rewind_record` saves the propagated `World_Transform` in `Rewind_History` (ring of
  history + 1, cap `rewind_entities`; overflow/OOM reports `multiplayer.rewind`). Zero cost when no
  `Rewind` entities exist. `rewind_pose` interpolates between ticks unless a jump was marked
  (`core.Jumps`; `net_held_jumps` raises the one the holder of a lent object made) or distance
  exceeds `REWIND_TELEPORT`. Nothing moves in the world.

```odin
import pm "plugins:physics_multiplayer/runtime"

net, _ := core.get(net_seats, seat) // multiplayer.Net_Seat: the connection of a remote seat
if tick, ok := multiplayer.rewind_tick(inputs, net.connection, time); ok {
    if hit, hit_ok := pm.rewind_raycast(
        history, physics, rewound, tick, origin, dir, 200, ignore=shooter,
    ); hit_ok {
        // apply server-authoritative damage to hit.entity
    }
}
```

The rays of abilities are judged this way by themselves, hit zones included: the
`abilities_multiplayer` bridge
([network of abilities](../../mirai-abilities/references/abilities.md#network)).

## Delegated authority

`Simulation.Lent` entities simulate on server until lent via
`multiplayer.authority_grant(session, e, conn)` (0 reclaims) or client `authority_request` /
`authority_release`. Holder uploads pose/velocity/components; server applies via `core.Pose_Target`
(no `follow`) and replicates to others.

## Connection events

`Net_Connections.items` delivers `Connected`, `Disconnected` (with reason), and
server `Entered` (ready for world messages, on join and after scene change) once per tick at
`net_tick_head`. Same cadence for `core.Net_Messages`; replayed ticks replay their original
messages.

## Problems

Network steps populate `Net_Session.problems` (`^core.Problems`, nil outside steps);
`Net_Session.stats` tracks counters and `--status` logs `problems=`.

| Area | Problem IDs |
| --- | --- |
| Server object | `net.object`, `net.objects_full`, `net.states_full`, `net.frame_full` |
| Open / settings | `net.protocol`, `net.settings` (`Host.refused`) |
| Client | `net.replicas`, `net.predicted`, `net.snapshot`, `net.rollback`, `net.sync_test` |
| Messages / input | `net.event`, `net.event_about`, `net.event_send`, `net.events_pending`, `net.input_axes` |
| World / clock | `net.scene`, `net.sections`, `core.clock_network`, `multiplayer.rewind` |

## Verification

- `mirai check plugins/multiplayer/runtime`
- Focal unit/integration tests:
  - `mirai test plugins/multiplayer/runtime [file_test.odin] --no-gpu` (key files:
    `publish_test.odin`, `authority_test.odin`, `players_test.odin`, `identity_test.odin`,
    `view_test.odin`, `scope_test.odin`, `world_copy_test.odin`, `correction_test.odin`,
    `rewind_test.odin`, `input_packet_test.odin`, `journal_test.odin`, `switch_test.odin`,
    `timing_test.odin`, `world_test.odin`, `integration_test.odin`).
  - `mirai test plugins/multiplayer/runtime/api_test --no-gpu`,
    `mirai test plugins/multiplayer/editor --no-gpu`,
    `mirai test plugins/destruct_multiplayer --no-gpu`.
- Headless loopback smoke check (`--latency 100` raises `rtt_ms` by ~200 ms; port/protocol errors
  exit `PLAYER_NET`):

```sh
./mirai play templates/game --headless --frames 600 --server --until-empty \
  --status bin/server.status
./mirai play templates/game --headless --no-gpu --frames 300 --connect 127.0.0.1 \
  --latency 100 --status bin/client.status
```

- Optional sweeps/benches: `scripts/bench_compare.py` (`netpublish`),
  `-define:NET_CORRECTION_SWEEP=true`, `--release -define:NET_HISTORY_BENCH=true`.
