package foliage

import "base:runtime"
import "core:math/linalg"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

@(storage,life="host",shared)
Foliage_Interaction_Provider :: struct {provider:scene.Interaction_Provider}
FOLIAGE_INTERACTION_PROVIDER_DEFAULT :: Foliage_Interaction_Provider{
    provider={query=foliage_interaction_query},
}

// Each instance uses the Interactable of its prefab root or the layer override.
Foliage_Layer_Interactable :: struct {
    entity:core.Entity,      // the Foliage entity
    layer:u32,               // layer id in its Pcg_Source; 0 matches any layer without a specific override
    item:scene.Interactable,
}

Interaction_Entry :: struct {
    candidate:scene.Interaction_Candidate,
    id:u64,                  // pcg.Placed.id within its cell
    layer:u32,
    asset:base.Asset_Id,
    transform:mm.Transform,  // in the world
}

Interaction_Cell :: struct {
    coord:[2]i32,
    first,count:u32, // range in Interaction_Owner.entries
}

Interaction_Owner :: struct {
    entity:core.Entity,
    source:base.Asset_Id,
    epoch:u64,
    loads:u32,
    revision,wants:u32,
    count:int,
    overrides_revision:u64,
    transform:mm.Transform,
    inverse:mm.Mat4,
    cell_size:f32,
    extent:[2]f32, // maximum reach plus displacement in the graph's XZ plane
    cells:int, // sorted by coord_before
    entries:int,
}

@(storage,shared)
Foliage_Interactions :: struct {
    owners:[dynamic]Interaction_Owner `mirai:"transient"`, // made again with the prefabs and what the graphs place, as cells and entries
    cells:core.Pool(Interaction_Cell) `mirai:"transient"`,
    entries:core.Pool(Interaction_Entry) `mirai:"transient"`,
    overrides:[dynamic]Foliage_Layer_Interactable,
    overrides_revision:u64,
    registry:u64 `mirai:"transient"`, // version of the prefab files last read for Interactables
}

foliage_interactions_destroy :: proc(fi:^Foliage_Interactions) {
    core.value_free(fi,type_info_of(Foliage_Interactions))
    fi^={}
}

// Deterministic non-zero instance key for (coord, placed.id). Authored points
// already carry a source-unique id with AUTHORED_POINT_BIT set; generated
// points mix coord and id with AUTHORED_POINT_BIT cleared so different cells
// and authored/generated ids never collide.
foliage_interaction_key :: proc "contextless" (coord:[2]i32,id:u64) -> u64 {
    if pcg.point_authored(id) {return id}
    c:=u64(u32(coord.x))|u64(u32(coord.y))<<32
    k:=base.hash_mix(c,id)&~u64(pcg.AUTHORED_POINT_BIT)
    return k!=0?k:1
}

// Registers or updates an explicit Interactable rule for a layer of a Foliage
// entity (layer == 0 applies to all layers of that Foliage without a specific
// entry). Overrides any prefab root Interactable on that layer.
foliage_interactable_set :: proc(fi:^Foliage_Interactions,entity:core.Entity,layer:u32,item:scene.Interactable) {
    if fi==nil || entity==core.NONE {return}
    for &ov in fi.overrides {
        if ov.entity==entity && ov.layer==layer {
            if ov.item!=item {
                ov.item=item
                fi.overrides_revision+=1
            }
            return
        }
    }
    append(&fi.overrides,Foliage_Layer_Interactable{entity=entity,layer=layer,item=item})
    fi.overrides_revision+=1
}

// Removes an explicit Interactable override previously registered for (entity, layer).
foliage_interactable_remove :: proc(fi:^Foliage_Interactions,entity:core.Entity,layer:u32) {
    if fi==nil {return}
    for ov,i in fi.overrides {
        if ov.entity==entity && ov.layer==layer {
            unordered_remove(&fi.overrides,i)
            fi.overrides_revision+=1
            return
        }
    }
}

