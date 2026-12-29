# Choosing a UI tool

| Player need | Mirai capability |
| --- | --- |
| Browse a long inventory | Put a bounded `List` inside a matching `Scroll`. |
| Render a 3D preview | Bind `"kind":"View"` to a camera entity. |
| Show sparks in a panel | Use `"kind":"Particles"` with a particle effect. |
| Draw a cooldown ring | Give `Progress` a style with `"fill_mode":"Radial"` and a border. |
| Frost a panel | Set `"variants":{"selected":{"backdrop_blur":16}}` and use `bind_variant`. |
| Change HUD when leaving the cockpit | Bind a [Switcher](#player-context) to the player's mode. |
| Find an off-screen goal | Track an entity or point with a [WorldMarker](feedback.md#world-markers). |
| Send a lift to a floor | Put a [signal](feedback.md#button-signals) on a Button. |
| Display RPM or a radar sweep | Bind a reading to an [instrument](#instruments). |
| Gauge on a mesh | Use [World_Widget](hud-panels.md#on-a-mesh) with `target=.Mesh`. |
| See a rear camera inside a screen | Give a `View` node a width and height. Set `bind_value` to an entity field pointing to the camera. |
| Read time or charge | Use [text formats](#display-formats) for seconds, percentages and counts. |
| Track moving dots on a map | Paint circles and lines in a [Draw](hud-panels.md#custom-drawing) callback. |
| Recognize a static icon | Give an `Image` an inline [SVG path](controls.md#vector-images). |
| Repeat a control with different data | Import a [widget template](styles.md#widgets) with `use` and expose `params`. |
| Find the right input | Pair a [Prompt](bars-images.md#action-prompts) with a verb or use `Action_Bar` for visible buttons with actions. |

## Display formats

Keep numeric values in game data. Use the suffix inside each placeholder to format the display.
These examples assume numeric fields on a game component named `Run`.

| Text | Input | Display |
| --- | --- | --- |
| `{Run.seconds:mm:ss}` | 87 | 01:27 |
| `{Run.seconds:hh:mm:ss}` | 3687 | 01:01:27 |
| `{Run.charge:%0}` | 0.75 | 75% |
| `{Run.depth:1} m` | 4.26 | 4.3 m |
| `{Run.count:one=# lap\|other=# laps}` | 2 | 2 laps in English |

## Player context

Preview each mode by changing `$mode`. In play bind the `Switcher` to the player's mode field.
Give every possible mode a matching child name. Keep the pump reading on the
[console](look.md#diegetic-console) where the player can use it.

```json
{
  "state":{"mode":"Diving","speed":6,"air":87},
  "nodes":[{"kind":"Switcher","bind_value":"$mode",
    "float":{"to":"Safe","offset":[24,24]},"children":[
      {"kind":"Text","name":"Piloting","text":"{$speed:1} m/s"},
      {"kind":"Text","name":"Walking","text":"Pier 4"},
      {"kind":"Text","name":"Diving","text":"AIR {$air:mm:ss}"},
      {"kind":"Box","name":"Exploring"}
    ]}]
}
```

The empty exploration page leaves the landscape clear. For a menu that captures input, use
a [modal screen](../ui.md#screens) with its own [page history](expressions.md#page-history).

## Audit layouts

`mirai ui check` lays out at three sizes the interfaces that changed since its last run and prints
their issues, and with no path what the texts lack, as advice. For a report that fails on them,
check every `.ui` document at several window sizes on the CPU.

```sh
mirai ui audit --sizes 1280x720,1440x900,1920x1080 --json
```

Omit `--json` for a readable report. The audit uses compiled game types, default binding values,
built-in fonts and source-language text. It opens hidden roots, visits each Switcher page with
its ancestors selected and checks the first list item. Review `documents[].frames[].pages` and
`checked` to see what ran. Clipping, overlap and collapsed content can fail the command. It does
not compare the children of a `Stack`, nor two roots with `bind_visible`, which may never show
together: `ui.audit` compares those that do.
Repeated labels and low contrast against a known fill produce warnings.

During Play, run `mirai rpc ui.audit` to inspect the last completed layout of visible screens
and world widgets with the current values, fonts and viewport. It leaves time and page selection
unchanged. Inspect `interfaces[].frame.issues` for layout findings and `problems` for GUI reports
such as unresolved bindings. Pass `{"player":1}` to inspect a specific network player.

## Instruments

Enable `"instruments"` in the `plugins` list of `project.mirai`. Bind a `Draw` node to a field of
the matching type on a component or storage. For a tachometer, update `HUD.rpm.value` in game
code and set the maximum and warning fraction when initializing the gauge.

```odin
import instruments "plugins:instruments/runtime"

@(component)
HUD :: struct {rpm:instruments.Gauge}

HUD_DEFAULT :: HUD{rpm={max=6000,ticks=12,warning=0.85}}
```

```json
{"styles":{"dial":{"track":"#37393d","mark":"#82d8ce","knob":"#ff9363","border":3}},
 "nodes":[{"kind":"Draw","draw":"instruments.gauge","bind_value":"HUD.rpm",
           "width":160,"height":160,"style":"dial"}]}
```

The other painters pair `instruments.compass` with `Compass`, `instruments.scale` with `Scale`,
`instruments.radar` with `Radar`, `instruments.waveform` with `Waveform`,
`instruments.progress_ring` with `ProgressRing` and `instruments.status_light` with `StatusLight`.
Angles are clockwise in degrees from the top. Use `instruments.push_contact` for radar and
`instruments.push_sample` for a trace. Game code advances contact ages and the sweep angle.
