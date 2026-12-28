package prefab

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "mirai:asset"
import "mirai:cook/author"
import importer "mirai:cook/import"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

// Prefabs built from what an importer read, written as mirai scene write
// writes a scene: through a world of the game, so each component is in the
// layout the game declares it with.

Error :: enum u8 {
    None,
    Empty,   // the model has no nodes: there is nothing to instantiate
    Write,   // the document could not be built
    Save,
    Invalid_Hierarchy,
    Id_Collision,
    Missing_Physics_Decorator,
    Missing_Animation_Decorator,
    Duplicate_Decorator,
    Missing_Component,
}

Model_Report :: struct {
    entities:int,
    cut_names:int, // names longer than a core.Name holds
}

// The prefab of a model as the asset id at path: the root of its import,
// which the parts the import wrote name as their owner, in the types of the
// game info describes. source is where it came from (Import_Report.prefab_info).
model_prefab :: proc(model:^importer.Imported_Model,assets:^importer.Import_Report,types:^asset.Types,info:^core.World_Info,id:base.Asset_Id,name,path:string,source:^asset.Import_Info=nil,allocator:=context.allocator) -> (report:Model_Report,error:Error) {
    count:=len(model.nodes)
    if count==0 {return {},.Empty}
    if info==nil || asset.scene_path_kind(path)!=asset.KIND_PREFAB {return {},.Write}
    hooks:=decorators(info) or_return
    ids,roots:=node_ids(model.nodes) or_return
    scene:asset.Scene
    if asset.scene_init(&scene,types,id,allocator,asset.KIND_PREFAB)!=.None {return {},.Write}
    defer asset.scene_destroy(&scene)
    top:=base.Entity_Id(0)
    animated:=assets.animation_id!={} || len(model.skeletons)>0
    if roots!=1 || animated {
        top=base.Entity_Id(base.name_hash("prefab placement"))
        if !entity_add(&scene,top,0,name,core.TRANSFORM_IDENTITY,&report) {return report,.Write}
    }
    rig_ids,rig_error:=make([]base.Entity_Id,len(model.skeletons),context.temp_allocator)
    if rig_error!=nil {return report,.Write}
    for skeleton,i in model.skeletons {
        if i>=len(assets.skeleton_ids) {return report,.Write}
        rig_ids[i]=top
        if len(model.skeletons)>1 {
            rig_ids[i]=base.Entity_Id(base.name_hash(skeleton.name,base.name_hash("prefab rig")))
            if !entity_add(&scene,rig_ids[i],top,skeleton.name,core.TRANSFORM_IDENTITY,&report) {return report,.Write}
        }
    }
    // Choose the same skinned mesh for the rig even when the source changes traversal order.
    primary,primary_error:=make([]base.Entity_Id,len(rig_ids),context.temp_allocator)
    if primary_error!=nil {return report,.Write}
    for node,i in model.nodes {
        if node.mesh<0 {continue}
        if node.mesh>=len(model.meshes) || node.mesh>=len(assets.mesh_ids) {return report,.Write}
        mesh:=&model.meshes[node.mesh]
        if len(mesh.skin)==0 {continue}
        s:=mesh.skeleton
        if s<0 || s>=len(rig_ids) {return report,.Write}
        if primary[s]==0 || ids[i]<primary[s] {primary[s]=ids[i]}
    }
    shown_by_rig,shown_error:=make([]bool,count,context.temp_allocator)
    bone_rig,bone_error:=make([]int,count,context.temp_allocator)
    if shown_error!=nil || bone_error!=nil {return report,.Write}
    for node,i in model.nodes {
        bone_rig[i]=-1
        for skeleton,s in model.skeletons {
            for bone in skeleton.bones {if bone.target==node.target {bone_rig[i]=s;break}}
            if bone_rig[i]>=0 {break}
        }
        _,light:=node.light.?
        if node.mesh>=0 {
            mesh:=&model.meshes[node.mesh]
            animated||=len(mesh.morphs)>0
            if len(mesh.skin)>0 && primary[mesh.skeleton]==ids[i] {
                shown_by_rig[i]=true
                ids[i]=rig_ids[mesh.skeleton]
            }
        } else if bone_rig[i]>=0 && !light {ids[i]=0}
    }
    if animated && hooks.animation==nil {return report,.Missing_Animation_Decorator}
    for node,i in model.nodes {
        own:=ids[i]
        if own==0 {continue}
        if !shown_by_rig[i] {
            parent:=top
            transform:=node.transform
            ancestor:=node.parent
            for ancestor>=0 {
                if ids[ancestor]!=0 && !shown_by_rig[ancestor] {parent=ids[ancestor];break}
                transform=mm.transform_compose(model.nodes[ancestor].transform,transform)
                ancestor=model.nodes[ancestor].parent
            }
            // A point or a spot does not read the scale of its entity: the scale of
            // its node goes into its radius and the length of its tube, along +X.
            effective_radius:f32
            effective_length:f32
            if light,has:=node.light.?;has {
                switch light.kind {
                case .Rect:
                    transform.scale.x*=light.size.x;transform.scale.y*=light.size.y
                case .Point,.Spot:
                    scale:=[3]f32{abs(transform.scale.x),abs(transform.scale.y),abs(transform.scale.z)}
                    effective_length=light_tube_length(light,node.name,assets)*scale.x
                    effective_radius=light_radius(light,effective_length>0,node.name,assets)*(max(scale.y,scale.z) if effective_length>0 else max(scale.x,scale.y,scale.z))
                case .Directional:
                }
            }
            if !entity_add(&scene,own,parent,node.name,core.Transform(transform),&report) {return report,.Write}
            if light,has:=node.light.?;has && !model_light(&scene,own,light,effective_radius,effective_length,node.name,assets) {return report,.Write}
        }
        if node.mesh>=0 {
            shown:=render.Mesh_Renderer{mesh=assets.mesh_ids[node.mesh],shape=.None,shadows=true}
            if asset.scene_set(&scene,own,"Mesh_Renderer",&shown)!=.None {return report,.Write}
            if len(model.meshes[node.mesh].collision.colliders)>0 {
                if hooks.collider==nil {return report,.Missing_Physics_Decorator}
                if hooks.collider(&scene,own)!=.None {return report,.Write}
            }
        }
        if !node.visible {
            hidden:=render.Hidden{}
            if asset.scene_set(&scene,own,"Hidden",&hidden)!=.None {return report,.Write}
        }
    }
    // One root, the model's own or the entity that wraps several: the scene is a prefab.
    root,rooted:=asset.prefab_root(&scene)
    if !rooted {return report,.Write}
    if hooks.animation!=nil {
        source:=Prefab_Animation{info=info,model=model,clip=assets.animation_id,root=root,rigs=rig_ids,
            entities=ids,bone_rig=bone_rig,shown_by_rig=shown_by_rig}
        if hooks.animation(&scene,&source)!=.None {return report,.Write}
    }
    // Before import metadata, every table after the entities is a component.
    // Check the decorators' output too, before writing through the game world.
    for &table in scene.doc.tables[1:] {
        if _,ok:=core.world_table_index_of_hash(core.world_ref(nil,info),table.name_hash);!ok {
            return report,.Missing_Component
        }
    }
    if asset.import_put(&scene.doc,types,source)!=.None {return report,.Write}
    scratch:author.Scratch_World
    defer author.scratch_world_free(&scratch)
    bytes,problem:=author.scene_file_bytes(&scene,types,info,&scratch)
    if problem!="" {return report,.Write}
    os.make_directory_all(filepath.dir(path))
    if _,write_error:=serial.file_write_changed(path,bytes);write_error!=.None {return report,.Save}
    report.entities=asset.scene_entity_count(&scene)
    return report,.None
}

