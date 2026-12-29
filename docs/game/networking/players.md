# Players, seats and visibility

A seat (`inp.Seat`) is one player, of this machine or of a connection (`remote`). The server makes
one per connection and feeds it the actions its client sent, never its devices; read them like any
seat (`inp.Input_Of(Action)`, `inp.pressed`). A seat that leaves waits, off, for the same player to
connect again; the player's secret is kept in their profile, so a returning client recovers it.

## Bodies

A seat drives a body (`Seat.body`). With a player prefab (`Spawn_Settings.prefab` in
`settings.mirai`, or one on a `Spawn_Point` with `players` on) the `spawn` plugin gives each seat,
local or remote, a body of it at a point with `players` on and destroys it with the seat; a point
with `players` off is for what the game spawns, such as enemies
([prefabs](../core/prefabs.md#at-spawn-points)). Without one, the server asks:

```odin
@(step="fixed",server)
give_bodies :: proc(seats:^core.Table(inp.Seat,.Read),requests:^spawn.Spawn_Requests) {
    it:=core.rows(seats)
    for e,seat in core.each(&it) {
        if seat.body==core.NONE {spawn.spawn(requests,e,PLAYER_PREFAB)}
    }
}
```

`PLAYER_PREFAB` is the path in the assets of a prefab that carries `multiplayer.Replicate`.
`inp.seat_of(seats,body)`, with `seats:core.Ref(inp.Seats)`, gives the seat that drives a body, and
`inp.body_of(seat_table,seat)` the body of a seat. On a client the seat of its own player is the
replica of the one the server made for its connection, its local seat 0; the seats of the other
players are of another end. A client takes only bodies it predicts; `spawn.spawn` on a client is
refused (`spawn.client_spawn`).

## Which connection is a seat

On the server, `multiplayer.Net_Seat` on the seat of a player of another end holds its
`connection` (0 while that player is away): pass it as `to=` to `send`. A seat of this machine has
no `Net_Seat`. A client finds its own connection with `multiplayer.own_connection(session)`.

## Names and who is away

Every end has a `multiplayer.Seat_Player` on the seat of each player, those of a listen host
included: its `name` and whether it is `away`. The players of a split screen share the name of
their machine. The network keeps it; the connection and the identity of the player stay in
`Net_Seat`, on the server. The seat of a player who is away is off, and so is its row: a roster
reads `values`, which has every row, and not `core.rows`, which gives only those on.

```odin
// players: ^core.Table(multiplayer.Seat_Player,.Read)
for player in players.values {roster_row(roster,player.name,player.away)}
```

For a name over a body, take that of its seat: `core.get(players,inp.seat_of(seats,body))`.

## Who sees what

`Replicate.audience`: `Near` (connections whose view reaches it; `radius` widens it, and at 0 what
it collides with does), `Always` or `Owner` (the connection of the seat that drives it). Teams, fog
of war and what only some players see are data, like collision layers: `multiplayer.Visibility` on
the entity says with `mask` whose it is, and on the seat of a player says with `sees` what that
player sees. A connection gets the entity when they share a bit; an entity without `Visibility`, or
with `mask` 0, asks for none.

```odin
core.add(visibility,flag,multiplayer.Visibility{mask=TEAM_RED})           // only the red team
core.add(visibility,seat,multiplayer.Visibility{sees=TEAM_RED|SPECTATOR}) // what this player sees
```

`Replicate` is shared: a step of the game may change `audience`, `priority`, `update_hz`, `radius`
or `predict` in play (`core.edit(objects,e).audience=.Always`), and the next publish follows. Do it
in a `@(step="fixed",server)`: what a client writes in it never travels.

`multiplayer.view_set(session,connection,position,radius)` sets where a connection without a body
looks from, for `Near`.

## What a client predicts

A client predicts the body it drives, and what that body touches or is joined to while it does;
everything else it shows interpolated, a little in the past, pose and components of one same
instant. `Replicate.predict` keeps an entity predicted always: a ball to intercept.

The engine tracks the rows and storages written during play. There is no snapshot list to
maintain. A correction repeats the fixed loop, including steps that read local entities,
queues and contacts. Keep a cursor that decides when to make rows in world storage so it
rewinds with the rows. Guard effects outside the world with `!time.resimulating` and run
[scenario rollback checks](../testing/scenario.md) to catch differences.

A spawn that should not wait a round trip (a projectile) is made by the same `fixed` function on
both ends, in the tick of the input that causes it, and marked with the seat that makes it:

```odin
e:=scene.spawn(spawner,ROCKET_PREFAB,at)     // on the server and on the shooter's client
multiplayer.predict_spawn(spawns,e,seat)     // spawns: ^multiplayer.Net_Spawns
```

The replica of the server's takes the one the client made; one the server never makes goes after
`Net_Settings.replication.history_seconds`.

A client acts on its input some ticks later, on both ends alike, as its round trip asks:
`Net_Settings.replication.input_delay` covers the first `cover` seconds of it with delay (at
least `min`), the next `predict` seconds with prediction and the rest with delay again, so a
correction never replays more than `predict`. A fast shooter that wants no delay sets `cover` and
`predict` to -1.

## Who simulates

`Replicate.simulation`: `Server` (the server simulates; its owner predicts it), `Lent` (a client
may take over with `multiplayer.authority_request`; the server gives with `authority_grant`),
`Each` (only its creation travels).

## Pitfalls

- A seat is replicated to every client; its `player` is local and never reaches the others.
- The server decides the body of a player: a client that drives something else is corrected.
- Per-player state (score, team) belongs in a `replicated` component of the body prefab, or
  `replicated="owner"` when only that player needs it.
