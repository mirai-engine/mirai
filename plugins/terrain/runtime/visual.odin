package terrain

import "core:mem"
import "mirai:core"
import "mirai:host"
import camera "mirai:engine/camera"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import phys "plugins:physics/runtime"
import "mirai:std/base"

// Only a displayed game owns this cut. Its jobs read a copy-on-write view
// of the source, never the simulation's page directory or edit scratch.
@(storage,life="world_host")
Terrain_Visual :: struct {
    data:Terrain_Data,
    resident:Terrain_Resident,
    change:u64,
    draws:[dynamic]Terrain_Draw,
    instances:[dynamic]render.Instance_Desc, // of each of draws
    stamp:[2]u64, // the change and the owners the draws were made of; zero: they are made again
    assets:[2]u64, // the revision and structure of the assets when the rows were last compared with them
    first:int,
    revision:u64,
}
Terrain_Draw :: struct {
    chunk:Terrain_Chunk,
    mesh:render.Generated_Mesh,
    index:int,
}

terrain_visual_free :: proc(v:^Terrain_Visual) {
    terrain_data_free(&v.data)
    terrain_resident_free(&v.resident)
    delete(v.draws);delete(v.instances)
    v^={}
}

@(step="render",loops="game editor",before="terrain_displace")
terrain_visual :: proc(
    v:^Terrain_Visual,input:core.Ref(Terrain_Data),app:^host.App,settings:Terrain_Settings,time:core.Time,
    terrains:^core.Table(Terrain,.Read),looks:^core.Table(render.Material_Values,.Read),
    ids:^core.Table(core.Id,.Read),locals:^core.Table(core.Transform,.Read),worlds:^core.Table(core.World_Transform,.Read),
    parents:^core.Table(core.Parent,.Read),hidden:^core.Table(render.Hidden,.Read),kept:^core.Table(scene.Far_Kept,.Read),
    offsets:^core.Table(render.Draw_Offset,.Read),cameras:^core.Table(render.Camera,.Read),draws:core.Ref(render.Draw_Transforms),
    sources:core.Ref(scene.Streaming_Sources),simulation:core.Ref(scene.Simulation_Sources),view:core.View,
    camera_views:core.Ref(camera.Camera_Views),shown:core.Ref(core.Frame_Input),synced:core.Ref(render.Render_Sync),id:core.World_Id,frame:core.Frame_Time,physics:phys.Physics_Settings,problems:^core.Problems,
) {
    if app.renderer==nil || v==nil || input.ptr==nil {return}
    context.allocator=app.allocator
    if !time.playing {clear(&v.draws);v.stamp={};return}
    data,resident:=&v.data,&v.resident
    if len(input.entries)==0 && len(data.entries)==0 {return}
    zone:=host.profile_part(app,"terrain visual")
    defer base.profile_end(zone)
    if !visual_prepare(v,input,app,settings,terrains,ids,locals,worlds,kept,sources,simulation,view,camera_views,physics,problems,shown.ptr!=nil && shown.awaiting_view) {
        clear(&v.draws);v.stamp={}
        return
    }
    a:=app.assets
    // Past what an owner or the materials change for all its pieces, only those that began or stopped showing
    // or show another mesh are made again: neither the levels chosen again nor a piece that waits makes any.
    stamp:=[2]u64{v.change,u64(len(resident.owners))|1<<32}
    dirty:=stamp!=v.stamp
    for &owner in resident.owners {
        e:=owner.entity
        world,placed:=core.get(worlds,e)
        visible:=placed && !render.is_hidden(hidden,parents,e)
        dirty||=owner.drawing!=visible || owner.full
        owner.drawing,owner.full=visible,false
        if !visible {continue}
        eye,shown:=render.instance_place(world,frame,offsets,parents,worlds,locals,cameras,e,draws)
        tint:=render.MATERIAL_VALUES_DEFAULT
        if value,ok:=core.get(looks,e);ok {tint.color,tint.emission=value.color,value.emission}
        dirty||=eye!=owner.anchor || shown!=owner.draw_at || tint!=owner.tint
        owner.anchor,owner.draw_at,owner.tint=eye,shown,tint
    }
    dirty|=visual_assets_changed(v,a)
    // The derived rows it shows are kept by the render_sync after it alone: another world drawn since let go of them.
    dirty||=synced.ptr==nil || !synced.synced || synced.world!=id || synced.assets_appearance!=a.appearance
    if dirty {v.stamp=stamp}
    made,ok:=visual_draws(v,a,dirty,frame,offsets,parents,worlds,locals,cameras,draws)
    // Displacement writes the frame copy, so the next submission starts unposed.
    first:=len(app.extras.instances)
    if !ok || !host.extras_instance_add(&app.extras,..v.instances[:]) {clear(&v.draws);v.stamp={};return}
    if made || v.first!=first {
        v.first=first
        for &draw,i in v.draws {draw.index=first+i}
        v.revision+=1
    }
}

