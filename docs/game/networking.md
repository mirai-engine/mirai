---
name: networking
description: Multiplayer in a Mirai game - replicated entities and components, net messages, seats,
  who decides, `--server`, `--connect`, `--dedicated`, lag compensation. Use for co-op or online.
---

# Game networking

List `multiplayer` in `project.mirai` plugins. Import `multiplayer "plugins:multiplayer/runtime"`.
Clients predict what they drive. Use the same build and assets on both ends.

## Map

- [Messages and arrivals](networking/messages.md) and [replicated assets](assets.md)
- [Seats, visibility, prediction and input delay](networking/players.md)
- [Lag compensation](networking/lag-compensation.md) and [published matches](networking/matches.md)

## Run it

In Play, set **Players share** to **Network** for 1–4 players. **Listen** hosts with P1.
**Dedicated** starts a windowless server without seats. Clients use the frozen scene and
**Ping ms**. Closing one leaves the rest connected. Stop ends all sessions, even at startup.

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
For example, set `{"Net_Settings": {"max_clients": 8}}` in `settings.mirai` before opening.

## Replicate

Add `multiplayer.Replicate` and `Transform` to the prefab. Clients that see it receive its pose,
the driven body's `Move_Input` and its `replicated` components (at most 29), also later ones.

```odin
@(component,replicated)                    // replicated="owner" or "others" narrows who gets it
Lantern :: struct {
    oil:f32 `mirai:"min=0,max=100,precision=0.5"`,  // tags choose the wire precision
    flash:u32 `mirai:"local"`,                       // local fields stay on each end
}
```

The pose includes `render.Hidden`. Use `core.place(placer,e,position,teleport=true)` to snap it. The
rotation the server gives a body a player drives turns the look of that player too. Joining removes
destroyed scene entities with an Id, even those without `Replicate`. Set `Audio_Source.start_tick`
to a nonzero `time.tick`: late joiners hear loops in phase and no one-shot that ended.
`Particle_Emitter` sends its latest start, burst or restart while recent. Use
`multiplayer.play_sound(outbox,sound,at,about=body,skip_owner=true)` on the server for a one-shot
the owner predicted. Observers hear it. Ordinary `audio.play` stays local.

[Moving platforms](world/vehicles.md) need matching hull and diver rates. Give the seat and
camera to the diver, replay hull motion and switch `core.Parent` with swim mode.

## Decide on the server

```odin
@(step="fixed",server)       // runs on the server or alone, never on a client
game_lanterns :: proc(players:^core.Table(Player,.Read),actions:inp.Input_Of(Action)) { ... }
```

On both ends check `network.role` on `core.Ref(core.Network)` (`.Standalone`, `.Server`, `.Client`)
or use `core.owned(remotes,e)` with `remotes:^core.Table(core.Remote,.Read)`. In standalone
play and on listen hosts, requests and server broadcasts reach the local inbox next tick.

## Pitfalls that fail silently

- Corrections roll back world state only. Keep game state in components and world storages.
- A client's change to what the server simulates is overwritten; send a message for the server.
- Check `engine.diagnostics` for `net.*` problems such as a missing `Transform`, an undeclared
  `net_message` or too few `max_objects` slots. Clients need as many slots as the server.
- The server saves, spawns bodies and changes scenes. A different build cannot join.
