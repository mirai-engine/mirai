package foliage

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import volume "mirai:engine/volume"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"
import physics "plugins:physics/runtime"

// The sink of what a Pcg_Graph places on the CPU (plugins/pcg): the Foliage
// on the same entity draws the cells its graph generated, without an entity
// per instance, as batches per cell, layer and part (engine/render
// batch_stage), and the physics gives each cell a static body with a shape per
// instance of a layer that collides (physics.odin). What a layer places is
// its look: a mesh, drawn as the Foliage says, or a prefab, drawn as its
// Mesh_Renderers say. Each instance keeps its original mesh and the common
// renderer selects its triangle level. A cell publishes its batches together
// once all its parts are ready.

@(component,far,description="Draws and collides what the Pcg_Graph of this entity places: a batch per cell and layer, swaying in the wind, and a static body per cell for the layers that collide.")
Foliage :: struct {
    wind:f32 `mirai:"min=0"`,    // how much the wind moves a layer that places a mesh; a prefab with a Foliage_Sway at its root sways by its own
    flutter:f32 `mirai:"min=0"`, // how much the wind flutters its leaves on top, by the red and the green of its vertex colors
    shadows:bool,                // a layer that places a mesh casts shadows; the parts of a prefab, as their Mesh_Renderer says
    rays:bool,                   // reflections and the indirect light see what it draws
    preset:physics.Collision_Preset, // of the hulls of a mesh that collides; a prefab collides as its colliders say
}

FOLIAGE_DEFAULT :: Foliage{wind=1,shadows=true,rays=true}

Look :: struct {
    layer:u32,           // the id of its layer
    asset:base.Asset_Id, // a .mesh, or a prefab
    prefab:bool,
    scale:[2]f32,        // of the layer: across, lowest and highest
    height:[2]f32,       // along y, times the scale across
    wind,flutter:f32,
    casts_shadow,ray_visible:bool,
    collides:bool,
    spacing:f32, // local metres between interchangeable points
}

// The looks of the layers of a source, in its order: by the Foliage for a
// mesh, by the Foliage_Sway of its root for a prefab that has one.
looks_make :: proc(out:^[dynamic]Look,s:^pcg.Pcg_Source,f:Foliage,assets:^host.Assets) -> bool {
    clear(out)
    if reserve(out,len(s.layers))!=nil {return false}
    for &l in s.layers {
        look:=Look{layer=l.id,asset=l.asset,scale=l.scale,height=l.height}
        look.wind,look.flutter,look.casts_shadow,look.ray_visible=f.wind,f.flutter,f.shadows,f.rays
        look.collides=l.collides
        if l.tier==.Meso && l.kind==.Scatter && l.filler && !l.collides && l.density>0 {
            // Treat sparse filler as a patch at most 2.58 m across.
            look.spacing=1/math.sqrt(max(l.density,0.15))
        }
        if assets!=nil && l.asset!={} {
            if file,found:=asset.registry_find(&assets.registry,l.asset);found && file.kind==asset.KIND_PREFAB {
                look.prefab=true
                if document:=host.assets_scene(assets,l.asset);document!=nil {
                    if sway,swaying:=prefab_sway(document,&assets.types);swaying {look.wind,look.flutter=sway.wind,sway.flutter}
                }
            }
        }
        append(out,look)
    }
    // Authored points can sit outside the layer's scatter scale range; expand
    // the look's scale/height bounds so culling reach covers them.
    for &cell in s.cells {
        for pt in cell.points {
            if _,idx:=pcg.source_layer(s,pt.layer);idx>=0 {
                look:=&out[idx]
                horiz:=max(pt.scale.x,pt.scale.z)
                look.scale[1]=max(look.scale[1],horiz)
                if horiz>0 {look.height[1]=max(look.height[1],pt.scale.y/horiz)}
            }
        }
    }
    return true
}

// The ids of the layers of looks with their index, by id, into ids.
looks_ids :: proc(looks:[]Look,ids:^[dynamic][2]u32) -> bool {
    if resize(ids,len(looks))!=nil {return false}
    for look,i in looks {ids[i]={look.layer,u32(i)}}
    slice.sort_by(ids[:],proc(a,b:[2]u32) -> bool {return a[0]<b[0]})
    return true
}

// The index of the look of a layer id, through ids (looks_ids); -1 for none.
look_index :: proc "contextless" (ids:[][2]u32,layer:u32) -> int {
    low,high:=0,len(ids)
    for low<high {mid:=(low+high)/2;if ids[mid][0]<layer {low=mid+1} else {high=mid}}
    return low<len(ids) && ids[low][0]==layer?int(ids[low][1]):-1
}

