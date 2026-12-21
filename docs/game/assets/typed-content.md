# Typed content: scenes, prefabs, materials and characters

What the [content tool](content-tool.md) builds from the values of the game, with no JSON and no
ids picked by hand, and when an asset is made at run time instead.

## Build them

```odin
p:content.Scene_Doc
content.scene_begin(&w,&p,"props/crate.prefab")
content.entity_component(content.entity_add(&p,"Crate"),game.Crate{weight=3})
content.prefab_save(&p) // one root: other scenes place it
d:content.Scene_Doc
content.scene_begin(&w,&d,"arena/room.scene")
room:=content.entity_add(&d,"Room")
content.entity_component(content.entity_child(room,"Lamp"),game.Lamp{range=6})
placed:=content.entity_prefab(room,"Crate_1","props/crate.prefab")
content.entity_component(placed,core.Transform{position={2,0,4},rotation=1,scale=1})
gate:=content.scene_prefab(&d,"Gate","props/gate.prefab") // at the root
content.entity_component(content.entity_find(gate,"Door/Hinge"),game.Hinge{limit=90})
content.scene_save(&d)
rust:=content.material_write(&w,"surfaces/rust.mat",info,{tint},"rust_surface")
set,ok:=anim.character_calibrate(skeleton,clips,library,&w.world,{"Wave"})
if ok {content.document_write(&w,"characters/hero.character",set,anim.character_document)}
```

- An entity's id comes from the scene and its path (`Room/Lamp`), so a second run writes
  nothing; siblings need names of their own, and a file keeps its asset id. `entity_component`
  takes a stored component, checked against its ranges; on a placed prefab it is an override,
  and `entity_find` gives a member of one by its path under the placed root.
- A refused call says where and nothing is written. `scene_save` replaces the file;
  `content.scene_patch` edits one in place; `content.scene_write` takes the text document of
  `mirai scene` ([text-sources](text-sources.md#a-scene)).
- `material_write` takes `asset.MATERIAL_DEFAULTS` with the fields that change, a Surface program
  and its parameters, as `render.procedural_material` does. `document_write` writes the kind of a
  plugin from its `*_document` procedure; `anim.character_calibrate` makes the `.character` of a
  skeleton and an `.anim` (look, hands, grounding, stride warp, locomotion by clip names and the
  gestures named), as `animation.character.setup` does without measuring the clips.

## Run time or content tool

`render.procedural_mesh`, `procedural_texture` and `procedural_material` make assets in game
code, in memory, by name: rebuilt each run and never saved, for what depends on play (a seed, a
level the player edits). The content tool writes files once, for what the editor shows, the cook
ships and the history keeps (props, scenes, materials, tables). A shape built with `std/geom`
serves both. Use `content.mesh` to write it or `procedural_mesh` to make it live. With a list
of materials, each entry of `Mesh_Buffer.materials` selects the zero-based slot for one
triangle. Shared corners can belong to different slots. An empty list uses the default material.
