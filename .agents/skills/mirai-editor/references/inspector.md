# Inspector

Code: `editor/inspector*.odin`, `editor/defaults.odin`, `editor/materials.odin`,
`editor/material_defaults.odin`. Collision belongs to the `physics` plugin and particles to `vfx`,
through an `Inspector_Provider`. Placement: [layout](panels.md#layout).

## Details

- A card per component the scene stores. `Transform`, `Name`, `Id`, `Parent`, `Hidden`, `Disabled`
  and `Material_Values` have controls of their own instead.
- A card's checkbox turns the component off without losing its values, like the entity's; both are
  undo steps. The right click on its band copies, pastes, resets or removes.
- With several entities it shows the sections they share and an edit goes to all.
- Engine and plugin sections start folded, so what the game provides stands out.
- Changing geometry keeps the materials. Dragging or typing a number is one gesture
  ([document](document.md#edits-and-undo)). Adding a `Character` or a `Destructible` adds its
  collider.

### Descriptions

Hovering a component's header or a field's name shows its description, which is the
[attribute or the comment](../../mirai-core/references/generator.md#attributes) of its declaration.
Without one it shows nothing.

### Hierarchy

- Parent and Children are boxes that select on click; the x unlinks keeping the world pose. Only
  authoring children show. View as tree shows the entity's own line.
- The + chooses a parent or child in the scene or in Find; Escape cancels. A member of a prefab is
  not released to the root ([prefabs](prefabs.md#hierarchy-of-an-instance)).

## Reversion and review

- A row that differs from its reference shows a Revert arrow. The reference is the prefab's value,
  else the declared default; for material and particle parameters, prefab, then asset, then engine.
  With several entities each uses its own, in one step.
- The `Transform` of an instance's root is placement: it has no arrow.
- If the references of a component cannot be prepared, it offers no reversion rather than a wrong
  one ([prefab errors](prefabs.md#errors)).

While an AI turn awaits [review](ai-review.md#finish-revert-and-retry):

- A field the turn changed has its agent's color and its arrow returns the value from before the
  turn, keeping what another wrote later. A field that refers to an entity offers no turn arrow.
- Above Details each turn that touched the entity has a bar to revert or accept it. One it created
  is reverted only with the whole turn; one it deleted is shown read-only.
- Marks belong to the document and do not show in Play or Simulate.

## Rows by reflection

The field's type and its tag (`serial.Field`) choose the row; nothing is registered per type:

- A number with `min=` and `max=` is a slider. An `enum` is segments or a searchable list. A
  `bit_set` is checkboxes, and groups `Name_X`, `Name_Y`, `Name_Z` share a row. Two consecutive
  masks of a type with names are a table. A `quaternion` is three angles in degrees.
- `core.Entity` is a slot chosen in the scene, in Find or by dropping a row
  ([relations](extensions.md#a-component-with-an-inspector)).
- `base.Asset_Id` lists the assets of the types in `kind=` (several, separated by spaces; the first
  gives the empty thumbnail) or of the one its name suggests. A type a plugin declares works the
  same ([asset types](extensions.md#asset-types-of-a-plugin)). A `.sound` field also takes a
  `.sound_set`.
- `core.Record(T)` lists the rows of the tables of `T`; one no table has is `Missing`
  ([records document](panels.md#records-document)).
- An array of small structs is a table; a struct of arrays of one length, a table of keys; others
  show the first elements and one more to fill. Nested structs show a few levels.

Tags `mirai:"..."`:

| Tag | Effect |
| --- | --- |
| `hidden`, `transient`, `readonly` | Not shown; neither shown nor saved; disabled. |
| `color` | 3 or 4 floats as a color. |
| `text` | A `[N]u8` as text. |
| `names=clip` | With `text`, a list of the names of that kind, with those gone shown as missing. On an integer, a box per named bit. Plugins list them ([names](extensions.md#names-a-field-takes)). |
| `kind=.scene` | An asset of that extension: an id, or its path in a text field. |
| `axes=` | Names of a vector's axes: letters (`LTRB`) or words separated by spaces. |
| `angle`, `hex` | Radians shown in degrees; a `u64` edited in exact hexadecimal. |
| `label=`, `unit=`, `min=`, `max=`, `icons=` | Name, unit, limits (also checked by API and Paste), icons. |
| `section=Title` | A fold for the fields that follow. |
| `mode=A\|B` | Shown only while the field `mode` of its struct has one of those values. |
| `mode=name:A\|B` | The same, by its enum field `name`. A `.records` column carries it as its `mode` (`density_model:Linear\|Polynomial`); the grid shows the cell faint in a row it does not apply to. |

- Use `section=` only in types of more than 12 rows and without reordering fields; the first field
  carries its own. On a line with several names the tag belongs to all, so the field that opens a
  section goes on its own line. `Advanced` starts folded.
- Declare an initial value that matters with `NAME_DEFAULT` or `name_default()` in the component's
  package. Names are shown readable (`linear_damping` is "Linear damping"). A plugin replaces a
  section or a field with an [`Inspector_Provider`](extensions.md#a-component-with-an-inspector).

## Copying and pasting values

A right click on a label, a section or Add component copies and pastes the JSON of the
[API](../../mirai-agent-api/references/methods.md#scene). Paste validates everything before writing
(types, limits, entities that exist), goes to the whole selection in one undo step and writes only
the fields it names. Settings and values held by a panel do not offer it.

## Collision

- `Collision_Settings` holds categories, presets and pushes (pairs that yield, with their force). An
  edit that leaves them invalid is rejected with a notice. Returning a preset to its defaults
  deletes its entry.
- Typing a new category or preset name declares it in the code. Choosing Custom on a `Collider`
  copies the preset into the entity.
- Model: [physics](../../mirai-physics/references/engine.md#collision-categories-and-presets).

## Material

- **Everything changed in Details belongs to the entity** (`Material_Values`): values, maps, program
  textures and overlays. Apply to material (`material.instance.apply`) moves the changes of that
  slot into the `.mat` in one undo step; the [material document](panels.md#material-document) edits
  it for everyone. Revert removes them from the entity.
- **Where a material goes.** A mesh of one slot keeps it in `Mesh_Renderer.material`; a mesh of
  several keeps each in `Material_Slots`. What a slot shows is the slot's, else the renderer's, else
  the one the mesh came with.
- A material changed in the editor and then reimported is rebased: it follows the source and keeps
  what was changed.
- **Overlays** are the material's until the entity changes one; from then on its own list replaces
  them.
- Without a `Mesh_Renderer`, `Material_Values` is kept but not shown.

## Post process

The layers of a `View_Volume` are scene data: each names a material whose program is `Postprocess`,
and the parameters stay in the material. Layers group by stage, before and after tonemap, and move
only within theirs. A layer's eye previews the image up to it; it is neither scene data nor undo.

## Particle

The `Particle_Emitter` section belongs to the `vfx` plugin
([section](../../mirai-world/references/vfx-editor.md#particle_emitter-section)).
