---
name: networking
description: Multiplayer in a Mirai game - replicated entities and components, net messages, seats,
  who decides, `--server`, `--connect`, `--dedicated`, lag compensation. Use for co-op or online.
---

# Game networking

List `multiplayer` in `project.mirai` plugins. Import `multiplayer "plugins:multiplayer/runtime"`.
The plugin handles sockets. One build runs alone, serves or joins. Clients predict what they drive.

## Map

- [Messages and arrivals](networking/messages.md) and [replicated assets](assets.md)
- [Seats, visibility, prediction and input delay](networking/players.md)
- [Lag compensation](networking/lag-compensation.md) and [published matches](networking/matches.md)

## Run it

In Play, set **Players share** to **Network** and pick 1–4 players. **Listen** hosts with P1
in the editor. **Dedicated** runs a separate windowless server with no seats. All players join
as clients on the scene frozen at Play. **Ping ms** applies to each client. Closing an extra
client leaves the others connected. Stop ends the whole game, even during startup.

```bash
mirai play <project> --server                           # serves and plays
mirai play <project> --connect 127.0.0.1 --new-player   # a client; --new-player: own player
mirai play <project> --connect 127.0.0.1 --latency 60 --loss 2   # --jitter <ms> too
mirai play <project> --server --invite                  # serves only who brings its code
mirai play <project> --dedicated --invite lan           # no local player or router mapping
mirai play <project> --connect <code>                   # the code its server prints
mirai build server                                      # dedicated build, run with --dedicated
```

Choose `--server [port]` or `--connect`. Anyone who can reach the server can join unless you use
`--invite`. Its code (printed and available via `multiplayer.invite_code`) includes LAN and router
addresses. Both modes encrypt connections. Use `--until-empty` to exit when everyone leaves.
`--status <file>` logs escaped `problem <id> <text>` records. Headless logs show each code once.
Before opening a session set `settings.mirai`, for example
`{"Net_Settings": {"max_clients": 8}, "Spawn_Settings": {"prefab": "<Asset_Id>"}}`.

## Replicate

Add `multiplayer.Replicate` and `Transform` to the prefab. Clients that see it receive its pose,
the driven body's `Move_Input` and any `replicated` components, including later gains and losses.

```odin
@(component,replicated)                    // replicated="owner" or "others" narrows who gets it
Health :: struct {
    hp:f32 `mirai:"min=0,max=100,precision=0.5"`,   // tags choose the wire precision
    flash:u32 `mirai:"local"`,                       // local fields stay on each end
}
```

Clients need the same prefab assets as the server. Use `core.place(placer,e,position,teleport=true)`
on the server to snap replicas even if they miss the teleport tick.

**[Walking on a submarine](world/vehicles.md).** Replicate hull and diver at the same rate.
Give the seat the diver so only its owner predicts it. Keep the camera on that body.
Replay hull motion and switch `core.Parent` with swim mode. The recipe covers airlock order.

## Decide on the server

```odin
@(step="fixed",server)       // runs on the server or alone, never on a client
game_damage :: proc(players:^core.Table(Player,.Read),actions:inp.Input_Of(Action)) { ... }
```

On both ends check `network.role` on `core.Ref(core.Network)` (`.Standalone`, `.Server`, `.Client`)
or use `core.owned(remotes,e)` with `remotes:^core.Table(core.Remote,.Read)`. In standalone
play and on listen hosts, requests and server broadcasts reach the local inbox next tick.

## Pitfalls that fail silently

- Corrections roll back world state only. Keep game state in components and world storages.
- A client's change to what the server simulates is overwritten; send a message for the server.
- Check `engine.diagnostics` for `net.*` problems such as a missing `Transform`, an undeclared
  `net_message` or too few `max_objects` slots. Clients need as many slots as the server.
- A client cannot save, spawn bodies or change scene: the server does, clients follow.
- A different build of the game is rejected on connecting.