// The batches of the cells of each Foliage, kept by world: each world
// publishes its own and takes them with it when it is freed.
@(storage,life="world_host")
Foliage_Resident :: struct {
    app:^host.App,
    world:core.World_Id, // the world it publishes in
    owners:[dynamic]Resident_Owner,
    prefabs:[dynamic]Resident_Prefab,
    winds:[dynamic]Wind_Zone,     // the zones of wind cells that cast swaying shadows stand in
    zones:volume.Index,           // of the Wind zones, which the cells take their wind by
    zones_hash:u64,               // of where the zones are, not of their values
    zones_revision:u64,           // counts the changes of where the zones are
    epoch:u64,     // of the batches of the renderer (render.batches_epoch)
    structure:u64, // of the assets, when the meshes of the batches were resolved
    wind:volume.Gpu_Wind, // what the frame gives the shaders of the wind (foliage_wind.slang), in the world: each view takes it relative to its origin
    trample:Foliage_Trample,
    instances_left:int,
    work:Build_Work,
    stats:Foliage_Resident_Stats,
    sways:core.Entity_Map(Resident_Sway), // the mesh entities that sway (Foliage_Sway), by entity
    sway_groups:Sway_Groups,              // the batches they share
    sway_seen:Sway_Seen,
    sway_epoch,sway_structure,sway_zones:u64, // the batches_epoch, assets structure and zones_revision they were drawn at
    sway_outlines:Sway_Outlines,
}
// What the foliage of a world built: the times an owner was, the versions of
// cells shown, the blocks prepared and the instances of them, of every part,
// the bytes sent to the
// renderer, the instances of blocks a version kept as they were, the
// versions let go before they showed, those of them the renderer or the
// memory refused, and the most frames one took to show.
Foliage_Resident_Stats :: struct {builds,cells,batches,instances,bytes,kept,cancelled,refused,frames:u64}
Resident_Owner :: struct {
    entity:core.Entity,
    source:base.Asset_Id, // of its graph
    foliage:Foliage,      // the values it was built with
    epoch:u64,            // of the entry of Pcg_Data its looks were made from
    loads:u32,
    revision,wants:u32,   // of its generated graph when its cells were matched with it
    count:int,            // of the cells of that graph then
    transform:mm.Transform, // the frame of its cells (pcg.graph_frame)
    zones:u64,    // the revision of the zones of wind its cells were keyed by
    marked:u64,   // the hash of the marks of its instances then (Marked_Owner)
    cells:[dynamic]Resident_Cell, // in the order of their coordinates, those its graph generated
    looks:[dynamic]Look,          // by index of the layer in its source
    ids:[dynamic][2]u32,          // looks_ids of looks
    types:[dynamic]Type_Draw,     // by look
    parts:[dynamic]Part_Draw,
    sways:bool,                   // one of its layers casts swaying shadows (Batch_Desc.sway)
    built:bool,   // its looks and cells are those of its source, transform and graph
    pending:bool, // some of its cells wait for the budget of a frame, or for memory
    verify:bool,  // the assets changed without saying which: what its looks resolve to is compared with print
    print:u64,    // of what its looks resolved to (types_draw): the meshes, materials and placements of their parts
}
// The batches of a cell its graph generated, at a revision, while the graph
// keeps it.
Resident_Cell :: struct {
    coord:[2]i32,
    revision:u32,  // of the generated cell it was built from
    zone:i32,      // the zone of wind it sways in (wind_zone_at), at `at`
    at:[3]f32,     // the middle of its instances in the world
    marked:u64,    // the hash of the marks of its instances (marked_cell)
    built:bool,
    stale:bool,    // it waits for the budget of a frame to be built again
    batches:[dynamic]Resident_Batch,
    picks:[dynamic]u64,
    next:Cell_Next,
    refused:u32, // versions of it refused in a row since one showed (cell_next_refuse)
    wait:u32,    // frames it still gives its turn to the other cells before its next version is prepared again
}
// A batch of a cell: a block of the instances of a layer, a part of it (0
// for a mesh).
Resident_Batch :: struct {
    layer:u32,
    part:u32,
    first:u32,   // of the instances of its layer the cell draws, in their order, the one its first is
    picks:[2]u32, // start and end in the cell ids, shared by all parts of the block
    hidden:bool, // prepared and not shown yet (render.batch_stage)
    key:u64,     // the print of what it draws and how (batch_print): a version that draws the same keeps it
    handle:render.Batch_Handle,
}

// The next version of a cell while it is prepared: its blocks, which the
// renderer hides, a few a frame within the instances of the frame, and the
// batches the cell shows that it keeps as they are. Nothing of it shows
// until every block is ready, and then all of it does in one frame
// (cell_show); what the cell showed stays until then, and stays if what the
// version is prepared from changes first (cell_next_cancel), or if the
// renderer or the memory refuse any of it (cell_next_refuse).
Cell_Next :: struct {
    batches:[dynamic]Resident_Batch,
    picks:[dynamic]u64,
    zone:i32,       // the zone of wind it sways in, at `at`: those of the cell once it shows
    at:[3]f32,
    revision:u32,   // of the generated cell it is prepared from; of the version refused while the cell waits
    marked:u64,     // and the hash of its marks
    preparing:bool, // some of it is prepared
    whole:bool,     // all of it is: it waits for the renderer to hold its blocks
    frames:u64,     // it has been prepared for
}

// The parts of a prefab some layer shows, read once while the assets keep it.
Resident_Prefab :: struct {
    id:base.Asset_Id,
    parts:[dynamic]Prefab_Part,
    read:bool,
}

// Each mesh part is a batch per cell.
Type_Draw :: struct {
    first,count:int, // of Resident_Owner.parts
    error:f32,       // the most of a transform its instances leave out (part_instance)
}
Part_Draw :: struct {
    desc:render.Batch_Desc,
    placement:mm.Mat4,
    identity:bool,
}

// What building the cells reuses.
Build_Work :: struct {
    instances:[dynamic]render.Batch_Instance,
    colors:[dynamic]u32,  // of each of instances, what it shows of its own (render.batch_color)
    order:[dynamic]u32,   // the instances of the cell it draws by look, in their order
    firsts:[dynamic]u32,  // where those of the look of each index start in order, and their end
    cursor:[dynamic]u32,
    // The cell whose next version the instances of a frame cut short: order,
    // and firsts stay those of its instances, and no other cell
    // starts, until all of it is prepared.
    open:bool,
    look:int,  // the look its next block is of
    at:u32,    // the first instance of that block, of those of the look
    form:int,  // next mesh part
    spent:int, // instances it cost so far
    block_print:u64, // print of the open block, computed once when form == 0
    cells:[dynamic]Resident_Cell,
    builds:[dynamic]scene.Resident_Order, // the cells to build, by index, nearest first
}

build_work_destroy :: proc(w:^Build_Work) {
    delete(w.instances);delete(w.colors);delete(w.order);delete(w.firsts);delete(w.cursor)
    delete(w.cells);delete(w.builds)
    w^={}
}

@(private)
resident_cell_free :: proc(resident:^Foliage_Resident,cell:^Resident_Cell) {
    cell_next_cancel(resident,cell)
    if resident.app!=nil {for b in cell.batches {render.batch_remove(resident.app.renderer,b.handle)}}
    delete(cell.picks);cell.picks=nil
    delete(cell.batches)
    cell.batches=nil
    cell.built=false
    cell.refused,cell.wait=0,0
}