// Makes the draws of the pieces that show: every one with all, else those of
// the pieces that changed in this call (Resident_Owner.changed,
// Resident_Source.changed), in place, and the last takes the place of one
// that goes. The rows of materials and the placements of the rest stay.
// changed: some draw did; ok false without memory. One the renderer does not
// take yet has every one made again in the next call.
@(private)
visual_draws :: proc(
    v:^Terrain_Visual,a:^host.Assets,all:bool,frame:core.Frame_Time,offsets:^core.Table(render.Draw_Offset,.Read),
    parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,.Read),locals:^core.Table(core.Transform,.Read),
    cameras:^core.Table(render.Camera,.Read),draws:core.Ref(render.Draw_Transforms),
) -> (changed,ok:bool) {
    resident:=&v.resident
    changed=all
    if all {clear(&v.draws);clear(&v.instances)}
    for &owner in resident.owners {
        if !owner.drawing {continue}
        e:=owner.entity
        world,_:=core.get(worlds,e)
        entry:=data_find(&v.data,owner.source)
        source:=resident_source_find(resident,owner.source,e)
        if source==nil || entry==nil {continue}
        s:=&entry.source
        tint:=owner.tint
        render.material_values_over(&tint,&owner.override)
        lists:=[2][]u32{owner.changed[:],source.changed[:]}
        if all {lists={owner.visit[:],nil}}
        for list in lists {for index in list {
            node,chunk:=slot_at(&owner.nodes,index),slot_at(&source.chunks,index)
            at,held:=visual_drawn(v,e,index,node.draw)
            instance:render.Instance_Desc
            mesh:render.Generated_Mesh
            coord:=quad_place(s,&owner.quad,int(index))
            shows:=node.visible && chunk.shown && chunk.mesh!={}
            if shows {
                mesh={renderer={mesh=chunk.mesh,shape=.None,material=piece_material(s,chunk.shape.holed),shadows=true},values=tint,origin=chunk_origin(s,coord)}
                piece_values(&mesh.values,chunk.maps,chunk.shape)
                anchor,place:=render.instance_place(world,frame,offsets,parents,worlds,locals,cameras,e,draws,mesh.origin)
                instance,shows=render.mesh_instance(a,mesh.renderer,place,mesh.values)
                instance.anchor,instance.object_id=anchor,u64(e)
                instance.copy_owner,instance.copy_variant=u64(e),u64(index)+1
                if !shows {v.stamp={}}
                resident.stats.visual.draws+=1
            }
            if !shows {
                if !held {continue}
                changed=true
                unordered_remove(&v.draws,at);unordered_remove(&v.instances,at)
                if at<len(v.instances) {
                    moved:=&v.instances[at]
                    for &other in resident.owners {if u64(other.entity)==moved.copy_owner {slot_at(&other.nodes,moved.copy_variant-1).draw=u32(at)+1;break}}
                }
                continue
            }
            changed=true
            if !held {
                at=len(v.draws)
                if append(&v.instances,instance)!=1 {return changed,false}
                if append(&v.draws,Terrain_Draw{})!=1 {pop(&v.instances);return changed,false}
                node.draw=u32(at)+1
            }
            depth:=u8(quad_depth(&owner.quad,int(index)))
            v.instances[at]=instance
            v.draws[at]={Terrain_Chunk{e,coord,chunk.revision,chunk.built.lod,depth,depth==0 && chunk.built.join!=0},mesh,0}
        }}
    }
    return changed,true
}

// The place of the draw of a node of an owner. draw: Owner_Node.draw, which
// tells nothing once the draws were made again without it.
@(private)
visual_drawn :: proc "contextless" (v:^Terrain_Visual,owner:core.Entity,node,draw:u32) -> (at:int,held:bool) {
    at=int(draw)-1
    if at<0 || at>=len(v.draws) {return -1,false}
    instance:=&v.instances[at]
    return at,instance.copy_owner==u64(owner) && instance.copy_variant==u64(node)+1
}

// Whether the assets changed what the pieces of a terrain that draws show:
// the table of its layers or the rows of its materials. In a game the assets
// change in most frames, as a mesh anywhere arrives or goes: making every
// piece again for each would cost more than all that is drawn anew.
@(private)
visual_assets_changed :: proc(v:^Terrain_Visual,a:^host.Assets) -> (changed:bool) {
    now:=[2]u64{a.revision,a.structure}
    same:=now==v.assets
    if !same {
        // One without a name is of all that is loaded.
        changes,known:=host.assets_structure_changes(a,v.assets[1])
        changed=!known
        for change in changes {changed||=change.id=={}}
    }
    for &owner in v.resident.owners {
        entry:=data_find(&v.data,owner.source)
        source:=resident_source_find(&v.resident,owner.source,owner.entity)
        if !owner.drawing || entry==nil || source==nil {owner.look=0;continue}
        if same && owner.look!=0 {continue}
        s:=&entry.source
        over:=s.layers_material=={}?resident_layers_override(&v.resident,source,s):render.MATERIAL_VALUES_DEFAULT
        look:=base.HASH_SEED
        for holed in ([2]bool{false,true}) {
            material:=piece_material(s,holed)
            row:=host.assets_material_row(a,material)
            values:=host.assets_material_values(a,row)
            look=base.hash_mix(base.hash64(mem.ptr_to_bytes(&values),look),u64(row))
            overlays:=host.assets_material_overlays(a,material)
            look=base.hash64(mem.ptr_to_bytes(&overlays),look)
        }
        look|=1
        changed||=look!=owner.look || over!=owner.override
        owner.look,owner.override=look,over
    }
    // Making the table of the layers changes the assets too.
    v.assets={a.revision,a.structure}
    return
}

