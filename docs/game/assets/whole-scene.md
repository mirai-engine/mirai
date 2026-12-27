# A whole scene through the API

A scene is a file of `assets/`, the source of the game, as a `.ui` is: an agent writes it through
the API, a person in the editor, and each edit reaches its file when its step ends. A prefab is a
scene whose kind is Prefab, with one root. Terrain, foliage and sea go in one file, the params of
one `batch`: its calls run in order, each finding what it needs by name
([terrain-foliage](../world/terrain-foliage.md)), and it stops at the first that fails.
`"transaction":true` makes what they edit of the scene one step of undo:

```json
{"transaction": true, "calls": [
{"method":"scene.new","params":{"path":"arena/main.scene"}},
{"method":"terrain.create","params":{"name":"Island","samples":257,"spacing":1,"at":[0,0,0],"heightmap":"assets/island/island.png","height_scale":40}},
{"method":"terrain.layer","params":{"entity":"Island","material":"island/sand.mat","tiling":6}},
{"method":"terrain.layer","params":{"entity":"Island","material":"island/grass.mat","height":[2.6,40],"slope":[0,42],"softness":[6,1.2]}},
{"method":"scene.write","params":{"entities":[{"name":"Plants","components":{"Pcg_Graph":{"source":"island/plants.pcg"},"Foliage":{},"Volume":{"shape":"Box","extents":[82,100,82]}}},{"name":"Sea","components":{"Volume":{"shape":"Plane"},"Fluid":{"density":1025},"Water":{},"Fluid_Waves":{}}},{"name":"Hut","prefab":"island/hut.prefab","position":[4,3,-2]}]}}
]}
```

`scene.new` with a `path` makes the scene there and fails if the file exists (`scene.open` opens
it).

```sh
mirai rpc --project . batch --file island.json
```

- Hills come from a heightmap of the project (a 16-bit PNG, `terrain.heightmap` exports the format)
  or from brushes (`terrain.edit`: `noise`, `raise`, `ramp`...), in the same file.
- A generated mesh, material or `.pcg` (a palm, the sand, where palms grow) is an asset a
  [content tool](content-tool.md) wrote; its path or id is what a layer and a graph name. The
  tool runs before this file; a scene laid out by rules is one it can write too.
- `scene.write` is how entities are made and changed, with the document of
  [a scene as text](text-sources.md#a-scene); what the call does not name stays. An
  entity with `prefab` is a linked instance of that one-root `.prefab`: what the call leaves out
  stays as the prefab gives it, and what it says of the children of the prefab, by their names,
  the instance holds.
- A param that is exactly `"$N"` or `"$N.path"` takes what call N answered, or a field of it:
  `"root":"$7.id"` is the entity call 7 made.
- The file is the recipe of a first version: to change the scene later, edit what it made
  (`scene.write`, `terrain.layer`), as with any scene.

## As a file of text

`mirai scene` reads and writes nested scene and prefab documents. Offline edits refresh component
layouts automatically. An open editor applies edits to its own workspace in one undo step.
Finish gestures, stop Play and leave Live before editing. Pass the `revision` from the read
to the next write or patch with `--revision R`. It covers the editor workspace or one offline
file. Read again before retrying a rejected edit. If an external edit blocks saving, save the
open document elsewhere to keep both versions. **Mirai > Reload from disk** or `document.reload`
accepts the disk version and clears local undo history on success.

With the editor closed, a batch holds the workspace lock. Each file is written atomically.
A failure stops the batch and leaves earlier successful writes in place.

```sh
mirai scene read arena/main.scene --out main.json
mirai scene write arena/main.scene main.json
mirai build editor .
mirai scene check
```

The document, with presets, placed prefabs and how entities are matched:
[text-sources.md](text-sources.md#a-scene).

## Typed content tools

To edit an existing scene, pass a `content.Scene_Patch` callback to
`content.scene_patch(&w, path, patch)`. The callback receives the loaded `asset.Scene`. Use its
persistent entity IDs with `content.scene_patch_get` and `content.scene_patch_set` to read or
replace a declared component by its Odin type:

```odin
patch_crate :: proc(w:^content.Writer, scene:^asset.Scene, data:rawptr) -> asset.Error {
    entity := (^base.Entity_Id)(data)^
    crate, found := content.scene_patch_get(w, scene, entity, game.Crate)
    if !found { return .Not_Found }
    crate.weight = 3
    return content.scene_patch_set(w, scene, entity, crate)
}

// In main, crate_id is the entity's persistent ID in the scene.
content.scene_patch(&w, "arena/crates.scene", patch_crate, &crate_id)
```

The callback can also use `asset.scene_entity_add`, `asset.scene_entity_rename`,
`asset.scene_entity_reparent` and `asset.scene_entities_remove`. The tool writes atomically
after a successful callback and leaves the file untouched when the bytes match.