@(private)
resident_owner_free :: proc(resident:^Foliage_Resident,owner:^Resident_Owner) {
    for &cell in owner.cells {resident_cell_free(resident,&cell)}
    delete(owner.cells);delete(owner.looks);delete(owner.ids);delete(owner.types);delete(owner.parts)
    owner.cells,owner.looks,owner.ids,owner.types,owner.parts=nil,nil,nil,nil,nil
}

@(private)
resident_forget :: proc(resident:^Foliage_Resident) {
    for &owner in resident.owners {
        for &cell in owner.cells {resident_cell_free(resident,&cell)}
        clear(&owner.cells)
        owner.built=false
    }
    clear(&resident.winds)
}

@(private)
resident_sweep :: proc(resident:^Foliage_Resident,all:=false) {
    for i:=len(resident.winds)-1;i>=0;i-=1 {
        used:=false
        if !all {for &owner in resident.owners {used||=wind_zone_used(resident.winds[i].zone,&owner)}}
        used||=!all && sway_zone_used(resident,resident.winds[i].zone)
        if !used {unordered_remove(&resident.winds,i)}
    }
}

foliage_resident_free :: proc(resident:^Foliage_Resident) {
    for &owner in resident.owners {resident_owner_free(resident,&owner)}
    clear(&resident.owners)
    resident_sweep(resident,true)
    sways_free(resident)
    for &prefab in resident.prefabs {delete(prefab.parts)}
    delete(resident.owners);delete(resident.prefabs);delete(resident.winds)
    trample_free(resident)
    volume.index_destroy(&resident.zones)
    build_work_destroy(&resident.work)
    resident^={}
}

@(private)
memory_problem :: proc(problems:^core.Problems,e:core.Entity,what:string) {
    core.report(problems,e,"foliage.memory","out of memory for %s; it is tried again: free memory, or give the graph fewer layers or a lower density",what)
}

@(private)
bytes_of :: proc "contextless" (values:[]$T) -> []u8 {return transmute([]u8)runtime.Raw_Slice{raw_data(values),len(values)*size_of(T)}}

// Groups the instances of a cell by look, in one pass: work.order holds the
// indices of those it draws, those of the look of index i from
// work.firsts[i] to work.firsts[i+1], each look in the order they were
// placed. Layers without a look are left out.
placed_group :: proc(looks:[]Look,ids:[][2]u32,placed:[]pcg.Placed,work:^Build_Work,picks:^[dynamic]u64) -> bool {
    n:=len(looks)
    if resize(&work.firsts,n+1)!=nil {return false}
    for &first in work.firsts {first=0}
    for p in placed {
        i:=look_index(ids,p.layer)
        if i<0 {continue}
        work.firsts[i+1]+=1
    }
    for i in 1..=n {work.firsts[i]+=work.firsts[i-1]}
    if resize(&work.order,int(work.firsts[n]))!=nil || resize(&work.cursor,n)!=nil || resize(picks,len(work.order))!=nil {return false}
    copy(work.cursor[:],work.firsts[:n])
    for p,k in placed {
        i:=look_index(ids,p.layer)
        if i<0 {continue}
        work.order[work.cursor[i]]=u32(k)
        picks^[work.cursor[i]]=p.id
        work.cursor[i]+=1
    }
    return true
}

// An instance as a batch draws it, carried by the frame of its graph.
batch_instance_of :: proc "contextless" (p:pcg.Placed,frame:mm.Transform) -> render.Batch_Instance {
    return render.batch_instance(mm.transform_point(frame,p.position),frame.rotation*p.rotation,p.scale*frame.scale)
}

// Only changes to placement, marks, assets or wind zones rebuild batches.
@(step="late",loops="game editor",stage="end")
foliage_render :: proc(
    resident:^Foliage_Resident,data:core.Ref(pcg.Pcg_Data),generated:core.Ref(pcg.Pcg_Generated),marks:core.Ref(Foliage_Marks),
    foliages:^core.Table(Foliage,.Read),graphs:^core.Table(pcg.Pcg_Graph,.Read),worlds:^core.Table(core.World_Transform,.Read),
    id:core.World_Id,app:^host.App,problems:^core.Problems,
) {
    if resident==nil || data.ptr==nil || app.renderer==nil || app.assets==nil {return}
    a:=app.assets
    context.allocator=app.allocator
    resident.app,resident.world=app,id
    changed:=false
    if resident.epoch!=render.batches_epoch(app.renderer) {
        resident_forget(resident)
        resident.epoch=render.batches_epoch(app.renderer)
    }
    if resident.structure!=a.structure {
        changes,complete:=host.assets_structure_changes(a,resident.structure)
        all:=false
        // A change that names no asset, or more than the log holds, does not
        // say what changed: each owner resolves its looks again and is built
        // again only if they resolve to something else (owner_publish).
        verify:=!complete
        for change in changes {
            if change.id=={} {verify=true;continue}
            all||=structure_touches(resident,change.id)
        }
        resident.structure=a.structure
        if all {
            // A mesh, material or prefab they show changed: every cell is
            // built again, and what is made of them, as any cooking.
            for &prefab in resident.prefabs {delete(prefab.parts)}
            clear(&resident.prefabs)
            for &owner in resident.owners {
                for &cell in owner.cells {resident_cell_free(resident,&cell)}
                owner.built,owner.verify=false,false
            }
            resident_sweep(resident)
        } else if verify {
            for &prefab in resident.prefabs {delete(prefab.parts)}
            clear(&resident.prefabs)
            for &owner in resident.owners {owner.verify=true}
        }
    }
    // Owners whose entity left, or whose graph shows another source, take their batches with them.
    for i:=len(resident.owners)-1;i>=0;i-=1 {
        owner:=&resident.owners[i]
        graph,graphed:=core.get(graphs,owner.entity)
        if core.has(foliages,owner.entity) && graphed && graph.source==owner.source {continue}
        resident_owner_free(resident,owner)
        unordered_remove(&resident.owners,i)
        changed=true
    }
    resident.instances_left=INSTANCES_A_FRAME
    for row in 0..<core.count(foliages) {
        e:=core.entity_at(foliages,row)
        f:=core.at(foliages,row)
        graph,graphed:=core.get(graphs,e)
        if !graphed {
            core.report(problems,e,"foliage.graph","this Foliage draws nothing: its entity has no Pcg_Graph; give it one, whose layers place what it draws")
            continue
        }
        entry:=pcg.data_find(data.ptr,graph.source)
        world,placed:=core.get(worlds,e)
        gen:=pcg.generated_graph(generated.ptr,e)
        if entry==nil || !placed || gen==nil || len(entry.source.compiled)!=len(entry.source.layers) {
            // A ready version waiting on the GPU still owns its hidden blocks.
            for &held in resident.owners {
                if held.entity!=e || !held.pending {continue}
                for &cell in held.cells {cell_next_cancel(resident,&cell)}
                held.pending,held.count=false,-1 // match the cells again when the graph returns
                break
            }
            continue
        }
        owner:^Resident_Owner
        for &held in resident.owners {if held.entity==e {owner=&held;break}}
        if owner==nil {
            if _,err:=append(&resident.owners,Resident_Owner{entity=e,source=graph.source});err!=nil {
                memory_problem(problems,e,"this Foliage, which is not drawn")
                continue
            }
            owner=&resident.owners[len(resident.owners)-1]
        }
        frame:=pcg.graph_frame(graph,world.transform)
        marking:=marked_owner(marks.ptr,e)
        marked:=marking.row!=nil?marking.hash:0
        if !owner_due(owner,entry,gen,f,frame,marked,resident.zones_revision) {continue}
        if resident.instances_left<=0 && owner.built && !owner.verify {continue}
        changed|=owner_publish(resident,owner,f,entry,gen,frame,marking,id,app,problems)
    }
    if changed {resident_sweep(resident)}
}

