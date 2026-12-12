---
name: networking
description: Multiplayer in a Mirai game - replicated entities and components, net messages, seats,
  who decides, `--server`, `--connect`, `--dedicated`, lag compensation. Use for co-op or online.
---

# Game networking

The `multiplayer` plugin does the networking: list it in `plugins` of `project.mirai` and import
`multiplayer "plugins:multiplayer/runtime"`. The game never opens sockets. One build runs alone, as
a server or as a client; the server decides, a client predicts the body it drives.

## Map

- Run server and clients, make an entity or component travel, server-only rules: below.
- Events between ends (an announcement, a purchase), arrivals: [messages](networking/messages.md).
- Seats, bodies, visibility, prediction and input delay [in detail](networking/players.md).
- Shots and melee judged where the shooter aimed: [lag](networking/lag-compensation.md).
- Prefabs and scenes carrying `Replicate` are written by [assets](assets.md).

## Run it

In the editor's Play menu, set **Players share** to **Network**, pick 1–4 players, and choose
the server. **Listen** runs the server in the editor with player 1. **Dedicated** starts a
separate server with no local seats or window. Every visible player joins as a client, including
player 1 in the editor. **Ping ms** applies to each client. Stop ends the whole game.

```bash
mirai play <project> --server                           # serves and plays
mirai play <project> --connect 127.0.0.1 --new-player   # a client; --new-player: own player
mirai play <project> --connect 127.0.0.1 --latency 60 --loss 2   # --jitter <ms> too
mirai play <project> --server --invite                  # serves only who brings its code
mirai play <project> --dedicated --invite lan           # no local player or router mapping
mirai play <project> --connect <code>                   # the code its server prints
mirai build server                                      # dedicated build, run with --dedicated
```

Anyone who reaches `--server [port]` can join by address. Add `--invite` to require the code
printed by the server and exposed by `multiplayer.invite_code`. It carries LAN and router
addresses. Both modes encrypt connections. Use `--until-empty` to exit after everyone leaves
and `--status <file>` to log. Choose `--server` or `--connect`. Set values in `settings.mirai`
before opening the session, for example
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

A client makes each replica from the prefab the server spawned it from: same assets on both ends.

## Decide on the server

```odin
@(step="fixed",server)       // runs on the server or alone, never on a client
game_damage :: proc(players:^core.Table(Player,.Read),actions:inp.Input_Of(Action)) { ... }
```

Where one function runs on every end, ask before deciding: `network:core.Ref(core.Network)` and
`network.role` (`.Standalone`, `.Server`, `.Client`), or `core.owned(remotes,e)` with
`remotes:^core.Table(core.Remote,.Read)`.

## Pitfalls that fail silently

- State outside the world (package variables, host storages) is not rolled back on a correction;
  keep game state in components and storages.
- A client's change to what the server simulates is overwritten; send a message for the server.
- `net.*` problems (`engine.diagnostics`) explain what was not replicated: no `Transform`, more
  entities than `max_objects` (the client needs as many as the server), a type that is not a
  `net_message`.
- A client cannot save, spawn bodies or change scene: the server does, clients follow.
- A different build of the game is rejected on connecting.
