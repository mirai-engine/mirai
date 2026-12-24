---
name: mirai-networking
description: Multiplayer in Mirai - replicated components, `@(net_message)`, server and clients,
  prediction, rollback, lag compensation, seats, invitations, matches (`multiplayer`), and the
  `net` transport, handshake, channels and replication. Use to network a game or to change `net`.
---

# Mirai networking

`net` is a standalone library: it imports `std/base`, `std/math` and `std/serial`, and knows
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
- The editor and multiplayer share the [dual-stack route collector](../../../net/routes.odin).
  It deduplicates manual, LAN, observed, mapped and global IPv6 paths. A mapping is a candidate.
  The first authenticated response wins. [V3 invites](../../../net/invite.odin) carry LAN and
  public IPv4 alongside direct IPv6.
- Use native Play Noise over TCP in `net` for service coordination. Keep HTTP, `kai` and
  `cook` out of shipped games. Direct gameplay runs over UDP. A signed
  [Match_Ticket](../../../net/ticket.odin) binds one guest session key to the host, game,
  release, match, epoch and expiry. Verify and consume it once during admission. Keep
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
- Kai's sync, which is its own connection to a team's server over TCP or UDP with a post-quantum
  Noise handshake → [Kai sync](../mirai-kai/references/sync.md#the-connection)
- Opening a host's UDP or TCP port (`mapping_start` with a `Port_Protocol`, `mapping_poll`,
  `mapping_stop`, `mapping_close`; PCP, NAT-PMP) →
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
   - Network half (`Back`: `host_update` or worker) alone touches connections, canonical state and
     sockets.
   - Crossings go by value in `Op` or `Command`, never by pointer.
3. Update wire writer and reader together, and include configuration-dependent changes in the
   protocol hash.
4. Run focal tests and update the reference.

## Invariants

- **Own Odin implementation, fixed capacities:** `net` implements UDP transport and replication
  with no third-party networking library. After `host_init`, capacities come from
  `Host_Desc`/`Replication_Desc`; replicated traffic (including hostile packets) never allocates.
- **Mandatory authenticated encryption:** every connection uses Noise (`NKpsk0` for address or
  invitation, `IK` for identity) + AEGIS-128L with no unsealed mode. An Initiate opens at most
  once, roaming requires an authentic newer datagram, and identities enter `authorize` only after
  confirmation ([connections](references/networking.md#connections)).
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
  Sinks respect `Time.resimulating` and `Net_Outbox` skips re-sending.
- **Monotonic clocks and smooth timelines:** once synchronized, client simulation and display
  ticks never move backward (bounded dilation, forward-only jumps). Corrections and
  predicted/interpolated switches fade through `Smoothing` without visual pops.
- **Authority and scene boundaries:** players authenticate by secret hash (never raw client IDs);
  `multiplayer` never destroys player bodies or writes `core.Clock` directly; scene replacement
  invalidates all session handles, replicas and journals.
- **Odin test safety:** avoid `testing.fail_now` (aborts Windows test runner without error output;
  use `testing.expect` + `return`).

## Verification

- `mirai test std/serial --no-gpu` (bitstream), `mirai test net [file_test.odin] --no-gpu`
  (deterministic under `Sim_Network`, except loopback UDP / `portmap_test.odin`).
- `mirai test plugins/multiplayer/runtime [file_test.odin] --no-gpu` and
  [multiplayer verification](references/multiplayer.md#verification).
- Optional benchmarks: `-define:NET_BENCHMARK=true` (`net`) and `-define:NET_CLIENT_BENCH=true`
  (`plugins/multiplayer/runtime`).