// Fold each full name and its occurrence under this parent into the parent's hash.
// Include nodes folded into rigs or skipped in the scene. Labels can be truncated
// and animation paths can be empty or shared by siblings.
@(private)
node_ids :: proc(nodes:[]importer.Imported_Node) -> (ids:[]base.Entity_Id,roots:int,error:Error) {
    Sibling :: struct {parent:base.Entity_Id,name:string}
    counts,counts_error:=make(map[Sibling]u64,len(nodes),context.temp_allocator)
    seen,seen_error:=make(map[base.Entity_Id]bool,len(nodes),context.temp_allocator)
    rows,rows_error:=make([]base.Entity_Id,len(nodes),context.temp_allocator)
    if counts_error!=nil || seen_error!=nil || rows_error!=nil {return nil,0,.Write}
    for node,i in nodes {
        if node.parent < -1 || node.parent>=i {return nil,0,.Invalid_Hierarchy}
        key:=Sibling{name=node.name}
        if node.parent<0 {roots+=1} else {key.parent=rows[node.parent]}
        ordinal:=counts[key]
        counts[key]=ordinal+1
        path:=base.hash_mix(u64(key.parent),base.name_hash(key.name))
        id:=base.Entity_Id(base.hash_mix(path,ordinal))
        if id==0 || id in seen {return nil,0,.Id_Collision}
        rows[i],seen[id]=id,true
    }
    return rows,roots,.None
}

