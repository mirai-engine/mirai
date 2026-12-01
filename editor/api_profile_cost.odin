package editor

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:core"
import "mirai:editor/api"
import erender "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"

// profile.cost: what one frame of the viewport costs by mesh and by material
// (render.Cost), the costliest first, each named by its asset.

Api_Profile_Cost_Params :: struct {
    top:int `mirai:"optional,min=1,max=64,clamp,label=Meshes and materials in the answer, of each"`,
    dt:f32 `mirai:"optional,min=0.0001,max=0.25,unit=s,label=Of each frame a manual editor runs"`,
}
Api_Profile_Cost_Row :: struct {
    asset:string `mirai:"label=Its path, or its id when no file has it; a shape or the default material by name, else the handle of the mesh or the row of the material"`,
    copies:int `mirai:"label=Of a slot of it, drawn"`,
    triangles:int `mirai:"label=Of those copies"`,
    pixels:int `mirai:"label=Opaque pixels it ends up owning"`,
}
Api_Profile_Cost :: struct {
    total:Api_Profile_Cost_Row `mirai:"label=Of every mesh"`,
    meshes:[]Api_Profile_Cost_Row `mirai:"label=The costliest first, by the triangles drawn; none that cost nothing"`,
    materials:[]Api_Profile_Cost_Row `mirai:"label=The costliest first, by their pixels"`,
    notes:[]string `mirai:"label=How to read it"`,
}

@(private)
api_profile_cost :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Cost_Params)
    r:=s.app.renderer
    if r==nil {api.call_fail(call,api.SERVER_ERROR,"This editor has no renderer: it runs without a GPU");return}
    if ok,_:=api_view_wait(s,call,p.dt,time.tick_now());!ok {return}
    if api_frames(s,1,p.dt)==0 {api.call_fail(call,api.SERVER_ERROR,"The viewport drew no frame of the scene");return}
    cost,problem:=gpu.renderer_cost(r,context.temp_allocator)
    if problem!="" {api.call_failf(call,api.SERVER_ERROR,"%s: a panel covers the viewport or Play shows it from its own process; uncover it and call profile.cost again",problem);return}
    api.call_result(call,Api_Profile_Cost)^=profile_cost_answer(s.app.assets,shown_world(s),cost,p.top,call.allocator)
}

// The answer of a count: its rows named by the assets of a (nil: by handle),
// a mesh made at run time by what it is and the entity of w that shows it,
// the costliest top of each.
profile_cost_answer :: proc(a:^host.Assets,w:core.World_Ref,cost:gpu.Cost,top:int,allocator:=context.allocator) -> (out:Api_Profile_Cost) {
    context.allocator=allocator
    Named :: struct {row:gpu.Cost_Row,name:string}
    row_of :: proc(row:gpu.Cost_Row,name:string) -> Api_Profile_Cost_Row {
        return {asset=strings.clone(name),copies=int(row.copies),triangles=int(row.triangles),pixels=int(row.pixels)}
    }
    mesh_names,material_names:=profile_cost_names(a,w,len(cost.meshes),len(cost.materials))
    meshes:=make([dynamic]Named,context.temp_allocator)
    total:gpu.Cost_Row
    for row,handle in cost.meshes {
        if row=={} {continue}
        append(&meshes,Named{row,mesh_names[handle] if mesh_names[handle]!="" else fmt.tprintf("mesh %d",handle)})
        total.copies+=row.copies;total.triangles+=row.triangles;total.pixels+=row.pixels
    }
    materials:=make([dynamic]Named,context.temp_allocator)
    for row,index in cost.materials {
        if row=={} {continue}
        append(&materials,Named{row,material_names[index] if material_names[index]!="" else fmt.tprintf("material row %d",index)})
    }
    slice.sort_by(meshes[:],proc(x,y:Named) -> bool {return x.row.triangles>y.row.triangles})
    slice.sort_by(materials[:],proc(x,y:Named) -> bool {
        return x.row.pixels>y.row.pixels || x.row.pixels==y.row.pixels && x.row.triangles>y.row.triangles
    })
    out.total=row_of(total,"")
    out.meshes=make([]Api_Profile_Cost_Row,min(top,len(meshes)))
    for &row,i in out.meshes {row=row_of(meshes[i].row,meshes[i].name)}
    out.materials=make([]Api_Profile_Cost_Row,min(top,len(materials)))
    for &row,i in out.materials {row=row_of(materials[i].row,materials[i].name)}
    notes:=make([dynamic]string)
    append(&notes,"The last frame of the viewport, as it was drawn. A copy is one slot of one chain of an instance: a mesh of several slots counts several")
    out.notes=notes[:]
    return
}

