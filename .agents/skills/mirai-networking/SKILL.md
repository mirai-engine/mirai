---
name: mirai-networking
description: Multiplayer in Mirai - replicated components, `@(net_message)`, server and clients,
  prediction, rollback, lag compensation, seats, invitations, matches (`multiplayer`), `net`
  (channels, replication) and `transport` (UDP, handshake, congestion, relay, port mapping). Use to
  network a game or to change `net` or `transport`.
---

# Mirai networking

`net` is a standalone library over [`transport`](../../../transport/README.md), the one UDP
transport of the engine: it also imports `std/base`, `std/math` and `std/serial`, and knows
neither the data world nor physics. A replicated object is an opaque game id plus fragments (a
`serial.Schema` type and a pointer to its bytes); its type is the list of its fragments.

- The package is `package mirai_net` (`core:net` already uses `net`); it is imported with
  `import wire "mirai:net"`. It stays in the engine: editor collaboration uses it.
- Game networking is the `multiplayer` plugin (`plugins/multiplayer/runtime`). It does not know
  physics: the two share [`core` tables](references/multiplayer.md#what-another-library-simulates).
  What a library changes by operations goes as an
  [operation journal](references/multiplayer.md#operation-journal): fractures
  (`destruct_multiplayer`) and terrain edits (`terrain_multiplayer`). The player does not know
  the network: the plugin takes its own arguments from `host.Launch`.
- Hosts that know each other by key meet through a [coordinator](../../../net/coordinator.odin)
  both stay connected to: a Kai server for live sessions, the Play service for matches.
  [Invitations](../../../net/invite.odin) carry LAN and public IPv4 alongside direct IPv6.
- A shipped game asks the Play service with `Play_Client` ([play.odin](../../../net/play.odin)).
  Keep HTTP, `kai`, `online` and `cook` out of it: what it asks of an account (`Friends`, `Invite`)
  is decided by `online/service`, with the rules of the launcher. Gameplay goes directly, never by
  a relay. A signed [Match_Ticket](../../../net/ticket.odin) binds one guest session key to the
  host, game, release, match, epoch and expiry. Verify and consume it once during admission. Keep
  direct invite secrets separate.

## Map

- Bitstream, transport, host, connections and security, channels, protocol and types, replication,
  events, authority, clock, interpolation →
  [bitstream](references/networking.md#bitstream-stdserialbitstreamodin),
  [transport](references/networking.md#transport), [host](references/networking.md#host-two-halves),
  [connections](references/networking.md#connections),
  [channels](references/networking.md#channels),
  [protocol](references/networking.md#protocol-and-descriptors),
  [replication](references/networking.md#replication), [events](references/networking.md#events),
  [authority](references/networking.md#authority),
  [clock and inputs](references/networking.md#time-and-inputs),
  [interpolation](references/networking.md#smoothing-and-interpolation-interpolationodin) and
  [known limits](references/networking.md#known-limits)
- The editor's live sessions, which a Kai server introduces and `net` carries between editors →
  [collaboration](../mirai-editor/references/collaboration.md#entering-and-leaving)
- Kai's sync, on streams of the same `transport` →
  [Kai sync](../mirai-kai/references/sync.md#the-connection)
- Opening a host's UDP port (`mapping_start`, `mapping_poll`, `mapping_close`; PCP, NAT-PMP) →
  [API and lifecycle](references/port-mapping.md#api-and-lifecycle),
  [protocols](references/port-mapping.md#protocols) and
  [scope and limits](references/port-mapping.md#scope-and-limits)
- Replicated entities, game messages and collections, session, tick, prediction and correction,
  lent simulation, connection events →
  [what the game declares](references/multiplayer.md#what-the-game-declares),
  [networked play](references/multiplayer.md#networked-play),
  [the tick](references/multiplayer.md#the-tick),
  [delegated authority](references/multiplayer.md#delegated-authority) and
  [connection events](references/multiplayer.md#connection-events); what the network could not
  do → [problems](references/multiplayer.md#problems)
- Lag compensation (`Rewind`, `rewind_tick`, `rewind_pose`, `rewind_tolerance`) and the absolute
  look in the input → [lag compensation](references/multiplayer.md#lag-compensation)
- Networking a library's operations (numbering, order, predictions, parts, what a correction
  replays) → [operation journal](references/multiplayer.md#operation-journal)
- Replicated bodies, `core.Pose_Target` and `core.Motion` →
  [what another library simulates](references/multiplayer.md#what-another-library-simulates)
- Role of this end, replicated seats, player identity and owners per seat →
  [multiplayer.md#authority-and-players](references/multiplayer.md#authority-and-players)
- Scene change with clients, scene on connect, saving on the server →
  [multiplayer.md#scene-change](references/multiplayer.md#scene-change); sections and streaming
  with networking → [sections](references/multiplayer.md#sections)
- Pause and time scale with networking →
  [client clock](references/multiplayer.md#the-tick) and
  [time](references/networking.md#time-and-inputs)
- Player arguments (`--server`, `--dedicated`, `--connect`, `--invite`, `--status`, simulated
  network), port and exit code →
  [multiplayer.md#opening-and-closing](references/multiplayer.md#opening-and-closing); dedicated
  server → [build](../mirai-projects/references/build.md#dedicated-server)
- Replicated fractures →
  [engine-destruct.md#network](../mirai-physics/references/engine-destruct.md#network)
- Networked terrain edits (`terrain_multiplayer`: brush, check and pages, client prediction, base
  on join) → [terrain.md#network](../mirai-world/references/terrain.md#network)

## Workflow

1. Read the relevant section of [networking.md](references/networking.md) or
   [multiplayer.md](references/multiplayer.md) and its `*_test.odin` next to the code.
2. Decide which half of `net.Host` the change belongs to:
   - Simulation half (`Front`) only appends ops to the staging frame.
   - Network half (`Back`: `host_update` or worker) alone touches the endpoint of the transport and
     the canonical state.
   - Crossings go by value in `Op` or `Command`, never by pointer.
3. Update wire writer and reader together, bump `LAYOUT_VERSION` (`net/peer.odin`), and include
   configuration-dependent changes in the protocol hash.
4. Run focal tests and update the reference.

## Invariants

- **One transport:** sockets, handshake, sealing, congestion, relay and port mapping are in
  `transport`, never again in `net`, `kai` or a plugin. It imports only `core:`.
- **Fixed capacities:** after `host_init` they come from `Host_Desc`/`Replication_Desc`. A new
  connection and the first use of a large buffer allocate; replicated traffic does not.
- **Mandatory authenticated encryption:** no connection is unsealed, and `authorize` only decides
  about a key that was proven ([connections](references/networking.md#connections)).
- **Hostile wire input:** read all network bytes with `Bit_Reader` and validate every index,
  type, mask and length before use; invalid packets close the connection with `Protocol_Error`
  without corrupting other connections.
- **Decoupled from simulation libraries:** `multiplayer` never calls physics or mutates its
  internals; they exchange state only through `core` tables (`Pose_Target`, `Motion`, `Remote`,
  `Network`, `Disabled`) and deterministic [operation
  journals](references/multiplayer.md#operation-journal).
- **Generator-owned protocol:** fragments and `@(net_message)` types register in generator catalog
  order (identical on both ends, checked by handshake hash); object types widen in place
  (`object_retype`) without destroying replicas.
- **Repeatable rollback and `Time.resimulating`.** Corrections restore a slot of
  `core.Prediction_History` and replay via `host.app_tick_replay` with `Time.resimulating` set.
  External state (`Net_Session`, `Journal`) survives rollback and replays deterministically.
  Sinks respect `Time.resimulating` and `Net_Outbox` skips re-sending,
  except what an end that is alone or the server sends itself (`Net_Pending`, of the World).
- **Monotonic clocks and smooth timelines:** once synchronized, client simulation and display
  ticks never move backward (bounded dilation, forward-only jumps). A client slows down as far as
  waiting for a server slower than real time, so its input fits the history. Corrections and
  predicted/interpolated switches fade through `Smoothing` without visual pops.
- **Authority and scene boundaries:** players authenticate by secret hash (never raw client IDs);
  `multiplayer` never destroys player bodies or writes `core.Clock` directly; scene replacement
  invalidates all session handles, replicas and journals.
- **Odin test safety:** avoid `testing.fail_now` (aborts Windows test runner without error output;
  use `testing.expect` + `return`).

## Verification

- `mirai test std/serial --no-gpu` (bitstream), `mirai test net [file_test.odin] --no-gpu`
  (deterministic under `transport.Sim_Network`, except loopback UDP). `transport/` is a copy of
  mirai-engine/kai: [change and test it there](../mirai-kai/SKILL.md#change-kai).
- `mirai test plugins/multiplayer/runtime [file_test.odin] --no-gpu` and
  [multiplayer verification](references/multiplayer.md#verification).
- Optional benchmarks: `-define:NET_BENCHMARK=true` (`net`) and `-define:NET_CLIENT_BENCH=true`
  (`plugins/multiplayer/runtime`).