@(private="file")
light_finite :: #force_inline proc "contextless" (v:f32) -> bool {return !math.is_nan(v) && !math.is_inf(v,0)}

@(private="file")
light_tube_length :: proc(light:importer.Imported_Light,name:string,assets:^importer.Import_Report) -> f32 {
    if !light_finite(light.length) || light.length<0 {
        append(&assets.warnings,fmt.aprintf("the light of %s has an invalid length of %v: treated as a sphere",name,light.length,allocator=assets.allocator))
        return 0
    }
    return light.length
}

@(private="file")
light_radius :: proc(light:importer.Imported_Light,tube:bool,name:string,assets:^importer.Import_Report) -> f32 {
    fallback:=render.POINT_LIGHT_DEFAULT.radius if light.kind==.Point else render.SPOT_LIGHT_DEFAULT.radius
    r,has:=light.radius.?
    if !has {r=fallback} else if !light_finite(r) || r<0 {
        append(&assets.warnings,fmt.aprintf("the light of %s has an invalid radius of %v: given %.2f m",name,r,fallback,allocator=assets.allocator))
        r=fallback
    }
    return max(r,0.01) if tube else r
}

@(private="file")
light_multiplier :: proc(value:Maybe(f32),field,name:string,assets:^importer.Import_Report) -> f32 {
    v,has:=value.?
    if !has {return 1}
    if !light_finite(v) || v<0 {
        append(&assets.warnings,fmt.aprintf("the light of %s has an invalid %s of %v: given 1",name,field,v,allocator=assets.allocator))
        return 1
    }
    return v
}

// The light of a node as the light of its entity: they shine toward -Z of
// their node, in the units of Imported_Light.
@(private="file")
model_light :: proc(scene:^asset.Scene,entity:base.Entity_Id,light:importer.Imported_Light,radius,length:f32,name:string,assets:^importer.Import_Report) -> bool {
    shadows:=light.shadows.? or_else true
    indirect:=light_multiplier(light.indirect,"indirect",name,assets)
    scattering:=light_multiplier(light.scattering,"scattering",name,assets)
    switch light.kind {
    case .Directional:
        sun:=render.Sun{color=light.color,illuminance=light.intensity,disc=true,shadows=shadows,indirect=indirect,scattering=scattering}
        return asset.scene_set(scene,entity,"Sun",&sun)==.None
    case .Point:
        point:=render.Point_Light{color=light.color,intensity=light.intensity,range=light_range(light),radius=radius,length=length,shadows=shadows,indirect=indirect,scattering=scattering}
        return asset.scene_set(scene,entity,"Point_Light",&point)==.None
    case .Spot:
        angle:=clamp(light.outer_cone,render.SPOT_MIN,render.SPOT_MAX)
        if angle!=light.outer_cone {
            append(&assets.warnings,fmt.aprintf("the spot of %s has an outer cone of %.1f°, out of 1° to 89°: it was given %.1f°",name,light.outer_cone*mm.DEG_PER_RAD,angle*mm.DEG_PER_RAD,allocator=assets.allocator))
        }
        inner:=light.inner_cone/angle if light_finite(light.inner_cone) else 0
        if inner<0 || inner>1 {
            append(&assets.warnings,fmt.aprintf("the spot of %s has an inner cone of %.1f°, out of 0° to its outer cone of %.1f°: it was given %.1f°",name,light.inner_cone*mm.DEG_PER_RAD,angle*mm.DEG_PER_RAD,clamp(inner,0,1)*angle*mm.DEG_PER_RAD,allocator=assets.allocator))
            inner=clamp(inner,0,1)
        }
        spot:=render.Spot_Light{color=light.color,intensity=light.intensity,range=light_range(light),radius=radius,length=length,angle=angle,inner=inner,shadows=shadows,indirect=indirect,scattering=scattering}
        return asset.scene_set(scene,entity,"Spot_Light",&spot)==.None
    case .Rect:
        rect:=render.Rect_Light{color=light.color,luminance=light.intensity,range=light_range(light),shadows=shadows,indirect=indirect,scattering=scattering}
        return asset.scene_set(scene,entity,"Rect_Light",&rect)==.None
    }
    return true
}