owner_due :: proc "contextless" (owner:^Resident_Owner,entry:^pcg.Pcg_Data_Entry,gen:^pcg.Generated_Graph,f:Foliage,frame:mm.Transform,marked,zones:u64) -> bool {
    if !owner.built || owner.pending || owner.verify {return true}
    if owner.epoch!=entry.epoch || owner.loads!=entry.loads || owner.foliage!=f || owner.transform!=frame {return true}
    if owner.revision!=gen.revision || owner.wants!=gen.wants || owner.count!=len(gen.cells) {return true}
    return owner.marked!=marked || owner.zones!=zones && owner.sways
}

// Whether a change of the assets names one an owner shows: the asset of a
// look, a prefab it read or a mesh of one of its parts.
@(private)
structure_touches :: proc(resident:^Foliage_Resident,id:base.Asset_Id) -> bool {
    for &prefab in resident.prefabs {
        if prefab.id==id {return true}
        for part in prefab.parts {if part.renderer.mesh==id {return true}}
    }
    for &owner in resident.owners {for look in owner.looks {if look.asset==id {return true}}}
    return false
}

// The parts of a prefab, read once while the assets keep it; nil without memory.
@(private)
resident_prefab :: proc(resident:^Foliage_Resident,a:^host.Assets,id:base.Asset_Id) -> ^Resident_Prefab {
    for &prefab in resident.prefabs {if prefab.id==id {return &prefab}}
    if _,err:=append(&resident.prefabs,Resident_Prefab{id=id});err!=nil {return nil}
    prefab:=&resident.prefabs[len(resident.prefabs)-1]
    if file:=host.assets_scene(a,id);file!=nil {prefab.read,_=prefab_parts(file,&a.types,&prefab.parts)}
    return prefab
}

@(private)
types_draw :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,f:Foliage,entry:^pcg.Pcg_Data_Entry,assets:^host.Assets,renderer:^render.Renderer,problems:^core.Problems) -> bool {
    clear(&owner.types);clear(&owner.parts)
    owner.sways=false
    owner.print=0
    if !looks_make(&owner.looks,&entry.source,f,assets) || !looks_ids(owner.looks[:],&owner.ids) {return false}
    name,other:[base.ASSET_ID_TEXT]u8
    print:=base.HASH_SEED
    for &look in owner.looks {
        draw:=Type_Draw{first=len(owner.parts)}
        pieces:[]Prefab_Part
        single:=[1]Prefab_Part{{renderer={mesh=look.asset,shadows=look.casts_shadow},placement=1}}
        switch {
        case look.asset=={}:
        case !look.prefab: pieces=single[:]
        case:
            prefab:=resident_prefab(resident,assets,look.asset)
            if prefab==nil {
                memory_problem(problems,owner.entity,"the prefab of a layer of this Foliage, which is not drawn")
                owner.verify=true // its looks are made again in the next frame
                break
            }
            if !prefab.read || len(prefab.parts)==0 {
                core.report(problems,owner.entity,"foliage.prefab","layer %d of source %s places prefab %s, which is not loaded or has no Mesh_Renderer under a single root; give the layer a prefab with meshes, or a mesh",look.layer,host.assets_name(assets,entry.id,&name),host.assets_name(assets,look.asset,&other))
            }
            pieces=prefab.parts[:]
            look.casts_shadow=false
            for piece in pieces {look.casts_shadow||=piece.renderer.shadows}
        }
        for piece in pieces {
            desc,ok:=render.batch_desc(assets,piece.renderer,slots=piece.slots)
            if !ok {
                core.report(problems,owner.entity,"foliage.mesh","layer %d of source %s places mesh %s, which is not loaded; give the layer a .mesh or a prefab of the assets",look.layer,host.assets_name(assets,entry.id,&name),host.assets_name(assets,piece.renderer.mesh,&other))
                continue
            }
            desc.flags={}
            if piece.renderer.shadows {desc.flags+={.Casts_Shadow}}
            if look.ray_visible {desc.flags+={.Ray_Visible}}
            desc.object_id=u64(owner.entity)
            part:=Part_Draw{desc=desc,placement=piece.placement,identity=piece.placement==1}
            if !look.prefab {
                part.desc.group_spacing=look.spacing*max(abs(owner.transform.scale.x),abs(owner.transform.scale.z))
            }
            low,high,known:=render.mesh_bounds(renderer,desc.mesh)
            // Metres from where its largest instance stands to its farthest point.
            size:=linalg.length(linalg.max(linalg.abs(low),linalg.abs(high)))*look.scale[1]*max(look.height[1],1)
            // The hook bends every part where bodies trampled it (y), sways it
            // in the wind (x) and flutters its leaves (z); the views cull it by
            // boxes that hold how far all move it, and the maps near the eye by
            // how far it sways.
            part.desc.vertex=hook_vertex(look)
            if known {
                part.desc.reach=hook_reach(look,max(high.y,0)*look.scale[1]*max(look.height[1],1))
                part.desc.sway=shadow_sway(look,high.y,size) if piece.renderer.shadows else 0
                owner.sways||=part.desc.sway>0
            }
            append(&owner.parts,part)
            print=part_print(print,assets,part,low,high)
        }
        draw.count=len(owner.parts)-draw.first
        print=base.hash64(bytes_of([]Look{look}),print~u64(draw.count))
        append(&owner.types,draw)
    }
    owner.print=print
    return true
}