// Resolves a unified Interaction_State or Interaction_Event (target, instance)
// back to its Foliage_Found (Pcg_Instance, layer, asset, world transform).
// Returns false for entity targets (instance == 0) or instances no longer present.
foliage_interaction_find :: proc(fi:core.Ref(Foliage_Interactions),target:core.Entity,instance:u64) -> (found:Foliage_Found,ok:bool) {
    if fi.ptr==nil || target==core.NONE || instance==0 {return}
    for &owner in fi.owners {
        if owner.entity!=target {continue}
        cells,entries:=core.pool_items(&fi.cells,owner.cells),core.pool_items(&fi.entries,owner.entries)
        for cell in cells {
            for entry in entries[cell.first:][:cell.count] {
                if entry.candidate.instance!=instance {continue}
                return Foliage_Found{
                    plant={target,cell.coord,entry.id},
                    layer=entry.layer,
                    asset=entry.asset,
                    transform=entry.transform,
                },true
            }
        }
        return
    }
    return
}

@(private="file")
override_find :: proc "contextless" (overrides:[]Foliage_Layer_Interactable,entity:core.Entity,layer:u32) -> (item:scene.Interactable,found:bool) {
    wildcard:scene.Interactable
    has_wildcard:=false
    for ov in overrides {
        if ov.entity!=entity {continue}
        if ov.layer==layer {return ov.item,true}
        if ov.layer==0 {wildcard,has_wildcard=ov.item,true}
    }
    return wildcard,has_wildcard
}

@(private="file")
owner_cell_lower :: proc "contextless" (cells:[]Interaction_Cell,coord:[2]i32) -> int {
    low,high:=0,len(cells)
    for low<high {
        mid:=(low+high)/2
        if coord_before(cells[mid].coord,coord) {low=mid+1} else {high=mid}
    }
    return low
}

// Spatial provider callback invoked inside scene.interaction_step. Zero allocations.
foliage_interaction_query :: proc(
    w:core.World_Read,
    actor:core.Entity,
    reach_origin:[3]f32,
    visit:proc(user:rawptr,candidate:scene.Interaction_Candidate),
    user:rawptr,
) {
    fi:=core.world_storage_read_of(w,Foliage_Interactions).ptr
    if fi==nil || len(fi.owners)==0 {return}
    for &owner in fi.owners {
        cells,entries:=core.pool_items(&fi.cells,owner.cells),core.pool_items(&fi.entries,owner.entries)
        if len(cells)==0 || !(owner.cell_size>0) {continue}
        center:=mm.mat4_point(owner.inverse,reach_origin).xz
        first,last,ok:=cell_window(owner.cell_size,center-owner.extent,center+owner.extent)
        if !ok {continue}
        at:=owner_cell_lower(cells[:],first)
        for at<len(cells) {
            cell:=cells[at]
            if cell.coord.y>last.y {break}
            if cell.coord.x<first.x || cell.coord.x>last.x {
                z:=cell.coord.y+(cell.coord.x>last.x?1:0)
                at=owner_cell_lower(cells[:],{first.x,z})
                continue
            }
            for &entry in entries[cell.first:][:cell.count] {visit(user,entry.candidate)}
            at+=1
        }
    }
}

