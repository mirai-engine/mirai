# The `net` package

The library knows neither the world nor physics. Its descriptors are documented in `net/`; this page
keeps the contracts between files.

## Bitstream (`std/serial/bitstream.odin`)

- Going over the end when writing sets `overflow` and drops the rest; copying the writer first is a
  checkpoint to go back to. A reader past the end or out of range sets `error` and gives zeros.
- Never read inside the bounds of a `for i in a..<b`: Odin evaluates them again on each turn.

## Transport

[`mirai:transport`](../../../../transport/README.md) has the sockets, the handshake, the sealing,
the congestion control, the streams and the relay. A `net.Host` owns one of its endpoints:
replication goes in the `Extension` bytes of its datagrams, reliable channels in streams and the
others in messages.

- `Host_Desc.network` is what moves the datagrams: `udp_transport` of a socket (`udp_open_any` binds
  IPv6 and IPv4 at once), or `sim_transport` of a `Sim_Network`, the deterministic one of the tests.
- `Conditioner` adds latency, jitter and loss to a real one (the round trip is twice the latency).

## Host: two halves

`net.Host` cannot move after `host_init`; an invalid description is explained in `Host.refused`.

- **Simulation half:** the calls of the game write a frame that `host_publish` queues, and
  `host_poll` gives what arrived, valid until the next poll.
- **Network half:** `host_update`, or a worker thread, alone touches connections and sockets. They
  cross by value.
- Order of a tick: `host_poll`, simulate, `host_publish(tick)`, `host_update(now)`.
- If the network falls behind, frames merge; if the game does, it stops reading the socket. Nothing
  is allocated.

```odin
import wire "mirai:net"

for command in wire.host_poll(&host) { /* handle it */ }
wire.host_publish(&host, tick)
wire.host_update(&host, wire.host_time(&host))
```

## Connections

Another `LAYOUT_VERSION` or `Host_Desc.version` is `Denied_Version`; another schema or channels,
`Denied_Protocol`.

- **Who:** an invitation carries the key of the server and a secret, and who lacks them is
  `Unauthorized`. Without one, anybody with the address enters, by a key that everybody with the
  protocol knows. Between known identities `Host_Desc.authorize` decides: it is asked more than
  once and only decides.
- A client hears `Connected` after three round trips, and nothing of the game goes earlier.
- **Several addresses** are tried at once and the first that authenticates wins.
- **By key:** `host_coordinate` stays connected to a coordinator, `host_advertise_port` tells it
  where else the host is, and `host_connect_identity` then needs no address. Without one it needs
  the coordinator first: with neither, the attempt ends at once. `host_coordinate` with no key ends
  it and keeps the connections. Both ends name its `Host_Desc.application`.
- **Relay:** if the coordinator allows it, it carries what goes nowhere else, and the direct path
  takes over once proven (`connection_stats(...).relayed`).
- **Closing** brings its reason. Silence is `Timeout`, and a corrupt authentic packet
  `Protocol_Error`.

## Channels

`Unreliable`, `Sequenced` (keeps only the newest) and `Reliable` (a stream in order). Both ends
declare the same ones.

- `message_send` answers `Full` when it does not fit: keep it and try again. With `sent` a payload
  of any size goes in parts. A large message arrives in pieces (`Command.more`).

## Protocol and descriptors

- Fragments, events and input are registered in the same order on both ends and then
  `protocol_seal` fixes the hash.
- **The type of an object is its list of fragments**, sent when it is created. `object_retype`
  changes it without destroying the replica.
- **State is quantized once** and is the same for every peer; a mask says which fields changed. Tags
  choose precision (`bits`, `min`, `max`, `precision`).
- An `Entity` travels as its object and stays pending until it arrives
  (`object_references_pending`). Without an object it travels as a name the game gives and finds
  (`Host.references`, bit `REFERENCE_NAME`), or as `UNREPLICATED`.
- A state that does not fit in a datagram travels in parts, and a part is never a baseline.

## Replication

- **Creating** is atomic: a family (parents first) and what is large arrive in one poll, through a
  reliable channel. Updates wait until the creation is acknowledged.
- **Updates** are deltas against a baseline the client confirmed. A lost packet marks its fields
  again.
- **Scope:** `Always`, `Owner`, `None` or `Spatial`, with hysteresis to leave. Children take the
  filter of the root and also need that of each ancestor. Groups and visibility bits cut at once.
  `connection_hold` hides everything during a change of scene.
- **Priority** accumulates, more for what is owned or near, so nothing starves.
- `object_destroy` gives back its slot only when every peer let it go.

## Events

They go to who sees the object, or to all; `Owner_Only` checks the sender. One about an object waits
for its creation, and is lost if the object goes. A server event carries its tick, and the next
update brings the whole state of that tick.

On a host that also plays, `multiplayer.send` delivers its own messages once, at the next tick, with
sender zero.

## Authority

- `Server` simulates; its owner predicts.
- `Lent`: the server grants it to a client, which uploads the state. It comes back by release,
  silence or disconnection. What was sent before a change of holder is ignored.
- `Each`: only the creation replicates.

## Time and inputs

- The client runs ahead of the server enough for its inputs to arrive in time, and shows the others
  behind. **Neither clock goes back**: they speed up a little, or jump forward.
- `input_delay` trades prediction for a wait: it covers the first part of the latency.
- Inputs repeat until acknowledged. `input_take` says if it is `Fresh`, `Repeated` (keeps the
  buttons, not the taps) or `None`.

## Smoothing and interpolation (`interpolation.odin`)

`Smoothing` hides a correction only in the drawing. `Interpolation` keeps the states of an object
and learns how often they come: a long gap is rest, not a slow cadence. The pose is sampled together
with its parent, and a teleport cuts it.

## Known limits

- A route that gets slower looks like a queue for a while.
- What comes in a late datagram is not taken, but for its messages.
- A client stages one large creation at a time.
- A large update can arrive split between datagrams.
- `object_read` gives zero for a reference not yet bound: read it again when bindings change.
- A refused authority request gets no answer.