// The print of a part as a look resolves it (Resident_Owner.print): its mesh
// and the box of it, its placement, the rows of its materials and their
// values. Rebuild only when one of these changes.
@(private)
part_print :: proc(print:u64,a:^host.Assets,part:Part_Draw,low,high:[3]f32) -> u64 {
    d:=part.desc
    h:=mix(print,d.mesh)
    h=mix(h,d.material)
    h=mix(h,d.slot_materials)
    h=mix(h,d.flags)
    h=mix(h,d.vertex)
    h=mix(h,part.placement)
    h=mix(h,[2][3]f32{low,high})
    if a!=nil {
        if d.material!=0 {h=mix(h,host.assets_material_values(a,u32(d.material)))}
        for row in d.slot_materials {if row!=0 {h=mix(h,host.assets_material_values(a,row-1))}}
    }
    return h
}

@(private)
mix :: proc(h:u64,value:$T) -> u64 {
    value:=value
    return base.hash64(([^]u8)(&value)[:size_of(T)],h)
}

// The print of a block of the instances of a layer: each as it is placed in
// its graph, in their order, and what it shows of its own.
@(private)
block_print :: proc(placed:[]pcg.Placed,block:[]u32,marks:[]Marked) -> (print:u64) {
    for at in block {
        p:=placed[at]
        print=mix(print,[11]f32{p.position.x,p.position.y,p.position.z,real(p.rotation),imag(p.rotation),jmag(p.rotation),kmag(p.rotation),p.scale.x,p.scale.y,p.scale.z,transmute(f32)marked_color(marks,p.id)})
    }
    return
}

// The print of a batch (Resident_Batch.key): the block it draws
// (block_print), every value it is drawn with, where the part it draws sits
// under each instance and the frame of its graph.
@(private)
batch_print :: proc(block:u64,d:render.Batch_Desc,placement:mm.Mat4,frame:mm.Transform) -> u64 {
    h:=mix(block,d.mesh)
    h=mix(h,d.material)
    h=mix(h,d.slot_materials)
    h=mix(h,d.tint)
    h=mix(h,[3]u32{d.layers,u32(transmute(u8)d.flags),d.wind})
    h=mix(h,[3]f32{d.reach,d.sway,d.group_spacing})
    h=mix(h,d.vertex)
    h=mix(h,d.object_id)
    h=mix(h,linalg.matrix_flatten(d.basis))
    h=mix(h,placement)
    return mix(h,[10]f32{frame.position.x,frame.position.y,frame.position.z,real(frame.rotation),imag(frame.rotation),jmag(frame.rotation),kmag(frame.rotation),frame.scale.x,frame.scale.y,frame.scale.z})
}

// The box of a cell in the frame of its graph, as residency measures it.
@(private)
cell_box :: proc "contextless" (cell_size:f32,coord:[2]i32) -> (low,high:[3]f32) {
    corner:=pcg.cell_corner(cell_size,coord)
    return {corner.x,-pcg.POSITION_MAX,corner.z},{corner.x+cell_size,pcg.POSITION_MAX,corner.z+cell_size}
}

@(private)
coord_before :: proc "contextless" (a,b:[2]i32) -> bool {return a.y<b.y || a.y==b.y && a.x<b.x}