@(step="fixed",stage="apply",before="interaction_step",loops="game",stale="Pcg_Data World_Transform")
foliage_interactions_update :: proc(
    fi:^Foliage_Interactions,
    data:core.Ref(pcg.Pcg_Data),
    generated:core.Ref(pcg.Pcg_Generated),
    foliages:^core.Table(Foliage,.Read),
    graphs:^core.Table(pcg.Pcg_Graph,.Read),
    worlds:^core.Table(core.World_Transform,.Read),
    kept:^core.Table(scene.Far_Kept,.Read),
    assets:^host.Assets,
    allocator:runtime.Allocator,
) {
    if fi==nil || data.ptr==nil || generated.ptr==nil {return}
    context.allocator=allocator
    if assets!=nil && fi.registry!=assets.registry.revision {
        fi.registry=assets.registry.revision
        for &owner in fi.owners {owner.loads=0}
    }
    for i:=len(fi.owners)-1;i>=0;i-=1 {
        owner:=&fi.owners[i]
        graph,graphed:=core.get(graphs,owner.entity)
        if core.has(foliages,owner.entity) && graphed && graph.source==owner.source && !(kept!=nil && core.has(kept,owner.entity)) {continue}
        core.pool_resize(&fi.cells,&owner.cells,0)
        core.pool_resize(&fi.entries,&owner.entries,0)
        unordered_remove(&fi.owners,i)
    }
    Layer_Rule :: struct {id:u32,item:scene.Interactable,active:bool}
    for row in 0..<core.count(foliages) {
        e:=core.entity_at(foliages,row)
        graph,graphed:=core.get(graphs,e)
        world,placed:=core.get(worlds,e)
        if !graphed || !placed || (kept!=nil && core.has(kept,e)) {continue}
        entry:=pcg.data_find(data.ptr,graph.source)
        gen:=pcg.generated_graph(generated.ptr,e)
        if entry==nil || gen==nil || len(entry.source.compiled)!=len(entry.source.layers) {continue}
        frame:=pcg.graph_frame(graph,world.transform)
        owner:^Interaction_Owner
        for &held in fi.owners {if held.entity==e {owner=&held;break}}
        if owner==nil {
            if _,err:=append(&fi.owners,Interaction_Owner{entity=e,source=graph.source});err!=nil {continue}
            owner=&fi.owners[len(fi.owners)-1]
        } else if owner.epoch==entry.epoch && owner.loads==entry.loads &&
            owner.revision==gen.revision && owner.wants==gen.wants &&
            owner.count==len(gen.cells) && owner.transform==frame &&
            owner.overrides_revision==fi.overrides_revision {
            continue
        }
        owner.source=graph.source
        owner.epoch,owner.loads=entry.epoch,entry.loads
        owner.revision,owner.wants,owner.count=gen.revision,gen.wants,len(gen.cells)
        owner.overrides_revision=fi.overrides_revision
        owner.transform=frame
        owner.cell_size=entry.source.info.cell_size
        core.pool_resize(&fi.cells,&owner.cells,0)
        core.pool_resize(&fi.entries,&owner.entries,0)
        owner.extent={}
        inverse,invertible:=mm.transform_inverse_matrix(frame)
        if !invertible {continue}
        owner.inverse=inverse
        scale:=linalg.abs(frame.scale.xz)
        s:=&entry.source
        rules:=make([]Layer_Rule,len(s.layers),context.temp_allocator)
        any_layer:=false
        for &l,i in s.layers {
            rule:=Layer_Rule{id=l.id}
            if item,overridden:=override_find(fi.overrides[:],e,l.id);overridden {
                rule.item,rule.active=item,item.enabled && item.reach>0
            } else if assets!=nil && l.asset!={} {
                if file,found:=asset.registry_find(&assets.registry,l.asset);found && file.kind==asset.KIND_PREFAB {
                    if doc:=host.assets_scene(assets,l.asset);doc!=nil {
                        if item,has:=prefab_interactable(doc,&assets.types);has {
                            rule.item,rule.active=item,item.enabled && item.reach>0
                        }
                    }
                }
            }
            any_layer||=rule.active
            rules[i]=rule
        }
        if !any_layer {continue}
        for &cell in gen.cells {
            if !cell.built || len(cell.placed)==0 {continue}
            first:=u32(len(core.pool_items(&fi.entries,owner.entries)))
            for p in cell.placed {
                rule:Layer_Rule
                for r in rules {if r.id==p.layer {rule=r;break}}
                if !rule.active {continue}
                tr:=found_of(e,cell.coord,p,frame).transform
                point:=mm.transform_point(tr,rule.item.offset)
                // Cells index the plant's pivot, even when its target is in another cell.
                delta:=mm.mat4_point(inverse,point).xz-p.position.xz
                if !(abs(delta.x)<=max(f32) && abs(delta.y)<=max(f32)) {continue}
                owner.extent=linalg.max(owner.extent,linalg.abs(delta)+rule.item.reach/scale)
                core.pool_append(&fi.entries,&owner.entries,Interaction_Entry{
                    candidate={e,foliage_interaction_key(cell.coord,p.id),point,rule.item},
                    id=p.id,
                    layer=p.layer,
                    asset=p.asset,
                    transform=tr,
                })
            }
            if u32(len(core.pool_items(&fi.entries,owner.entries)))>first {
                core.pool_append(&fi.cells,&owner.cells,Interaction_Cell{
                    coord=cell.coord,
                    first=first,
                    count=u32(len(core.pool_items(&fi.entries,owner.entries)))-first,
                })
            }
        }
    }
}
