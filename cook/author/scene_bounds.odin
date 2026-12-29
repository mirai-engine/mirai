package author

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import "mirai:engine/volume"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import mm "mirai:std/math"

// The box of a section, from the bounds its scene was cooked with. A
// Scene_Reference a document gives without extents, or gives another scene
// without them, takes those of what the scene holds: its meshes, shapes and
// volumes, the places of its entities and the sections it references. What a
// plugin draws (a terrain) is not known here. Extents a document gives stay
// as they are, and mirai scene check says when the scene outgrew them.

// Half a section at least, along each axis: a flat floor still holds who stands on it.
SECTION_HALF_MIN :: f32(0.5)
// How far past its box a scene reaches before the check says so: a share of the box, and metres.
SECTION_OUTGROWN :: f32(0.05)
SECTION_OUTGROWN_MIN :: f32(0.5)

// The extents that hold a scene around its origin, up to a centimetre more;
// false for a scene that does not read or holds nothing.
scene_extents :: proc(a:Assets,scene:base.Asset_Id) -> (extents:[3]f32,ok:bool) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena,context.allocator,context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    context.allocator=mem.dynamic_arena_allocator(&arena)
    b:=Scene_Bounds{a=a,shapes={allocator=context.allocator},meshes=make(map[base.Asset_Id]mm.Aabb)}
    box:=scene_bounds(&b,scene,0)
    if mm.aabb_is_empty(box) {return}
    for &half,i in extents {
        half=max(math.ceil(max(abs(box.min[i]),abs(box.max[i]))*100-1e-3)/100,SECTION_HALF_MIN)
        if !(half<=max(f32)) {return {},false}
    }
    return extents,true
}

@(private="file")
Scene_Bounds :: struct {
    a:Assets,
    shapes:host.Assets, // the shapes, with no renderer
    meshes:map[base.Asset_Id]mm.Aabb,
}

@(private="file")
scene_bounds :: proc(b:^Scene_Bounds,id:base.Asset_Id,depth:int) -> (box:mm.Aabb) {
    box=mm.AABB_EMPTY
    record,found:=asset.registry_find(b.a.registry,id)
    if !found || !asset.scene_kind(record.kind) || depth>=escene.REFERENCE_DEPTH {return}
    bytes,read:=asset.registry_read(b.a.registry,record.path)
    s:asset.Scene
    if read!=.None || asset.scene_read(&s,b.a.types,bytes)!=.None {return}
    files:asset.Registry_Prefabs
    asset.registry_prefabs_init(&files,b.a.registry)
    defer asset.registry_prefabs_destroy(&files)
    resolver:asset.Prefab_Resolver
    asset.resolver_init(&resolver,b.a.types,asset.registry_prefab_files(&files))
    defer asset.resolver_destroy(&resolver)
    if _,error:=asset.scene_resolve(&resolver,&s);error!=.None {return}

    ids:=asset.scene_ids(&s)
    placements,placed:=make([]mm.Mat4,len(ids)),make([]bool,len(ids))
    for entity,row in ids {
        place:=scene_place(&s,row,placements,placed,0)
        box=mm.aabb_add_point(box,place[3].xyz)
        local:=mm.AABB_EMPTY
        renderer_start:=erender.MESH_RENDERER_DEFAULT
        if renderer,has:=asset.scene_get(&s,entity,"Mesh_Renderer",erender.Mesh_Renderer,&renderer_start);has {
            if renderer.mesh!={} {local=mesh_box(b,renderer.mesh)}
            else if shape:=host.assets_shape(&b.shapes,renderer.shape);shape!=nil {local={shape.bounds_min,shape.bounds_max}}
        }
        volume_start:=volume.VOLUME_DEFAULT
        if zone,has:=asset.scene_get(&s,entity,"Volume",volume.Volume,&volume_start);has {local=mm.aabb_merge(local,volume_box(zone))}
        if reference,has:=asset.scene_get(&s,entity,"Scene_Reference",escene.Scene_Reference);has && reference.scene!={} {
            local=mm.aabb_merge(local,{-reference.extents,reference.extents} if reference.extents!={} else scene_bounds(b,reference.scene,depth+1))
        }
        if !mm.aabb_is_empty(local) {box=mm.aabb_merge(box,mm.aabb_transform(local,place))}
    }
    return
}

