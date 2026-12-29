# Display effects

Copy these [styles](styles.md) into a shared document. Each program colors one fill or texture.
Children, strokes and shadows draw separately, so a label over a noisy panel stays readable.

```json
{
  "styles": {
    "crt": {"fill":"#61efac", "program":"Ui_Phosphor", "program_values":[0.35,64,0.2,0.4]},
    "static": {"fill":"#183342", "program":"Ui_Signal_Noise", "program_values":[0.25,24,2,0.5]},
    "glass": {"fill":"#a0cbe466", "blur":12, "program":"Ui_Frosted_Glass",
              "program_values":[0.25,0.1,0.4,3]},
    "scan": {"fill":"#48daff", "program":"Ui_Hologram", "program_values":[1,0.2,3,0.8]}
  },
  "animations": {"boot":{"value":[0,1], "seconds":0.6}},
  "nodes": [
    {"kind":"Box", "name":"display", "style":"scan", "width":320, "height":160,
     "events":{"shown":"boot"}}
  ]
}
```

Supply up to four finite numbers in the order below. Omitted slots start at zero. Each preset
clamps its inputs to 0–1 except where a different range is shown.

| Program | First | Second | Third | Fourth |
| --- | --- | --- | --- | --- |
| `Ui_Phosphor` | Scanline strength | Lines across the height (1–1024) | Glow | Corner darkening |
| `Ui_Signal_Noise` | Static intensity | Changes per second (0–60) | Grain size (0.5–32 units) | Strip jitter |
| `Ui_Frosted_Glass` | Sheen | Frost grain | Rim light | Rim width (0.5–32 units) |
| `Ui_Hologram` | Reveal | Scatter | Cell size (0.5–64 units) | Scan highlight |

- Use `fill` or `bind_tint` for the tint. A white fill preserves the colors of a texture.
  A program takes precedence over an image mask. Nine-slice images bypass programs.
- Noise changes with world time. A zero rate freezes the pattern. Jitter shifts strips of static
  within the node, keeping the underlying image and hit area in place.
- Glass uses a translucent fill. Set `backdrop_blur` on a `Box` to soften what is behind while
  keeping children sharp. It works in screen UI. In an offscreen panel it blurs only what the panel
  drew before, and a direct world panel ignores it.
- Reveal runs from invisible at 0 to fully visible at 1. Scatter blends a downward scan into a
  random dissolve. Reverse the animation to erase the fill.

On a programmed `Box` or `Image`, a numeric `bind_value` [expression](expressions.md) drives the
first slot. For example, replace `events` above with `"bind_value":"Ship.power / 100"` to reveal the
display as power rises. A `value` animation overrides that slot. Both inputs clamp to 0–1 and
nonfinite samples become zero. Other slots and other uses of the style keep their own values.
Drag sources and drop targets on a `Box` reserve `bind_value` for the payload.
