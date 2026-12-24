package author

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "mirai:asset"
import escene "mirai:engine/scene"
import "mirai:std/base"

// What the scenes of a project hold, for the Entity fields of one that name an
// entity of another: in the game such a field waits until the scene of its
// entity is loaded (escene.Unresolved_References). It names the entity by its
// Id in the world: the one its document gives it or, in a scene that loads as
// a section, that one combined with those of the references above it
// (escene.id_in).

@(private="file")
Level_Reference :: struct {entity:base.Entity_Id,scene:base.Asset_Id}

@(private="file")
Level :: struct {
    scene:base.Asset_Id,
    path:string,
    ids:[]base.Entity_Id,
    references:[]Level_Reference, // its sections
}

// The levels of a project, read the first time a field asks and again once the
// assets change.
Scene_Levels :: struct {
    arena:virtual.Arena,
    levels:map[base.Asset_Id]Level,
    revision:u64, // of the registry they were read at
}

scene_levels_destroy :: proc(levels:^Scene_Levels) {
    virtual.arena_destroy(&levels.arena)
    levels^={}
}

@(private="file")
level_of :: proc(scene:^asset.Scene,path:string,allocator:=context.allocator) -> Level {
    references:=make([dynamic]Level_Reference,allocator)
    if _,has:=asset.scene_component(scene,"Scene_Reference");has {
        for id in asset.scene_ids(scene) {
            if reference,found:=asset.scene_get(scene,id,"Scene_Reference",escene.Scene_Reference);found && reference.scene!={} {append(&references,Level_Reference{id,reference.scene})}
        }
    }
    return {scene.doc.id,path,slice.clone(asset.scene_ids(scene),allocator),references[:]}
}

// A scene that does not read is left out: the check of that scene says why.
@(private="file")
scene_levels_read :: proc(p:^Project) -> bool {
    registry:=p.assets.registry
    held:=&p.levels
    if held.levels!=nil && held.revision==registry.revision {return true}
    scene_levels_destroy(held)
    if virtual.arena_init_growing(&held.arena)!=nil {return false}
    kept:=virtual.arena_allocator(&held.arena)
    held.levels=make(map[base.Asset_Id]Level,kept)
    held.revision=registry.revision
    files:asset.Registry_Prefabs
    asset.registry_prefabs_init(&files,registry,context.temp_allocator)
    defer asset.registry_prefabs_destroy(&files)
    resolver:asset.Prefab_Resolver
    asset.resolver_init(&resolver,p.assets.types,asset.registry_prefab_files(&files),context.temp_allocator)
    defer asset.resolver_destroy(&resolver)
    for &file in registry.files {
        if file.state!=.Asset || file.kind!=asset.KIND_SCENE {continue}
        bytes,error:=asset.registry_read(registry,file.path,context.temp_allocator)
        scene:asset.Scene
        if error!=.None || asset.scene_read(&scene,p.assets.types,bytes,context.temp_allocator)!=.None {continue}
        // Its instances have what their prefabs have now, as the game loads it.
        if _,error=asset.scene_resolve(&resolver,&scene);error!=.None {continue}
        held.levels[file.id]=level_of(&scene,fmt.aprintf("%s",file.path,allocator=kept),kept)
    }
    return true
}

// The Id in the world an entity takes in a section somewhere under level,
// whose own entities take theirs with salt: wanted itself, or with of the one
// the entity wanted of the scene of takes. 0: none.
@(private="file")
level_placed :: proc(levels:map[base.Asset_Id]Level,level:Level,salt,wanted:base.Entity_Id,of:base.Asset_Id,above:^[dynamic]base.Asset_Id) -> base.Entity_Id {
    if slice.contains(above[:],level.scene) {return 0} // a cycle, which the game does not load
    append(above,level.scene)
    defer pop(above)
    for reference in level.references {
        inner:=levels[reference.scene] or_continue
        inside:=escene.id_in(salt,reference.entity)
        for id in inner.ids {
            placed:=escene.id_in(inside,id)
            if of=={} && placed==wanted || of==inner.scene && id==wanted {return placed}
        }
        if placed:=level_placed(levels,inner,inside,wanted,of,above);placed!=0 {return placed}
    }
    return 0
}

// Whether a section somewhere under level is the scene.
@(private="file")
level_reaches :: proc(levels:map[base.Asset_Id]Level,level:Level,scene:base.Asset_Id,above:^[dynamic]base.Asset_Id) -> bool {
    if slice.contains(above[:],level.scene) {return false}
    append(above,level.scene)
    defer pop(above)
    for reference in level.references {
        if reference.scene==scene {return true}
        if inner,known:=levels[reference.scene];known && level_reaches(levels,inner,scene,above) {return true}
    }
    return false
}

// Why a field of scene cannot name an entity its document does not have: ""
// when it is one of another scene of the project, by the Id it has in the
// world. path names the field.
@(private)
scene_outside_problem :: proc(p:^Project,scene:^asset.Scene,path:string,named:base.Entity_Id) -> string {
    if scene.doc.kind==asset.KIND_PREFAB {return fmt.tprintf("%s names 0x%016x, which is not an entity of the file: a prefab names only its own",path,u64(named))}
    if !scene_levels_read(p) {return "memory ran out"}
    // The scene as the document leaves it, in place of its file.
    levels:=make(map[base.Asset_Id]Level,context.temp_allocator)
    for id,level in p.levels.levels {levels[id]=level}
    levels[scene.doc.id]=level_of(scene,"",context.temp_allocator)
    above:=make([dynamic]base.Asset_Id,context.temp_allocator)
    for _,level in levels {
        if level_placed(levels,level,0,named,{},&above)!=0 {return ""}
    }
    section:Level
    for id,level in levels {
        if id==scene.doc.id || !slice.contains(level.ids,named) {continue}
        referenced:=false
        for _,holder in levels {for reference in holder.references {referenced||=reference.scene==id}}
        // In the worlds that have both, one that is a section keeps the Id of its document only when this one is under it.
        if !referenced || level_reaches(levels,level,scene.doc.id,&above) {return ""}
        if section.scene=={} || level.path<section.path {section=level}
    }
    if section.scene=={} {return fmt.tprintf("%s names 0x%016x, which is not an entity of the file nor of another scene of the project",path,u64(named))}
    placed:=level_placed(levels,levels[scene.doc.id],0,named,section.scene,&above)
    if placed==0 {
        // The least of all, whatever the order of the map.
        for _,level in levels {
            if at:=level_placed(levels,level,0,named,section.scene,&above);at!=0 && (placed==0 || at<placed) {placed=at}
        }
    }
    return fmt.tprintf("%s names 0x%016x of %s, which loads as a section: in the world that entity is 0x%016x; name it by that id",path,u64(named),section.path,u64(placed))
}
