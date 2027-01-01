---
name: mirai-ui-design
description: Design or critique Mirai game HUDs, menus, diegetic displays and contextual prompts.
  Use for art direction, information hierarchy, player state changes and visual QA in play.
---

# Designing a Mirai game interface

## Map

- [Game UI examples](../../../docs/game/ui/look.md) for contrasting compositions.
- [Capability guide](../../../docs/game/ui/capabilities.md) for matching a task to a widget.
- [Mirai UI](../mirai-ui/SKILL.md) for implementation, layout, typography and binding contracts.
- [HUD verification](../../../docs/game/ui/hud-panels.md#hud-craft-and-verification) for captures.

## Workflow

Before building, inspect the existing shell, art and gameplay camera. Answer these questions.

- Who is playing, in what state, with which device, and where must their eyes stay?
- Which decision cannot wait? What can wait for a menu? What belongs on a physical object?
- What should read first and second at a glance? Which part of the scene must stay clear?
- Which object, print tradition or instrument in this game gives the interface its identity?
- Which game value drives each reading, warning and recovery? How can you force each in play?

### Information design

Give each fact one primary home. Sketch a frame for each state before extracting shared elements.
Keep a persistent cue only if it changes a decision across those states.

| Context | At a glance | Elsewhere |
| --- | --- | --- |
| Piloting | Approach speed and alignment | Engine detail on the cockpit instruments |
| Walking | Verb at the usable object | Pump flow on the pump itself |
| Diving | Air remaining and ascent cue | Tank history in the log |
| Exploring | Landmark name on arrival, then clear the view | Route and discoveries on the map |
| Menu | Current selection, consequence and way back | Hide unrelated gameplay hints |

If a console is readable from the seat, remove its HUD duplicate. When the player turns away,
surface a short actionable warning only if delay matters. Clear it on recovery.

### Art direction

Pick a direction from the fiction. Sketch the silhouette in grayscale before choosing accents.

- **Minimal diegetic.** Put a large numeral and small unit on the machine. Leave the surrounding
  metal bare. Test the most oblique usable angle before adding secondary labels.
- **Tactile editorial.** Borrow a field guide's wide paper margin, dark semibold heading and
  regular body text. Use a single ink rule and whitespace to group entries.
- **Warm analog.** Set cream mono numerals against charcoal, with sparse dial ticks and one
  amber limit mark. Leave clearance around the needle and keep the scale still.
- **High-contrast action.** Put heavy digits on a short opaque strip near the sight line. Leave
  the center open. Pair a change of color with a word or shape that survives grayscale.
- **Atmospheric exploration.** Let the landscape fill the frame. Space a short place name over
  quiet scenery, fade it once and keep longer prose in the journal.

Reserve glow for an emissive surface or a meaningful signal. Check legibility with it removed.
Animate the change that needs attention. Keep digits, targets and the focus position stable.

### Game logic

For each display, trace the measured value, units, range and alert condition to game data.
A nearby threat can raise global danger while hull integrity is still 100%. Bind hull fill to
integrity and its warning variant to hull damage alone. Test both that case and a damaged hull
in calm water. Repairing the hull must clear its warning even if the threat remains.

### Engine capabilities

Compose repeated HUD/menu nodes and cells with `.ui` `tokens`, `styles`, `extends` and reusable
widgets (`use`/`params`/`slot`; see [styles](../../../docs/game/ui/styles.md)) instead of
duplicating JSON. Bind a passive HUD's `Switcher` to the player's current mode. Match a named
child to every mode, including any transitional state. Keep shared cues outside it. Use a separate
`Modal` screen for a menu that takes input and its own local page state for navigation. A page
change alone does not grant control of the pointer. Check the
[screen rules](../../../docs/game/ui.md#screens).

## Invariants

- Game code owns gameplay state. Local preview values exercise the layout only.
- Each player sees their own context. A hidden prompt must leave no orphan verb.
- Preserve the game's visual language across HUD, menu and world displays. Change density and
  placement with viewing distance and urgency.

## Verification

For HUD readability and motion sign-off, follow the independent
[reviewer policy](../mirai-playtesting/SKILL.md#reviewer-policy-shared-by-mode-2-and-mode-3).

Run `mirai ui check --project .`. Inspect captures at actual size, then repeat in Play with
live values and input. Record the failing state, viewport and action for any defect.

| Inspect | Pass condition |
| --- | --- |
| Idle | No stale warning, repeated pulse or unnecessary panel |
| Exploration | Camera motion leaves the route and landmarks readable |
| Danger and recovery | Correct resource changes, urgent action reads without color, warning clears |
| Interaction | One verb and matching remapped prompt, usable focus, no duplicate console |
| Bright scene | Labels and focus survive sky or glare |
| Dark scene | Black levels preserve edges and luminous accents leave digits legible |
| Resolution and aspect | Smallest supported window, 1080p and ultrawide keep long values inside safe margins |
| Transitions | Enter and leave each mode, open and close menus, check focus, pointer and stale hints |