// Where a light stops: its range, or without one, where what it gives a
// surface that faces it falls to LIGHT_REACH lux; a rectangle gives as many
// candelas as nits times its area. The lights of a scene need one.
@(private="file")
light_range :: proc(light:importer.Imported_Light) -> f32 {
    if light.range>0 {return light.range}
    candelas:=light.intensity
    if light.kind==.Rect {candelas*=light.size.x*light.size.y}
    return math.sqrt(max(candelas,0)/LIGHT_REACH)
}

@(private="file")
LIGHT_REACH :: 0.5 // lux

@(private)
entity_add :: proc(scene:^asset.Scene,id,parent:base.Entity_Id,name:string,transform:core.Transform,report:^Model_Report) -> bool {
    label:core.Name
    if !base.text_set(label.text[:],name) {report.cut_names+=1}
    if _,error:=asset.scene_entity_add(scene,id,parent,base.text_get(label.text[:]));error!=.None {return false}
    transform:=transform
    return asset.scene_set(scene,id,"Transform",&transform)==.None
}

// Imports a model of one of formats: its assets and, when it has nodes, the
// prefab of its hierarchy, which the report lists last. keep, when given,
// receives the model that was read; its caller destroys it.
model_import :: proc(path:string,formats:[]importer.Format,options:importer.Import_Options,allocator:=context.allocator,keep:^importer.Imported_Model=nil) -> (report:importer.Import_Report,error:importer.Error) {
    model:importer.Imported_Model
    if model,error=importer.import_model(path,formats,options,allocator);error.code!=.None {return}
    defer if keep!=nil {keep^=model} else {importer.model_destroy(&model)}
    return model_write(&model,path,options,allocator)
}

// Writes a model read from path as model_import does: its assets and the
// prefab of its hierarchy; only its clips with Import_Settings.skeleton.
model_write :: proc(model:^importer.Imported_Model,path:string,options:importer.Import_Options,allocator:=context.allocator) -> (report:importer.Import_Report,error:importer.Error) {
    options:=options
    registry:asset.Registry
    defer asset.registry_destroy(&registry)
    importer.skeleton_resolve(model,&options,&registry)
    if _,onto:=importer.settings_skeleton(options.settings);len(model.nodes)>0 && !onto && options.world==nil {
        return {},importer.error_make(.Write,"the prefab of %s needs the game types from the project's editor library: %s",path,author.BUILD_FIX)
    }
    if _,onto:=importer.settings_skeleton(options.settings);len(model.nodes)>0 && !onto {
        // Before the meshes and textures, which take most of an import.
        if why:=prefab_lacks(model,options.world);why!="" {
            return {},importer.error_make(.Write,"the prefab of %s could not be written: %s",path,why)
        }
    }
    return importer.import_write(model,options,allocator,write_prefab)
}

// The plugin a prefab of the model needs and the project has not; "" for none.
@(private)
prefab_lacks :: proc(model:^importer.Imported_Model,info:^core.World_Info) -> string {
    hooks,e:=decorators(info)
    if e!=.None {return ""} // model_prefab says it
    animated:=len(model.skeletons)>0 || len(model.animations)>0
    collides:=false
    for node in model.nodes {
        if node.mesh<0 || node.mesh>=len(model.meshes) {continue}
        mesh:=&model.meshes[node.mesh]
        animated||=len(mesh.morphs)>0
        collides||=len(mesh.collision.colliders)>0
    }
    if animated && hooks.animation==nil {return LACKS_ANIMATION}
    if collides && hooks.collider==nil {return LACKS_PHYSICS}
    return ""
}

@(private) LACKS_ANIMATION :: "animation data needs the animation plugin's prefab decorator"
@(private) LACKS_PHYSICS :: "source colliders need the physics plugin's prefab decorator"

@(private)
write_prefab :: proc(model:^importer.Imported_Model,report:^importer.Import_Report,
    options:importer.Import_Options,name,path:string) -> (entities:int,problem:string) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    if options.world.schema!=nil {types.defaults=&options.world.schema.schema}
    built,err:=model_prefab(model,report,&types,options.world,report.prefab,name,path,
        &report.prefab_info,report.allocator)
    if err==.Missing_Physics_Decorator {
        return 0,LACKS_PHYSICS
    }
    if err==.Missing_Animation_Decorator {
        return 0,LACKS_ANIMATION
    }
    if err!=.None {return 0,fmt.tprintf("%v",err)}
    return built.entities,""
}