// Where the entity of a row is in its scene.
@(private="file")
scene_place :: proc(s:^asset.Scene,row:int,placements:[]mm.Mat4,placed:[]bool,depth:int) -> mm.Mat4 {
    if placed[row] {return placements[row]}
    start:=core.TRANSFORM_IDENTITY
    local,has:=asset.scene_get(s,asset.scene_ids(s)[row],"Transform",core.Transform,&start)
    if !has {local=start}
    m:=mm.transform_matrix(transmute(mm.Transform)local)
    if above:=asset.scene_parents(s)[row];above!=0 && depth<len(placed) {
        if parent,found:=asset.scene_entity_find(s,above);found {m=scene_place(s,parent,placements,placed,depth+1)*m}
    }
    placements[row],placed[row]=m,true
    return m
}

@(private="file")
mesh_box :: proc(b:^Scene_Bounds,id:base.Asset_Id) -> mm.Aabb {
    if box,known:=b.meshes[id];known {return box}
    box:=mm.AABB_EMPTY
    if record,found:=asset.registry_find(b.a.registry,id);found && record.kind==asset.KIND_MESH {
        file:asset.Asset
        if asset.registry_open(b.a.registry,record.path,&file)==.None {
            if info,error:=asset.asset_row(&file,b.a.types,"mesh",asset.Mesh_Info);error==.None {box={info.bounds_min,info.bounds_max}}
            asset.asset_close(&file)
        }
    }
    b.meshes[id]=box
    return box
}

// The box of a volume with an end around it; a volume of the whole world or
// under a plane, and an outline, whose loop is of its Spline, give none.
@(private="file")
volume_box :: proc "contextless" (v:volume.Volume) -> mm.Aabb {
    half:[3]f32
    switch v.shape {
    case .Unbounded,.Plane,.Outline: return mm.AABB_EMPTY
    case .Box:      half=v.extents
    case .Sphere:   half=v.extents.x
    case .Capsule:  half={v.extents.x,v.extents.y+v.extents.x,v.extents.x}
    case .Cylinder: half={v.extents.x,v.extents.y,v.extents.x}
    case .Cone:     half={max(v.extents.x,v.extents.z),v.extents.y,max(v.extents.x,v.extents.z)}
    }
    return {-half,half}
}

// Gives the extents of its scene to the Scene_Reference in bytes, as schema
// lays it out, when it has none and current, what the entity had (nil: no
// component), does not already say so: a scene without extents is written
// back as it is. The extents given; zero: none.
@(private)
section_extents_fill :: proc(a:Assets,schema:^serial.Schema,type:serial.Type_Index,bytes,current:[]u8) -> (extents:[3]f32) {
    scene_at,extents_at:=-1,-1
    for field in serial.schema_fields(schema,type) {
        switch field.name {
        case "scene": scene_at=int(field.offset)
        case "extents": extents_at=int(field.offset)
        }
    }
    if scene_at<0 || extents_at<0 {return}
    scene:=(^base.Asset_Id)(raw_data(bytes[scene_at:][:size_of(base.Asset_Id)]))
    given:=(^[3]f32)(raw_data(bytes[extents_at:][:size_of([3]f32)]))
    if scene^=={} || given^!={} {return}
    if current!=nil && mem.compare(current[scene_at:][:size_of(base.Asset_Id)],bytes[scene_at:][:size_of(base.Asset_Id)])==0 &&
       mem.compare(current[extents_at:][:size_of([3]f32)],bytes[extents_at:][:size_of([3]f32)])==0 {return}
    if derived,ok:=scene_extents(a,scene^);ok {
        given^=derived
        return derived
    }
    return
}

