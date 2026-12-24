# Modules that join: bases, stations, dry rooms under water

The `modular` plugin (`"modular"` in `plugins`, with `physics`) joins parts at their ports and
floods or drains the air they hold. What a part costs, what breaks a hull and what pumps it out
are the game's.

## The parts

- `Module` on the root of a part: what a join places.
- `Port` on an entity under it, at the opening, facing out along its forward (-Z). `kind` is a
  named value of the game (`PORT_HATCH :: modular.Port_Kind(1)`): only ports of the same kind
  mate. `sealed` closes it. `mate` is the port it is joined to; code writes it.
- `Enclosure` on the entity of the air of the part: a dry volume, a `Fluid` of density 0 and a
  higher `priority` in a `Volume` of shape `Box`, `Outline`, `Sphere`, `Capsule` or `Cylinder`
  ([water](water-fog.md)). `flood` and `drain` are how fast the fluid rises and falls in it, m/s.

```json
{"method":"scene.write","params":{"root":"Room","entities":[{"components":{"Module":{}},
  "children":[
    {"name":"Air","components":{"Volume":{"shape":"Box","extents":[2,1.25,2]},
      "Fluid":{"density":0,"priority":1},"Enclosure":{"flood":0.25,"drain":0.1}}},
    {"name":"Door","position":[2,0,0],"rotation_deg":[0,-90,0],"components":{"Port":{}}}]}]}}
```

## Join and separate

A step with `^modular.Modular_Requests`:

```odin
modular.join(requests,door,other_door)   // places the Module of door: the two meet face to face
modular.separate(requests,door)          // unlinks them; nothing moves
modular.seal(requests,door,true)         // closes or opens a hatch or bulkhead
```

A join moves the whole part with its colliders, so navigation builds again the tiles it touches.
One that cannot be leaves everything as it was and is a problem of the port in
`engine.diagnostics`: `modular.port` (no `Port`, or no `Module` over it), `modular.kind`,
`modular.joined` (separate it first), `modular.same` (both of one part), `modular.place`.

## Dry or flooded

Parts joined through ports that are not sealed share their air: one hull. A port neither joined
nor sealed is open; under a fluid it lets it in, and the fluid rises in every enclosure of the
hull up to the highest open port under it (a hatch in the floor floods nothing, one in the
ceiling everything). Join or seal the port and it drains at `drain`.

- How much of an enclosure is flooded is `Fluid.fill` of its volume, 0 to 1 of its height from
  the floor: physics, the drawn water, a swimmer and a save all read that one value. A game may
  write it too (a pump, a breach it decides).
- `Enclosure.breach` is the open port that lets the fluid in, or none: where to show the leak.
- A save keeps `Port.mate`, `Port.sealed` and `Fluid.fill`: a base loads as it was left.

## Pitfalls that fail silently

- An `Enclosure` that is not on a dry volume under a `Module` floods nothing: `modular.enclosure`.
- A port faces out along -Z of its entity: one turned inward joins the parts overlapped.