@(private)
owner_publish :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,f:Foliage,entry:^pcg.Pcg_Data_Entry,gen:^pcg.Generated_Graph,transform:mm.Transform,marking:Marked_Owner,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (changed:bool) {
    inputs:=owner.epoch!=entry.epoch || owner.loads!=entry.loads || owner.foliage!=f || owner.transform!=transform
    all:=!owner.built || inputs
    // Its looks are made again when what they are made of may have changed;
    // cells that only wait for the budget of a frame keep them.
    retype:=all || owner.verify
    verify:=owner.verify && !all
    same_graph:=owner.revision==gen.revision && owner.wants==gen.wants && owner.count==len(gen.cells)
    owner.epoch,owner.loads,owner.foliage,owner.transform,owner.source=entry.epoch,entry.loads,f,transform,entry.id
    owner.revision,owner.wants,owner.count=gen.revision,gen.wants,len(gen.cells)
    owner.marked=marking.row!=nil?marking.hash:0
    rezone:=owner.zones!=resident.zones_revision && owner.sways
    owner.zones=resident.zones_revision
    work:=&resident.work
    owner.pending,owner.verify=false,false
    changed=true
    if retype {
        // The next versions of its cells were prepared from the looks it had.
        for &cell in owner.cells {cell_next_cancel(resident,&cell)}
        print:=owner.print
        typed:=types_draw(resident,owner,f,entry,app.assets,app.renderer,problems)
        if typed && verify && owner.print!=print {all=true}
        if !typed {
            memory_problem(problems,owner.entity,"the layers of this Foliage")
            owner.pending,owner.built=true,false
            return
        }
    }
    matched:=!all && same_graph
    // Room for its cells and their order before any of them changes: without
    // it they keep what they show, and are matched with the graph again; the
    // one being prepared gives its turn to the cells of the other Foliage.
    if reserve(&work.cells,len(gen.cells))!=nil || reserve(&work.builds,max(len(gen.cells),len(owner.cells)))!=nil {
        memory_problem(problems,owner.entity,"the cells of this Foliage, which keep what they show")
        for &cell in owner.cells {
            if !cell.next.whole {cell_next_cancel(resident,&cell)}
            cell.stale||=all
        }
        owner.count,owner.pending=-1,true
        return
    }
    if !matched {
        // The cells the graph built and those held, both in the order of their coordinates.
        clear(&work.cells)
        j:=0
        for &cell in gen.cells {
            if !cell.built {continue}
            for j<len(owner.cells) && coord_before(owner.cells[j].coord,cell.coord) {resident_cell_free(resident,&owner.cells[j]);j+=1}
            held:=Resident_Cell{coord=cell.coord}
            if j<len(owner.cells) && owner.cells[j].coord==cell.coord {held=owner.cells[j];j+=1}
            append(&work.cells,held)
        }
        for ;j<len(owner.cells);j+=1 {resident_cell_free(resident,&owner.cells[j])}
        owner.cells,work.cells=work.cells,owner.cells
        clear(&work.cells)
    }
    clear(&work.builds)
    for &held,k in owner.cells {
        cell:=pcg.generated_cell(gen,held.coord)
        if cell==nil {cell_next_cancel(resident,&held);continue}
        _,marked_hash:=marked_cell(marking,held.coord)
        // Where the zones of wind changed, a cell whose zone is another sways in that one.
        rezoned:=rezone && (held.built && wind_zone_at(resident,held.at)!=held.zone || held.next.preparing && wind_zone_at(resident,held.next.at)!=held.next.zone)
        // What a version refused was prepared from changed: the next one does not wait.
        if held.wait>0 && (all || rezoned || held.next.revision!=cell.revision || held.next.marked!=marked_hash) {held.wait=0}
        // What its next version is prepared from changed: that one is let go, and the cell keeps what it shows.
        if held.next.preparing && (rezoned || held.next.revision!=cell.revision || held.next.marked!=marked_hash) {cell_next_cancel(resident,&held)}
        if all || rezoned || held.stale || !held.built || held.revision!=cell.revision || held.marked!=marked_hash {
            held.stale=true
            append(&work.builds,scene.Resident_Order{near=cell.near,index=u32(k)})
        }
    }
    slice.sort_by(work.builds[:],proc(a,b:scene.Resident_Order) -> bool {return a.near<b.near || a.near==b.near && a.index<b.index})
    for order in work.builds {
        held:=&owner.cells[order.index]
        marks,marked_hash:=marked_cell(marking,held.coord)
        if !cell_build(resident,owner,held,pcg.generated_cell(gen,held.coord),marks,marked_hash,id,app,problems) {owner.pending=true}
    }
    owner.built=true
    resident.stats.builds+=1
    name:[base.ASSET_ID_TEXT]u8
    for draw,i in owner.types {
        if draw.error<=PREFAB_ERROR {continue}
        look:=&owner.looks[i]
        core.report(problems,owner.entity,"foliage.prefab_transform","the parts of prefab %s of layer %d are drawn with up to %d%% of their transform left out: an instance of a batch holds a scale along each of its axes, without shear or mirror; give the parts of the prefab, and the Foliage entity, no scale under a rotation of their parents and no negative scale",host.assets_name(app.assets,look.asset,&name),look.layer,int(draw.error*100+0.5))
    }
    return
}

// Finish a block once started so a frame prepares fewer than the budget plus one block.
INSTANCES_A_FRAME :: 1 << 13
CELL_COST_MIN :: 128 // instances a cell costs at least: the batches it publishes
// Instances a batch of a cell holds at most: a layer of more is drawn in
// blocks of them, each mesh part prepared whole.
BLOCK_INSTANCES :: 1 << 12
POINTS_READ_COST :: 8 // points grouped, or compared with what a block shows, that cost as an instance prepared

// Morton order puts neighbours together without reordering picks, colors or authored points.
@(private)
group_scatter :: proc(items:[]render.Batch_Instance,placed:[]pcg.Placed,block:[]u32) {
    if len(items)<2 {return}
    spread :: proc(x:u32)->u32 {
        v:=(x | x<<8) & 0x00ff00ff
        v=(v | v<<4) & 0x0f0f0f0f
        v=(v | v<<2) & 0x33333333
        return (v | v<<1) & 0x55555555
    }
    low,high:=items[0].position,items[0].position
    for p in items {
        low=linalg.min(low,p.position)
        high=linalg.max(high,p.position)
    }
    scale:=65535/max(1024,high.x-low.x,high.z-low.z)
    keys:[BLOCK_INSTANCES]u64
    n:=0
    for p,i in items {
        if pcg.point_authored(placed[block[i]].id) {continue}
        v:=(p.position-low)*scale
        key:=spread(u32(v.x)) | (spread(u32(v.z))<<1)
        keys[n]=(u64(key)<<32)|u64(i)
        n+=1
    }
    slice.sort(keys[:n])
    for first:=0;first<n;first+=64 {
        count:=min(64,n-first)
        rank:=0
        // A full permutation spreads the survivors over the group at each density.
        for step in 0..<64 {
            k:=(step*37+21)%64
            if k>=count {continue}
            index:=u32(keys[first+k] & 0xffffffff)
            items[index].scale[3]=(u16(count-1)<<6) | u16(rank)
            rank+=1
        }
    }
}

// How much of the transform of a part may be left out before it is a problem.
PREFAB_ERROR :: f32(0.01)