// What the check says of the boxes of the sections of a scene: those a
// player streams by that have none, and those their scene reaches out of.
@(private)
scene_advise :: proc(p:^Project,path:string,said:^strings.Builder,shown:string,settings:[]project.Setting,scene:base.Asset_Id) -> (problems:int) {
    a:=p.assets
    bytes,read:=asset.registry_read(a.registry,path,context.temp_allocator)
    s:asset.Scene
    if read!=.None || asset.scene_read(&s,a.types,bytes,context.temp_allocator)!=.None {return}
    files:asset.Registry_Prefabs
    asset.registry_prefabs_init(&files,a.registry,context.temp_allocator)
    defer asset.registry_prefabs_destroy(&files)
    resolver:asset.Prefab_Resolver
    asset.resolver_init(&resolver,a.types,asset.registry_prefab_files(&files),context.temp_allocator)
    defer asset.resolver_destroy(&resolver)
    if _,error:=asset.scene_resolve(&resolver,&s);error!=.None {return}
    for &storage in p.info.storages {
        if !host.provider_is(&storage,.Editor,Scene_Check_Provider) {continue}
        provider:Scene_Check_Provider
        storage.default(&provider)
        if provider.check!=nil {problems+=provider.check(&s,settings,shown,said)}
    }
    scene_materials(a,&s,scene,said,shown)
    if _,has:=asset.scene_component(&s,"Scene_Reference");!has {return}
    names:=asset.scene_names(&s)
    for id,row in asset.scene_ids(&s) {
        reference,has:=asset.scene_get(&s,id,"Scene_Reference",escene.Scene_Reference)
        if !has || reference.scene=={} || reference.extents=={} && reference.rule!=.Spatial {continue}
        extents,known:=scene_extents(a,reference.scene)
        if !known {continue}
        name:=serial.text_field(names[row][:])
        if reference.extents=={} {
            fmt.sbprintfln(said,"%s: advice: the section %s streams by distance and has no box: extents %v hold its scene",shown,name,extents)
            continue
        }
        past:=extents-reference.extents*(1+SECTION_OUTGROWN)
        if max(past.x,past.y,past.z)>SECTION_OUTGROWN_MIN {
            fmt.sbprintfln(said,"%s: advice: the scene of the section %s reaches out of its box, extents %v: %v hold it, and [0,0,0] written takes them",shown,name,reference.extents,linalg.max(extents,reference.extents))
        }
    }
    return
}

Scene_Check_Provider :: struct {
    check:proc(scene:^asset.Scene,settings:[]project.Setting,path:string,out:^strings.Builder) -> int,
}

scene_materials :: proc(a:Assets,s:^asset.Scene,scene:base.Asset_Id,said:^strings.Builder,shown:string) {
    sunlit:=false
    for id,i in asset.scene_ids(s) {
        sun,has:=asset.scene_get(s,id,"Sun",erender.Sun)
        if !has || sun.illuminance<=0 || asset.scene_component_off(s,id,base.name_hash("Sun")) {continue}
        sunlit ||= sun.illuminance>=10000
        if !sun.shadows && sun.indirect==0 {
            fmt.sbprintfln(said,"%s: advice: %s Sun has neither shadows nor indirect light",shown,serial.text_field(asset.scene_names(s)[i][:]))
        }
    }
    closure:=make([dynamic]u32,context.temp_allocator)
    asset.registry_closure(a.registry,scene,&closure)
    for index in closure {
        record:=&a.registry.files[index]
        if record.kind!=asset.KIND_MATERIAL {continue}
        bytes,read:=asset.registry_read(a.registry,record.path,context.temp_allocator)
        file:asset.Asset
        if read!=.None || asset.asset_take(&file,bytes,context.temp_allocator)!=.None {continue}
        defer asset.asset_close(&file)
        view,error:=asset.material_view(&file,a.types)
        if error!=.None {continue}
        for note in material_advice(view.info,sunlit) {
            if note!="" {fmt.sbprintfln(said,"%s: advice: %s: %s",shown,record.path,note)}
        }
    }
}

material_advice :: proc(m:^asset.Material_Info,sunlit:bool) -> (notes:[3]string) {
    if m.program[0]!=0 {return}
    peak:=max(m.emission.r,m.emission.g,m.emission.b)
    if peak<=0 && !m.unlit && m.transmission<=0 && m.maps.base_color.texture=={} &&
       max(m.base_color.r,m.base_color.g,m.base_color.b)<0.02 && m.metallic<0.05 {
        notes[0]="black dielectric: check base_color and its texture"
    }
    if peak>0 && m.maps.base_color.texture!={} && m.maps.emission.texture=={} {
        notes[1]="flat emission over textured albedo: set maps.emission.texture to preserve detail"
    }
    if sunlit && peak>0 && peak<10 && m.emission_mode==.Physical {
        notes[2]="physical emission below 10 nits may disappear in daylight"
    }
    return
}