// The asset of each mesh handle and each material row of a, in the temporary
// allocator; "" where none is known. A mesh made at run time has no file: it
// is named by what its maker said it is and by the entity of w that shows it.
@(private="file")
profile_cost_names :: proc(a:^host.Assets,w:core.World_Ref,meshes,materials:int) -> (mesh_names,material_names:[]string) {
    mesh_names=make([]string,meshes,context.temp_allocator)
    material_names=make([]string,materials,context.temp_allocator)
    if materials>0 {material_names[0]="the default material"}
    if a==nil {return}
    shown:=make(map[base.Asset_Id]core.Entity,context.temp_allocator)
    if w.info!=nil {
        if renderers:=core.world_table_of(w,erender.Mesh_Renderer);renderers!=nil {
            for value,row in renderers.values[:core.count(renderers)] {
                if value.mesh!={} && host.assets_mesh_generated(a,value.mesh) && value.mesh not_in shown {shown[value.mesh]=renderers.entities[row]}
            }
        }
    }
    for id,ref in a.index {
        text:[base.ASSET_ID_TEXT]u8
        #partial switch ref.kind {
        case .Mesh:
            handle:=int(a.meshes[ref.index].handle)
            if handle>=meshes {continue}
            if a.meshes[ref.index].generated {
                mesh_names[handle]=profile_cost_generated_name(a,w,id,shown[id] or_else core.NONE)
                continue
            }
            mesh_names[handle]=strings.clone(host.assets_name(a,id,&text),context.temp_allocator)
        case .Material:
            row:=int(a.materials[ref.index].row)
            if row>0 && row<materials {material_names[row]=strings.clone(host.assets_name(a,id,&text),context.temp_allocator)}
        }
    }
    for shape in host.Shape {
        if shape==.None || !a.shapes_ready[shape] {continue}
        handle:=int(a.shapes[shape].handle)
        if handle<meshes && mesh_names[handle]=="" {mesh_names[handle]=fmt.tprintf("the shape %v",shape)}
    }
    return
}

// "terrain chunk of Landscape/Terrain (entity 0x...)": what a mesh made at
// run time is, the nearest entity with a name over the one that shows it and
// that one, which scene.inspect takes; with no entity, its id.
@(private="file")
profile_cost_generated_name :: proc(a:^host.Assets,w:core.World_Ref,id:base.Asset_Id,e:core.Entity) -> string {
    what:=host.assets_mesh_label(a,id)
    if what=="" {what="generated mesh"}
    if e==core.NONE {
        text:[base.ASSET_ID_TEXT]u8
        return fmt.tprintf("%s %s, shown by no entity",what,base.asset_id_format(id,text[:]))
    }
    owner:=e
    for owner!=core.NONE && entity_name(w,owner)=="" {owner=entity_parent(w,owner)}
    entity_id:=api_entity_id(w,e)
    shown:=fmt.tprintf("id 0x%016x",u64(entity_id)) if entity_id!=0 else fmt.tprintf("handle 0x%016x",u64(e))
    if owner==core.NONE {return fmt.tprintf("%s of the entity with %s",what,shown)}
    return fmt.tprintf("%s of %s (entity %s)",what,api_entity_path(w,owner),shown)
}