// Frames a cell waits, at least and at most, before a version of it that was
// refused is prepared again (cell_next_refuse): 0.13 and 4.3 s at 60 frames
// a second. A version that took longer than the most waits as long as it took.
REFUSED_WAIT :: 8
REFUSED_WAIT_MAX :: 256

// Brings a cell to what its graph places there now: its next version is
// prepared as far as the instances of the frame go, and shown once the
// renderer holds every block of it. False while it is not shown: a cell
// whose version was refused gives its turn to the others while it waits.
@(private)
cell_build :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,cell:^pcg.Generated_Cell,marks:[]Marked,marked:u64,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (shown:bool) {
    if held.wait>0 {
        held.wait-=1
        return false
    }
    if held.next.preparing {held.next.frames+=1}
    if !held.next.whole {cell_prepare(resident,owner,held,cell.placed[:],cell.revision,marks,marked,id,app,problems) or_return}
    return cell_show(resident,owner,held,app,problems)
}

// Prepare each part in blocks, reusing unchanged batches. Publish the entire cell together.
@(private)
cell_prepare :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,placed:[]pcg.Placed,revision:u32,marks:[]Marked,marked:u64,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (whole:bool) {
    work:=&resident.work
    next:=&held.next
    if resident.instances_left<=0 {return false}
    transform:=owner.transform
    if !next.preparing {
        // The instances of another cell are grouped: this one waits for all of that one.
        if work.open {return false}
        next^={revision=revision,marked=marked,preparing=true,frames=1}
        // Its instances by look, the scratch of a block, its zone of wind, and every batch of the version.
        roomy:=placed_group(owner.looks[:],owner.ids[:],placed,work,&next.picks) && reserve(&work.instances,BLOCK_INSTANCES)==nil && reserve(&work.colors,BLOCK_INSTANCES)==nil && (!owner.sways || reserve(&resident.winds,len(resident.winds)+1)==nil)
        if roomy {
            batches:=1
            for draw,i in owner.types {
                count:=int(work.firsts[i+1]-work.firsts[i])
                batches+=(count+BLOCK_INSTANCES-1)/BLOCK_INSTANCES*max(draw.count,1)
            }
            roomy=reserve(&next.batches,batches)==nil
        }
        if !roomy {
            memory_problem(problems,owner.entity,"a cell of this Foliage, which keeps what it showed")
            return cell_next_refuse(resident,held)
        }
        // Its zone of wind is the one at the middle of its instances.
        next.at=held.at
        if len(placed)>0 {
            sum:=[3]f64{}
            for p in placed {at:=mm.transform_point(transform,p.position);sum+={f64(at.x),f64(at.y),f64(at.z)}}
            sum/=f64(len(placed))
            next.at={f32(sum.x),f32(sum.y),f32(sum.z)}
        }
        next.zone=wind_zone_at(resident,next.at)
        work.open,work.look,work.at,work.form,work.spent=true,0,0,0,0
        cell_cost(resident,len(placed)/POINTS_READ_COST)
    }
    owner_matrix:=mm.transform_matrix(transform)
    for ;work.look<len(owner.types);work.look,work.at=work.look+1,0 {
        i:=work.look
        draw,look:=&owner.types[i],&owner.looks[i]
        order:=work.order[work.firsts[i]:work.firsts[i+1]]
        if len(order)==0 {continue}
        parts:=owner.parts[draw.first:][:draw.count]
        for ;int(work.at)<len(order);work.at,work.form=work.at+BLOCK_INSTANCES,0 {
            block:=order[work.at:][:min(BLOCK_INSTANCES,len(order)-int(work.at))]
            start:=work.firsts[i]+work.at
            picks:=[2]u32{start,start+u32(len(block))}
            for ;work.form<len(parts);work.form+=1 {
                if resident.instances_left<=0 {return false}
                if work.form==0 {
                    work.block_print=block_print(placed,block,marks)
                    cell_cost(resident,len(block)/POINTS_READ_COST)
                }
                print:=work.block_print
                clear(&work.instances)
                clear(&work.colors)
                k:=work.form
                part:=&parts[k]
                desc:=part.desc
                desc.kind=.Foliage
                // What casts swaying shadows sways with the wind of the zone of the cell.
                if desc.sway>0 {desc.wind=wind_zone_take(resident,next.zone,next.at)}
                batch:=Resident_Batch{layer=look.layer,part=u32(k),first=work.at,picks=picks,key=batch_print(print,desc,part.placement,transform)}
                if batch_keep(resident,held,batch,len(block)) {continue}
                for at in block {
                    p:=placed[at]
                    append(&work.colors,marked_color(marks,p.id))
                    if part.identity {append(&work.instances,batch_instance_of(p,transform));continue}
                    instance,error:=part_instance(p,owner_matrix,part.placement)
                    draw.error=max(draw.error,error)
                    append(&work.instances,instance)
                }
                if desc.group_spacing>0 {group_scatter(work.instances[:],placed,block)}
                batch_prepare(resident,owner,held,batch,desc,id,app,problems) or_return
            }
        }
    }
    resident.instances_left-=max(CELL_COST_MIN-work.spent,0)
    work.open=false
    next.whole=true
    return true
}

@(private)
cell_cost :: proc "contextless" (resident:^Foliage_Resident,instances:int) {
    resident.instances_left-=instances
    resident.work.spent+=instances
}

// Whether a cell shows a batch as its next version draws it, of so many
// instances: the version keeps it as it is, and nothing is sent again.
@(private)
batch_keep :: proc(resident:^Foliage_Resident,held:^Resident_Cell,batch:Resident_Batch,instances:int) -> bool {
    for b in held.batches {
        if b.layer!=batch.layer || b.part!=batch.part || b.first!=batch.first || b.key!=batch.key {continue}
        kept:=b
        kept.picks=batch.picks
        if _,error:=append(&held.next.batches,kept);error!=nil {return false}
        resident.stats.kept+=u64(instances)
        return true
    }
    return false
}

