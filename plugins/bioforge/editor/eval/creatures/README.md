# Creature evaluation

Call `evaluate_creature` with a `Creature_Recipe` and an allocator. Release a successful result
with `eval.evaluated_actor_destroy`. Detail levels run from 0 to 2. The seed defaults to 1.
Traits override Biomodeling's seed-sampled values. Grafts replace head, limbs or tail within
one family. Zero activation preserves the original limb envelopes.

| Family | Species |
| --- | --- |
| Land | dog, alien, raptor, snake, trex |
| Marine | whale, fish |
| Shell | beetle, crab, mantis |

For six legs use species `dog` and set `grafts["limbs"]` to `"alien"`. Activation changes the
tapered limb envelopes at evaluation time. The alien is the original six-legged plan.
The archetype field labels the actor. It does not restyle the source geometry.

## Project plans

Pass `{"name":"Adder","plan_path":"source/adder.json","detail":1}` to `bioforge.creature`.
The path takes precedence over `species` and is read on every bake. Use project-relative paths
with slash separators and letters, digits, underscores or hyphens in each component. The file
must fit in 256 KiB. The recipe sidecar stores the JSON source in `custom_plan_json`, which
Odin callers can also supply directly. Use an arena for `parse_plan` and its decoded data.

Start with a file in `plans/` and choose a unique `id`. Use metres per design unit for `unit`
and four linear RGB colors for `palette`. The first body node is the root. Parents must precede
children in body, head, limbs, tail order. A paired node mirrors across X. Head and tail
coordinates are relative to the body's `neck` and `rump` sockets. Limb coordinates are absolute.
Use `contact` on each walking foot or leave `limbs.nodes` empty for belly support. The exported
rig supports 255 plan joints after mirroring, plus the engine root. A paired `hand` identifies
an arm chain. Grafts still require a matching family and compatible attachment names.

## Surface and rig

Each source primitive owns one entry in `actor.materials`. Triangle slots in
`body_mesh.materials` index this array. Positions and normals rotate 180 degrees around Y.
Indices, UV seams, repeating top-left UVs and linear vertex tints retain source order.
The single-skin texture fields stay empty.

Multiply base color by vertex tint and optional sRGB albedo. Apply opacity to texture alpha.
Cover and Flight use two-sided masks. Membrane uses two-sided blending at 0.69 opacity.
The normal scale and roughness factor apply at shading time. Full-resolution linear ORM
uses neutral AO, the source roughness in green and zero metalness.

The raptor keeps the original limbs, claws and feather layout. Its eyelids follow the
donor skull. A circular projection of the MakeHuman brownlight iris replaces the vertex
pigment on its cornea. The native BioForge_Eye program uses a refracted iris sample and
the convex surface for the clear coat. The portable GLB retains the UVs, texture and tint.

The hind ankle is the body detector's foot pivot. Other legs retain named chains for IK.

## THIRD_PARTY_NOTICES

Derived from FramaLuna/biomodeling at revision 26398972906232e13594984687654f7341765254.

https://github.com/FramaLuna/biomodeling/tree/26398972906232e13594984687654f7341765254/src/creature

The Odin creature generator, seven JSON plans and twenty PNG detail maps come from
`src/creature`. Mesh types and surface validation derive from the upstream model exporter.
Changes include local allocation, muscle envelopes, Mirai rig roles and texture packing.
The checkout has no top-level software license. Confirm redistribution rights before release.