@(private)
visual_prepare :: proc(
    v:^Terrain_Visual,input:core.Ref(Terrain_Data),app:^host.App,settings:Terrain_Settings,
    terrains:^core.Table(Terrain,.Read),ids:^core.Table(core.Id,.Read),locals:^core.Table(core.Transform,.Read),
    worlds:^core.Table(core.World_Transform,.Read),kept:^core.Table(scene.Far_Kept,.Read),
    sources:core.Ref(scene.Streaming_Sources),simulation:core.Ref(scene.Simulation_Sources),view:core.View,
    camera_views:core.Ref(camera.Camera_Views),physics:phys.Physics_Settings,problems:^core.Problems,opening:=false,
) -> bool {
    data,resident:=&v.data,&v.resident
    if !input.ready {return false}
    for &owner in resident.owners {clear(&owner.changed)}
    for &source in resident.sources {clear(&source.changed)}
    c:=Chunk_Tables{ids=ids}
    key:=base.HASH_SEED
    for &entry in input.entries {key=base.hash_mix(base.hash_mix(base.hash_mix(key,entry.id[0]),entry.id[1]),entry.source.origin);key=base.hash_mix(key,entry.content)}
    data.counts,data.phase=&resident.stats,&resident.stats.visual
    defer data.counts,data.phase=nil,nil
    data.phase.calls+=1
    changed:=v.change!=key || !resident.ready
    if changed {
        if data.memo==nil {data.memo=page_memo_hold(input.memo)}
        if !visual_follow(data,input.ptr) || !work_ready(data,&app.jobs,app.allocator) {return false}
        if !resident.ready && !resident_sync(resident,data,app.assets,app.allocator,problems) {return false}
        v.change=key
    }
    resident.pass+=1
    settings:=settings_reach(settings,data,terrains,worlds)
    views:=lod_views_of(view,camera_views,app)
    // As the player moves nothing waits: what shows stays until its jobs end.
    resident.wait=opening || views.cut || !resident.looked
    works_take(&c,data,resident,.Render,physics,problems,terrains)
    owners_sync(&c,resident,data,terrains,kept,problems)
    data_pending_spread(data,resident)
    resident_joins(resident,data,terrains,ids,worlds,locals,problems)
    resident_lod(resident,data,worlds,views,sources,simulation,settings,terrains,&c,problems,changed)
    resident_cut(resident,data)
    for &entry in data.entries {pages_leave(data,resident,&entry)}
    schedule_pieces(&c,data,resident,app,.Render,settings,physics,problems,terrains)
    host.assets_commit(app.assets)
    return true
}

// Takes the sources of the simulation into those that show. One with the
// same content stays, with the pages it reads for itself and the jobs that
// read it. One that changed waits for its readers alone: the pieces its
// edits left as they were keep their version, and what is built for them.
@(private)
visual_follow :: proc(data,input:^Terrain_Data) -> bool {
    version:=u32(1)
    for &entry in data.entries {version=max(version,entry.change+1)}
    data.ready,data.settings=false,input.settings
    if !data_match(data,input) {return false}
    samples:=0
    for &entry,i in input.entries {
        held:=&data.entries[i]
        shaped:=held.id==entry.id && held.quad==entry.quad && held.source.kind==entry.source.kind
        same:=shaped && held.source.origin==entry.source.origin
        if !same || held.content!=entry.content {
            kept:[]u32
            if shaped {kept=make([]u32,len(entry.edits),context.temp_allocator)}
            if same {for &version,k in kept {if data_shown(&entry,k)==data_shown(held,k) {version=data_version(held,k)}}}
            if shaped {work_wait(data,entry.id)} else {work_drop(data,entry.id)}
            if !entry_copy(held,&entry) {return false}
            if shaped {
                held.change=version
                for &dirty,k in held.dirty {
                    mark:=kept[k]!=0?kept[k]:version
                    if k<len(held.versions) {held.versions[k]=mark} else {held.nodes[k-len(held.versions)]=mark}
                    if kept[k]==0 && !dirty {dirty=true;append(&held.pending,u32(k))}
                }
            }
        }
        samples+=source_cost(&held.source)
    }
    data.samples,data.ready=u32(samples),true
    return true
}