// Prepares a block of the next version of a cell, of the instances of the
// work with their colors, hidden until the version shows. False for one the
// renderer refuses, which is a problem: the version is refused with it.
@(private)
batch_prepare :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,batch:Resident_Batch,desc:render.Batch_Desc,id:core.World_Id,app:^host.App,problems:^core.Problems) -> (prepared:bool) {
    work:=&resident.work
    count:=len(work.instances)
    if count==0 {return true}
    cell_cost(resident,count)
    // Colors only for a batch where some instance has a look of its own.
    colors:[]u32
    for color in work.colors {if color!=render.BATCH_COLOR_PLAIN {colors=work.colors[:];break}}
    handle,error:=render.batch_stage(app.renderer,id,desc,work.instances[:],colors)
    if error!="" {
        batch_problem(problems,owner,held,batch,error)
        return cell_next_refuse(resident,held)
    }
    batch:=batch
    batch.handle,batch.hidden=handle,true
    if _,failed:=append(&held.next.batches,batch);failed!=nil {
        render.batch_remove(app.renderer,handle)
        memory_problem(problems,owner.entity,"a batch of a cell of this Foliage, which keeps what it showed")
        return cell_next_refuse(resident,held)
    }
    resident.stats.batches+=1
    resident.stats.instances+=u64(count)
    resident.stats.bytes+=u64(count*size_of(render.Batch_Instance)+len(colors)*size_of(u32))
    return true
}

// A block of the next version of a cell that the renderer does not take.
@(private)
batch_problem :: proc(problems:^core.Problems,owner:^Resident_Owner,held:^Resident_Cell,batch:Resident_Batch,error:string) {
    core.report(problems,owner.entity,"foliage.batch","foliage cell %v keeps what it showed and is prepared again later: layer %d of what its graph places now is not drawn: %s",held.coord,batch.layer,error)
}

// Publish only once the renderer holds all blocks. A refusal keeps the previous version.
@(private)
cell_show :: proc(resident:^Foliage_Resident,owner:^Resident_Owner,held:^Resident_Cell,app:^host.App,problems:^core.Problems) -> (shown:bool) {
    next:=&held.next
    for b in next.batches {
        if !b.hidden {continue}
        switch render.batch_status(app.renderer,b.handle,initial=!held.built) {
        case .Pending: return false
        case .Failed:
            batch_problem(problems,owner,held,b,"the renderer lost a block of it (renderer_stats().problem says what it holds)")
            return cell_next_refuse(resident,held)
        case .Ready:
        }
    }
    for &b in next.batches {
        if !b.hidden {continue}
        render.batch_publish(app.renderer,b.handle,initial=!held.built)
        b.hidden=false
    }
    for b in held.batches {
        kept:=false
        for n in next.batches {kept||=n.handle==b.handle}
        if !kept {render.batch_remove(app.renderer,b.handle)}
    }
    held.batches,next.batches=next.batches,held.batches
    held.picks,next.picks=next.picks,held.picks
    held.revision,held.marked,held.built,held.stale=next.revision,next.marked,true,false
    held.zone,held.at=next.zone,next.at
    held.refused=0
    resident.stats.cells+=1
    resident.stats.frames=max(resident.stats.frames,next.frames)
    delete(next.picks);delete(next.batches)
    next^={}
    return true
}

// Lets go of the next version of a cell before it shows: its hidden blocks
// leave the renderer, and the cell keeps what it shows.
@(private)
cell_next_cancel :: proc(resident:^Foliage_Resident,cell:^Resident_Cell) {
    next:=&cell.next
    if !next.preparing {return}
    if resident.app!=nil {for b in next.batches {if b.hidden {render.batch_remove(resident.app.renderer,b.handle)}}}
    if !next.whole {resident.work.open=false}
    delete(next.picks);delete(next.batches)
    next^={}
    resident.stats.cancelled+=1
}

// Refuses the next version of a cell, which the renderer or the memory did
// not take all of: it is let go whole (cell_next_cancel), the cell keeps
// what it shows, and it waits before it is prepared again: as many frames as
// the version took, twice as many each time in a row, between REFUSED_WAIT
// and REFUSED_WAIT_MAX, and no fewer than it took. The cells after it take
// their turn meanwhile, so one that is always refused keeps the others
// waiting for at most half of the frames; what it is prepared from changing
// ends the wait (owner_publish). Always false.
@(private)
cell_next_refuse :: proc(resident:^Foliage_Resident,held:^Resident_Cell) -> bool {
    next:=&held.next
    frames,revision,marked:=next.frames,next.revision,next.marked
    cell_next_cancel(resident,held)
    next.revision,next.marked=revision,marked
    held.wait=u32(max(min(frames<<min(held.refused,8),REFUSED_WAIT_MAX),frames,REFUSED_WAIT))
    held.refused+=1
    resident.stats.refused+=1
    return false
}

// A pick names a point of the version on screen. Its graph may already
// have replaced that point.
foliage_picked :: proc(resident:^Foliage_Resident,handle:render.Batch_Handle,index:int) -> (instance:pcg.Pcg_Instance,ok:bool) {
    if resident==nil || handle==0 || index<0 {return}
    for &owner in resident.owners {
        for &cell in owner.cells {
            for b in cell.batches {
                if b.handle!=handle {continue}
                ids:=cell.picks[b.picks.x:b.picks.y]
                if index>=len(ids) {return}
                return {owner.entity,cell.coord,ids[index]},true
            }
        }
    }
    return
}

// Asks to take an instance out of its graph and spawn in its place the
// prefab its layer places, as a scene entity with its own collider, look and
// wind: a tree that falls, what the editor edits by hand.
foliage_promote :: proc(requests:^pcg.Pcg_Promote_Requests,plant:pcg.Pcg_Instance) {pcg.pcg_promote(requests,plant)}

@(step="release")
foliage_release :: proc(resident:^Foliage_Resident,app:^host.App) {
    if resident==nil {return}
    context.allocator=app.allocator
    resident.app=app
    stats:=resident.stats
    foliage_resident_free(resident)
    resident.stats=stats
}
