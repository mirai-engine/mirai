# Actions and seats

The engine gives `move`, `look`, `jump`, `sprint`, `crouch` and `menu` (Escape, Start); the game
adds its own. Nobody writes an action's number: members of an `@(actions)` enum, bound by default
in code. A game reads `menu` with `gui.menu_pressed` ([UI](../ui.md#events)).

## Declare

```odin
@(actions)
Action :: enum u8 {Use,Fire}

action_defaults :: proc "contextless" () -> [Action]inp.Action_Bindings {
    return {
        .Use=inp.button(.E,.East),
        .Fire=inp.button(.Mouse_Left,.Right_Trigger),
    }
}
```

Declare defaults for every member beside the enum (`Weapon_Action` uses `weapon_action_defaults`).
Each `inp.Input_Code` in `inp.button` is an alternative. Use `inp.button_in(layer,.E,.West)`
for a context. `inp.axis(.A,.D,.Left_X)` pairs negative and positive buttons with an optional
axis. `inp.stick(.A,.D,.S,.W,.Left)` pairs left, right, down and up with a gamepad stick.
For chords, scale, dead zones or a specific gamepad, use `inp.action_default` or
`inp.action_default_in` with explicit bindings for `.Button`, `.Axis` or `.Axis2`.
`inp.action_default(.Axis2,inp.binding_mouse_delta(),inp.binding_gamepad_stick(.Right))` combines a
mouse and a stick. Use `inp.binding_chord(inp.binding_key(.S),.Left_Control)` for Ctrl+S.

Project Settings > Input and `settings.set` write per-action overrides in `Input_Settings` of
`settings.mirai`. Each layer replaces the named action from the layer below (code, project,
player). Invalid bindings give the expected inputs. For player rebindings, use
`inp.input_settings_put` and `inp.input_settings_remove` on `inp.Input_Settings`. The save
library writes the player's options.

## Read

```odin
@(step="fixed",server)
game_fire :: proc(players:^core.Table(Player,.Read),actions:inp.Input_Of(Action)) {
    it:=core.rows(players)
    for body in core.each(&it) {
        if !inp.pressed(actions,body,.Fire) {continue}   // the seat that drives body
        // inp.pressed(actions,.Use) would be the focused player's, for a menu or a debug key
    }
}
```

- `pressed`, `down`, `released`, `tapped`, `holding`, `value` (a button or `Axis`), `vector`
  (an `Axis2`). A seat that does not exist or is blocked reads as released.
- Actions of the engine: `inp.Input_Of(inp.Move_Action)` (`.Move`), `inp.Input_Of(inp.Look_Action)`
  and `inp.Input_Of(locomotion.Walk_Action)` (`.Jump`, `.Sprint`, `.Crouch`).
- In `frame`, `late` and `ui` take `inp.Frame_Input_Of(Action)`; the same `inp.pressed` reads
  it, so a press is not missed between ticks.
- To hit, dig or throw from where the player looks, `inp.aim(aims,body)` (`aims:inp.Aims`) gives
  the origin, direction and rotation of the camera that player saw the tick through, in any camera
  mode: the view of its seat, which the network sends with its actions, so the server aims as the
  player saw. No eye height or look angles in game code.

## Input contexts

Use `inp.button_in` or `inp.action_default_in` for an `inp.Input_Context`. Shared controls need
different contexts or modifiers (`inp.binding_chord`) to avoid `input.duplicate_binding`.

Call `inp.input_context_enter(requests,owner,seat,ctx)` with `requests:^inp.Context_Requests`.
The newest context takes its controls first, or all controls below it with `modal=true`.
Use `core.NONE` for all local seats. Destroying the owner or calling
`inp.input_context_leave(requests,owner)` removes its single entry.

Changes from `intent` apply the same tick. Movement switches at once and buttons await release.
Pass `ignore_held_until_release=true` to filter held keys and buttons on newly active bindings
at entry and exit, including digital directions. Other bindings still work. Saves restore held
controls and context order on surviving seats.

To block actions while a menu is open, use `inp.input_block(seats,owner,seat)` and
`inp.input_unblock` (`input_unblock_seat` for one). A blocked look frees the mouse, not the body.

## Seats and bodies

A seat is a player of this machine (`slot`) or of a connection (`peer`); it exists with no body.

- `inp.drive(seats,seat,body)`, `inp.release(seats,seat)` and `inp.focus(seats,slot)` push into
  `^inp.Seat_Requests`; they apply at the start of the tick. Any entity can be driven: entering a
  car is driving it, leaving it is driving the person again. The body a seat lets go of stops.
- `inp.body_of(seats,seat)` and `inp.seat_of(seats,body)` read the table of `inp.Seat`.
- Bodies appear at spawn points with `players` on: with a player prefab (`Spawn_Settings.prefab`,
  or one on such a point) each seat gets one, or ask with `spawn.spawn(requests,seat,PLAYER_PREFAB)`
  and `spawn.respawn(requests,body,point)` in `^spawn.Spawn_Requests` (a client cannot: the server
  decides).
- How many players share the screen is of the run: `--players`, or the Play selector of the editor.
- A body no seat drives is moved by writing its `inp.Move_Input`: `move` (in the world, up to
  length 1), `look_yaw` (where it faces; it turns there at its own rate), `look_pitch`, `buttons`.
  An AI writes it only where the rules are decided. A car reads the same `Move_Input`, so a player
  and an AI drive it alike.

## Controllers in editor Play

Under **Input** in the Play menu, choose a device for each visible player. These choices stay
in the editor preferences on this machine. They apply to split screen and to the clients in
[networked Play](../networking.md#run-it).

- **Automatic** gives a single local player every controller. With several players it assigns the
  remaining controller numbers in order after applying explicit choices.
- **Keyboard / mouse** reserves no controller. The keyboard and mouse always follow focus.
  Press F1 and click a view to change focus, or select the client's window.
- **Gamepad 1** through **Gamepad 4** reserve a controller number, even offline. Assigning a
  controller to another player returns its previous owner to Automatic. Disconnecting it releases
  its buttons and centers its axes. Other players keep their controllers.

For example, choose Keyboard / mouse for P1 and Gamepad 1 for P2. P2 can play while P1 has
focus. A client in its own process receives its assigned controller in local slot 0.

## Pitfalls that fail silently

- A new action without a default: the project does not build.
- A button held when a body is driven, a menu closes or a block ends waits for its release.
- `inp.pressed(actions,.Fire)` is the focused player's: with several players or a server use the
  body form, or `inp.seat_pressed(actions,seat,.Fire)`.
- A request that breaks a rule (a body already driven) changes nothing and is a problem of the
  seat or the body: `engine.diagnostics` (`input.*`).
