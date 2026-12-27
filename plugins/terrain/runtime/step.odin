package terrain

import "base:runtime"
import "core:math/linalg"
import "core:slice"
import "mirai:std/serial"
import "core:time"
import "mirai:asset"
import "mirai:core"
import camera "mirai:engine/camera"
import scene "mirai:engine/scene"
import render "mirai:engine/render"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The chunks of the terrains: entities terrain makes under each one, whose
// meshes and material values it writes (shared tables), and those of what
// the terrains collide with, whose colliders it writes. Their Transform and
// Parent it gives through commands: those tables have other writers.
@(private)
Chunk_Tables :: struct {
    commands:core.Commands,
    chunks:^core.Table(Terrain_Chunk),
    locals:^core.Table(core.Transform,.Read),
    parents:^core.Table(core.Parent,.Read),
    ids:^core.Table(core.Id,.Read),
    colliders:^core.Table(phys.Collider),
    meshes:^core.Table(render.Mesh_Renderer),
    looks:^core.Table(render.Material_Values),
    generated:^core.Table(render.Generated_Mesh),
    grounds:^core.Table(Terrain_Collider),
    fields:^core.Table(phys.Collider_Field),
}

// The slots of Physics_Settings the colliders of the terrains can still
// take in a call: what the simulation has, less the colliders the tables
// hold. A node whose collider finds no slot collides with nothing.
Collider_Room :: struct {
    pass:u32,       // of the call they were counted in
    counted:bool,
    slots:[2]int,   // of heightfields and meshes (collider_room_slot), left; before they are counted, what the call gave back
    shapes:int,
}

// A chunk of a Volume shows nothing yet and a viewer is within this share of
// its distance: a call that waits (Terrain_Resident.wait) waits for it.
@(private) URGENT_REACH :: f32(0.5)
// Where the bodies that move and the characters stand, for the ground they
// need at once, and where those of the sections that are loaded and off will,
// for what comes in turns before they are on. A partial list would leave the
// last bodies on coarse ground.
@(private)
resident_bodies :: proc(resident:^Terrain_Resident,rigids:^core.Table(phys.Rigid_Body,.Read),characters:^core.Table(phys.Character,.Read),worlds:^core.Table(core.World_Transform,.Read),references:^core.Table(scene.Scene_Reference,.Read),locals:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read)) -> bool {
    clear(&resident.bodies)
    clear(&resident.resting)
    if len(resident.owners)==0 {return true}
    if rigids!=nil {for row in 0..<core.count(rigids) {
        if core.at(rigids,row).type==.Static {continue}
        if at,placed:=core.get(worlds,core.entity_at(rigids,row));placed && append(&resident.bodies,at.position)!=1 {return false}
    }}
    if characters!=nil {for row in 0..<core.count(characters) {
        if at,placed:=core.get(worlds,core.entity_at(characters,row));placed && append(&resident.bodies,at.position)!=1 {return false}
    }}
    held:=false
    if references!=nil {for row in 0..<core.count(references) {held||=core.at(references,row).held}}
    if !held {return true}
    // The rows of what is off, and of what it hangs from, come after those on.
    rest :: proc(resident:^Terrain_Resident,t:^core.Table($T,.Read),references:^core.Table(scene.Scene_Reference,.Read),locals:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read)) -> bool {
        if t==nil {return true}
        for row in core.count(t)..<len(t.values) {
            when T==phys.Rigid_Body {if t.values[row].type==.Static {continue}}
            position:=[3]f32{}
            held:=false
            at:=t.entities[row]
            for _ in 0..<core.HIERARCHY_DEPTH {
                local,parent,reference:=core.raw_row(core.raw(locals),at),core.raw_row(core.raw(parents),at),core.raw_row(core.raw(references),at)
                if local<0 {break}
                position=mm.transform_point(mm.Transform(locals.values[local]),position)
                held||=reference>=0 && references.values[reference].held
                if parent<0 {break}
                at=parents.values[parent].entity
            }
            if held && append(&resident.resting,position)!=1 {return false}
        }
        return true
    }
    return rest(resident,rigids,references,locals,parents) && rest(resident,characters,references,locals,parents)
}

// Chunk widths from a body or a simulation source within which what a chunk
// collides with is read or built in the call that wants it: the ground under
// it and where its motion takes it.
@(private) GROUND_REACH :: f32(1)

@(private)
chunk_entity_matches :: proc(c:^Chunk_Tables,e,owner:core.Entity,coord:[3]i32,depth:u8,any_depth:=false) -> bool {
    if !core.alive(c.commands.entities,e) || core.has(c.ids,e) {return false}
    // A reserved origin has its row off until a piece shows there.
    row:=core.raw_row(core.raw(c.chunks),e)
    if row<0 {return false}
    chunk:=c.chunks.values[row]
    parent,has_parent:=core.get(c.parents,e)
    return has_parent && core.has(c.locals,e) && chunk.owner==owner && chunk.coord==coord && (any_depth || chunk.depth==depth) && parent.entity==owner
}

// Removes chunks that lost their owner or were changed by someone else; true
// when it ran: then the owners show every chunk again.
@(private)
terrain_chunks_prune :: proc(c:^Chunk_Tables,terrains:^core.Table(Terrain),resident:^Terrain_Resident) -> bool {
    shapes:=&resident.gc_shapes
    owners_changed:=core.reshaped(terrains,&shapes[3])
    if !(core.reshaped(c.locals,&shapes[0]) | core.touched(c.parents,&resident.gc_parents) | core.reshaped(c.chunks,&shapes[1]) | core.reshaped(c.ids,&shapes[2]) | owners_changed) {return false}
    entities:=c.commands.entities
    removed:=make([dynamic]core.Entity,context.temp_allocator)
    // Inactive children remain inspectable only while their owner has terrain.
    if owners_changed {
        for ground,row in c.grounds.values {
            e:=c.grounds.entities[row]
            if core.entity_off(entities,e) && core.raw_row(core.raw(terrains),ground.owner)<0 && core.raw_row(core.raw(c.ids),e)<0 {append(&removed,e)}
        }
    }
    for chunk,row in c.chunks.values {
        e:=c.chunks.entities[row]
        if !core.alive(entities,e) {continue}
        if core.entity_off(entities,e) {
            if owners_changed && core.raw_row(core.raw(terrains),chunk.owner)<0 && core.raw_row(core.raw(c.ids),e)<0 {append(&removed,e)}
            continue
        }
        if core.has(c.ids,e) {core.remove(c.chunks,e);continue}
        if !core.alive(entities,chunk.owner) || !core.has(terrains,chunk.owner) || !chunk_entity_matches(c,e,chunk.owner,chunk.coord,chunk.depth) {append(&removed,e)}
    }
    // Turning a reservation on or off swaps rows. Recycle in handle order.
    slice.sort(removed[:])
    for e in removed {core.destroy(entities,e)}
    return true
}

// Whether Terrain or Material_Values changed since shown, which it moves to now.
@(private)
shown_touched :: proc "contextless" (terrains:^core.Table(Terrain),c:^Chunk_Tables,shown:^[2]core.Seen) -> bool {
    return core.touched(terrains,&shown[0]) | core.touched(c.looks,&shown[1])
}

// Which slots of Physics_Settings a collider takes: 0 for heightfields, 1 for meshes, -1 for neither.
@(private)
collider_room_slot :: #force_inline proc "contextless" (kind:phys.Collider_Kind) -> int {
    #partial switch kind {
    case .Heightfield: return 0
    case .Mesh: return 1
    }
    return -1
}

@(private)
room_take :: proc(resident:^Terrain_Resident,c:^Chunk_Tables,physics:phys.Physics_Settings,kind:phys.Collider_Kind,count:int) -> bool {
    room:=&resident.room
    if room.pass!=resident.pass {room^={pass=resident.pass}}
    if !room.counted {
        made:=phys.settings_capacities(physics)
        room.slots+={int(made.heightfields),int(made.meshes)}
        for collider in c.colliders.values[:core.count(c.colliders)] {
            if slot:=collider_room_slot(collider.kind);slot>=0 {room.slots[slot]-=1}
        }
        room.shapes+=int(made.shapes)-core.count(c.colliders)
        room.counted=true
    }
    slot:=collider_room_slot(kind)
    if slot<0 || room.slots[slot]<count || room.shapes<count {return false}
    room.slots[slot]-=count;room.shapes-=count
    return true
}

// The slots of Physics_Settings colliders of a kind can still take in this
// call; below 0, those the colliders of the World take past what it has.
@(private)
room_left :: proc(resident:^Terrain_Resident,c:^Chunk_Tables,physics:phys.Physics_Settings,kind:phys.Collider_Kind) -> int {
    room_take(resident,c,physics,kind,0)
    return min(resident.room.slots[collider_room_slot(kind)],resident.room.shapes)
}

@(private)
room_give :: proc(resident:^Terrain_Resident,kind:phys.Collider_Kind,count:=1) {
    room:=&resident.room
    if room.pass!=resident.pass {room^={pass=resident.pass}}
    slot:=collider_room_slot(kind)
    if slot<0 {return}
    room.slots[slot]+=count
    room.shapes+=count
}

@(private)
starved_report :: proc(problems:^core.Problems,e:core.Entity,a:^host.Assets,id:base.Asset_Id,coord:[3]i32,kind:phys.Collider_Kind,physics:phys.Physics_Settings) {
    name:[base.ASSET_ID_TEXT]u8
    names:=[2]string{"heightfields","meshes"}
    field:=names[max(collider_room_slot(kind),0)]
    core.report(problems,e,"terrain.collider_budget","node (%d, %d, %d) of terrain source %s collides with nothing: it needs a slot of Physics_Settings.%s or .shapes and none is left; raise them, or set Terrain_Settings.collision_distance",coord.x,coord.y,coord.z,host.assets_name(a,id,&name),field)
}

@(private)
owners_sync :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),kept:^core.Table(scene.Far_Kept,.Read),problems:^core.Problems,references:^core.Table(scene.Scene_Reference,.Read)=nil) -> (recover:bool) {
    for i:=len(resident.owners)-1;i>=0;i-=1 {
        owner:=&resident.owners[i]
        marker,known:=core.get(terrains,owner.entity)
        entry:=data_find(data,marker.source)
        if known && marker.source==owner.source && entry!=nil && owner.quad==entry.quad && owner.kind==entry.source.kind {continue}
        if gone:=data_find(data,owner.source);gone!=nil {source_let_go(gone)}
        resident_owner_remove(c,resident,i)
    }
    for row in 0..<core.count(terrains) {
        marker,e:=core.at(terrains,row),core.entity_at(terrains,row)
        entry:=data_find(data,marker.source)
        if entry==nil || resident_source(resident,entry,e,problems)==nil {continue}
        if owner:=resident_owner(resident,e,entry,problems);owner!=nil {
            owner.far=kept!=nil && core.has(kept,e)
            owner.solid=marker.solid && !owner.far
            owner.held=false
            if references!=nil {
                if section,found:=core.get(references,core.ancestor_with(c.parents,references,e));found {owner.held=section.held}
            }
            recover||=!owner.started
        }
    }
    return
}

@(private)
resident_owner_remove :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,index:int) {
    owner:=&resident.owners[index]
    cursor:=0
    for node,_ in slot_next(&owner.nodes,&cursor) {
        e:=node.entity
        if e==core.NONE {continue}
        row:=core.raw_row(core.raw(c.chunks),e)
        if row<0 || core.entity_off(c.commands.entities,e) {continue}
        chunk:=c.chunks.values[row]
        if !chunk_entity_matches(c,e,owner.entity,chunk.coord,chunk.depth) {continue}
        core.destroy(c.commands.entities,e)
    }
    // Its pieces go with it, and what it collides with.
    for j:=len(resident.sources)-1;j>=0;j-=1 {
        if resident.sources[j].id!=owner.source || resident.sources[j].owner!=owner.entity {continue}
        cursor:=0
        for _,i in slot_next(&resident.sources[j].grounds,&cursor) {ground_remove(c,resident,&resident.sources[j],i)}
        resident_source_free(resident,&resident.sources[j])
        unordered_remove(&resident.sources,j)
    }
    resident_owner_free(owner)
    unordered_remove(&resident.owners,index)
    resident.cut=true
    resident.marks+=1
}

// Publishes to the assets what a job built for a chunk or a node: it waits
// in chunk.next until it shows (piece_show). False when it could not.
@(private)
chunk_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,source:^Resident_Source,slot:^Work_Slot,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> bool {
    index:=slot.index
    chunk:=slot_at(&source.chunks,index)
    s:=&entry.source
    mesh,ok:=chunk_publish(resident.assets,&slot.mesh,resident.picking,slot.patient)
    maps:Piece_Maps
    // The maps of a piece hold every sample at any level: one built again
    // only for its level keeps those it shows.
    shape:=piece_shape(s,&slot.mesh.maps)
    shared:=ok && mesh!={} && chunk.shown && chunk.mesh!={} && chunk.revision==slot.version && chunk.built.join==slot.key.join && chunk.built.tiles==slot.key.tiles && chunk.shape==shape
    if shared {
        maps=chunk.maps
    } else if ok && mesh!={} {
        maps,ok=piece_maps_publish(resident.assets,&slot.mesh.maps)
        if !ok {resident_mesh_release(resident,mesh)}
    }
    if !ok {
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,source_owner(terrains,entry.id),"terrain.chunk_mesh","the mesh of piece %v (depth %d) of terrain source %s could not be made: out of memory for the mesh or its collision; free memory, or give the source fewer cells per chunk",quad_place(&entry.source,&source.quad,index),quad_depth(&source.quad,index),host.assets_name(resident.assets,entry.id,&name))
        source_pending(source,index)
        return false
    }
    staged_release(resident,chunk)
    if mesh!={} && data.phase!=nil {
        data.phase.meshes+=1
        data.phase.vertices+=u64(len(slot.mesh.geometry.positions))
        data.phase.indices+=u64(len(slot.mesh.geometry.indices))
    }
    chunk.next={mesh,maps,shape,slot.version,slot.key,true,shared,!slot.key.preview && piece_levels(s,&source.quad,index) && !slot.patient}
    if !chunk.listed {chunk.listed=true;append(&source.staged,u32(index))}
    return true
}

// Whether what the pieces of a source show changes the levels wanted of it,
// or the ground of the editor. Those of a streamed Volume come from where its
// viewers are alone: its pieces arrive one by one over many frames, and an
// evaluation looks at every node.
@(private)
levels_follow :: proc "contextless" (resident:^Terrain_Resident,kind:Source_Kind) -> bool {
    return resident.picking || kind==.Heightfield || !(resident.lod_distances[1]>0)
}

// Whether a piece of another terrain is built from the pages of source id: one beside it, or one it joins.
@(private)
pages_shared :: proc "contextless" (resident:^Terrain_Resident,id:base.Asset_Id) -> bool {
    for &owner in resident.owners {for side in owner.sides {if side.owner>=0 && side.source==id {return true}}}
    for &source in resident.sources {if source.join.ground==id {return true}}
    return false
}

// Shows the build that waits in piece index.
@(private)
piece_show :: proc(resident:^Terrain_Resident,entry:^Data_Source,source:^Resident_Source,index:int) {
    chunk:=slot_at(&source.chunks,index)
    next:=chunk.next
    chunk.next={}
    if chunk.mesh!={} {resident.stats.released+=1;resident.stats.meshes-=1}
    if !chunk.shown {resident.cut=true}
    // A chunk that turns empty or stops being so changes what the levels are chosen from.
    if (!chunk.shown || (chunk.mesh=={})!=(next.mesh=={})) && levels_follow(resident,entry.source.kind) {resident.marks+=1}
    if next.shared {
        resident_mesh_release(resident,chunk.mesh)
        chunk.mesh,chunk.maps={},{}
    } else {piece_release(resident,chunk)}
    chunk.edits=data_edits(entry,index)
    chunk.mesh,chunk.revision,chunk.built,chunk.shown=next.mesh,next.revision,next.built,true
    chunk.maps,chunk.shape,chunk.bare=next.maps,next.shape,next.bare
    if next.bare || next.built!=chunk.wanted {source_pending(source,index)}
    if next.mesh!={} {resident.stats.meshes+=1}
    append(&source.changed,u32(index))
    resident.stats.built+=1
}

// Lets go of the build that waits in a piece.
@(private)
staged_release :: proc(resident:^Terrain_Resident,chunk:^Resident_Chunk) {
    if !chunk.next.ready {return}
    resident_mesh_release(resident,chunk.next.mesh)
    if !chunk.next.shared {resident_maps_release(resident,&chunk.next.maps)}
    chunk.next={}
}

// Whether the build that waits in piece i is what its owner wants of it now.
@(private)
staged_fresh :: proc "contextless" (entry:^Data_Source,chunk:^Resident_Chunk,i:int) -> bool {
    return chunk.next.ready && chunk.resident && chunk.next.built==chunk.wanted && chunk.next.revision==data_version(entry,i)
}

// Whether two builds of piece i of a Heightfield build its edges alike: the
// levels of the sides and corners of a chunk, the border of a node.
@(private)
edges_alike :: proc "contextless" (q:^Quad,i:int,a,b:Chunk_Key) -> bool {
    if i<q.first[1] {return a.lod.sides==b.lod.sides && a.lod.corners==b.lod.corners}
    return a.border==b.border
}

// Shows the builds that wait in the pieces of every terrain. A piece of a
// Heightfield whose shown edges change, or that did not show, shows together
// with the pieces shown beside it whose edges change too, and theirs, once
// every one of them waits with what its owner wants now: no frame shows two
// pieces built against other levels along the edge they share. The rest wait
// for the calls after; a build no longer wanted is let go.
@(private)
pieces_show :: proc(resident:^Terrain_Resident,data:^Terrain_Data) {
    // A group that is missing a build cannot become ready inside this call.
    start:=resident.group
    for &source in resident.sources {
        entry:=data_find(data,source.id)
        if entry==nil || source.chunks.count!=len(entry.dirty) {continue}
        owner:=resident_owner_find(resident,source.owner,source.id)
        grouped:=entry.source.kind==.Heightfield && owner!=nil && owner.nodes.count==source.chunks.count
        // A carve spanning Volume chunks changes both sides of their shared
        // surface. Keep the previous cut until the edited pieces can swap together.
        waiting:=false
        if entry.source.kind==.Volume && owner!=nil && len(source.staged)>0 {
            waiting=volume_waits(resident,data,owner)
            // An edit over a side writes both Volumes.
            for side in owner.sides {if side.owner>=0 && side.owner<len(resident.owners) {waiting||=volume_waits(resident,data,&resident.owners[side.owner])}}
        }
        for index in source.staged {
            i:=int(index)
            chunk:=slot_at(&source.chunks,i)
            if chunk.next.ready && !staged_fresh(entry,chunk,i) {
                staged_release(resident,chunk)
                source_pending(&source,i)
            }
            if !chunk.next.ready || chunk.group>start {continue}
            if !grouped {
                if waiting && chunk.visible && chunk.edits!=data_edits(entry,i) {continue}
                piece_show(resident,entry,&source,i)
                continue
            }
            if !group_gather(resident,data,{owner,entry,&source,i},start) {continue}
            for member in resident.members {piece_show(resident,member.entry,member.source,member.index)}
        }
        // What waits stays in the list; what showed, with its group or alone, leaves it.
        kept:=0
        for index in source.staged {
            chunk:=slot_at(&source.chunks,index)
            chunk.listed=chunk.next.ready
            if !chunk.listed {continue}
            source.staged[kept]=index
            kept+=1
        }
        base.truncate(&source.staged,kept)
    }
}

// Whether a piece of a Volume that shows and was edited is still to be built.
@(private)
volume_waits :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner) -> bool {
    entry:=data_find(data,owner.source)
    source:=resident_source_find(resident,owner.source,owner.entity)
    if entry==nil || source==nil || source.chunks.count!=len(entry.dirty) {return false}
    for i in owner.visit {
        piece:=slot_at(&source.chunks,i)
        if !piece.visible || !piece.resident || !piece.shown || piece.edits==data_edits(entry,int(i)) {continue}
        if !staged_fresh(entry,piece,int(i)) {return true}
    }
    return false
}

// A stroke may change both banks of a shared edge. Keep the old surface
// until all touching pieces of the edit are ready, as for a change of level.
@(private)
Draw_Member :: struct {
    owner:^Resident_Owner,
    entry:^Data_Source,
    source:^Resident_Source,
    index:int,
}

@(private)
group_gather :: proc(resident:^Terrain_Resident,data:^Terrain_Data,first:Draw_Member,start:u64) -> bool {
    resident.group+=1
    pass:=resident.group
    clear(&resident.members)
    slot_at(&first.source.chunks,first.index).group=pass
    if append(&resident.members,first)!=1 {return false}
    for k:=0;k<len(resident.members);k+=1 {
        m:=resident.members[k]
        at:=m.index
        chunk:=slot_at(&m.source.chunks,at)
        if !staged_fresh(m.entry,chunk,at) {return false}
        q:=&m.source.quad
        edited:=chunk.shown && chunk.visible && chunk.edits!=data_edits(m.entry,at)
        edges:=!chunk.shown || !edges_alike(q,at,chunk.built,chunk.next.built)
        if !edges && !edited {continue}
        low,high:=quad_chunks(q,at)
        for z in low.y-1..=high.y {for x in low.x-1..=high.x {
            if z>=low.y && z<high.y && x>=low.x && x<high.x {continue}
            next:=m
            p:=[2]int{x,z}
            counts:=q.counts[0]
            if x<0 || x>=counts.x || z<0 || z>=counts.y {
                if !edited {continue}
                side_index:=x<0?0:x>=counts.x?1:z<0?2:3
                side:=m.owner.sides[side_index]
                if side.owner<0 || side.owner>=len(resident.owners) {continue}
                next.owner=&resident.owners[side.owner]
                if next.owner.source!=side.source {continue}
                next.source=resident_source_find(resident,side.source,next.owner.entity)
                next.entry=data_find(data,side.source)
                if next.source==nil || next.entry==nil || next.source.chunks.count!=len(next.entry.dirty) || next.owner.nodes.count!=next.source.chunks.count {continue}
                p-=side_origin(side,side_index,counts,next.source.quad.counts[0])
            }
            neighbor:=&next.source.quad
            beside:=chunk_index(&next.entry.source,{i32(p.x),0,i32(p.y)})
            for beside>=0 && (slot_at(&next.owner.nodes,beside)==nil || !slot_at(&next.owner.nodes,beside).visible) {beside=quad_parent(neighbor,beside)}
            if beside<0 {continue}
            other:=slot_at(&next.source.chunks,beside)
            if other.group==pass || !other.shown || !other.resident {continue}
            if next.source==m.source {
                // A node over it gives way to it.
                a,b:=quad_chunks(q,beside)
                if a.x<=low.x && a.y<=low.y && b.x>=high.x && b.y>=high.y {continue}
            }
            changed:=edited && other.edits!=data_edits(next.entry,beside)
            if !changed && (!edges || next.source!=m.source || edges_alike(q,beside,other.built,other.wanted)) {continue}
            if other.group>start {return false}
            other.group=pass
            next.index=beside
            if append(&resident.members,next)!=1 {return false}
        }}
    }
    return true
}

// A piece whose region holds no surface shows nothing, as one built empty.
@(private)
piece_take_empty :: proc(resident:^Terrain_Resident,entry:^Data_Source,source:^Resident_Source,index:int) {
    chunk:=slot_at(&source.chunks,index)
    if chunk.mesh!={} {resident.stats.released+=1;resident.stats.meshes-=1}
    if !chunk.shown {resident.cut=true}
    if (!chunk.shown || chunk.mesh!={}) && levels_follow(resident,entry.source.kind) {resident.marks+=1}
    piece_release(resident,chunk)
    staged_release(resident,chunk)
    chunk.edits=data_edits(entry,index)
    chunk.mesh,chunk.revision,chunk.built,chunk.shown,chunk.bare={},data_version(entry,index),chunk.wanted,true,false
    append(&source.changed,u32(index))
}

// Lets go of the mesh of a piece no owner wants or shows.
@(private)
chunk_evict :: proc(resident:^Terrain_Resident,source:^Resident_Source,index:int) {
    chunk:=slot_at(&source.chunks,index)
    if chunk.mesh!={} {resident.stats.released+=1;resident.stats.meshes-=1} else if chunk.shown {resident.marks+=1}
    piece_release(resident,chunk)
    staged_release(resident,chunk)
    chunk.revision,chunk.built,chunk.shown,chunk.bare=0,{},false,false
    append(&source.changed,u32(index))
    resident.stats.evicted+=1
    resident.cut=true
}

// Takes what a slot holds: a chunk it built, or a page it read, if what it
// read did not change meanwhile. vertices: of the mesh it published. show:
// the piece shows it now; else it waits for pieces_show.
@(private)
work_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,slot:^Work_Slot,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A),show:=true) -> (vertices:int) {
    defer work_release(data,slot)
    if data.counts!=nil {
        switch slot.kind {
        case .None:
        case .Build: work_timing_count(slot.reads?&data.counts.builds:&data.counts.levels,slot.timing)
        case .Page:  work_timing_count(&data.counts.pages,slot.timing)
        case .Ground,.Solid: work_timing_count(&data.counts.grounds,slot.timing)
        }
    }
    entry:=data_find(data,slot.id)
    fresh:=slot.epoch==data.epoch && entry!=nil
    switch slot.kind {
    case .None:
    // Let go: the fixed call that still wants it asks for it again (grounds_update).
    case .Ground,.Solid:
    case .Build:
        source:=slot.epoch==data.epoch?resident_source_find(resident,slot.id,slot.owner):nil
        chunk:=source!=nil && slot.index<source.chunks.count?slot_at(&source.chunks,slot.index):nil
        if chunk!=nil {
            chunk.working=false
            if fresh && source.chunks.count==len(entry.dirty) && !(slot.index<source.quad.first[1] && chunk.resident) {piece_let_go(entry,slot.index)}
        }
        if !fresh || chunk==nil {
            resident.stats.stale+=1
            if chunk!=nil {source_pending(source,slot.index)}
            return
        }
        if !slot.ok {
            name:[base.ASSET_ID_TEXT]u8
            core.report(problems,source_owner(terrains,entry.id),"terrain.chunk_build","piece %v (depth %d) of terrain source %s has no mesh: out of memory, or the source is damaged; free memory, or save the source again from the editor",quad_place(&entry.source,&source.quad,slot.index),quad_depth(&source.quad,slot.index),host.assets_name(resident.assets,entry.id,&name))
            source_pending(source,slot.index)
            return
        }
        // Where nothing shows, what was wanted when it began covers until what is wanted now comes.
        if data_version(entry,slot.index)!=slot.version || chunk.wanted!=slot.key && !(slot.urgent && show && !chunk.shown) || !chunk.resident {
            resident.stats.stale+=1
            source_pending(source,slot.index)
            return
        }
        if !chunk_take(c,data,resident,entry,source,slot,physics,problems,terrains) {return}
        vertices=len(slot.mesh.geometry.positions)
        if show {piece_show(resident,entry,source,slot.index)}
    case .Page:
        data.pages_taken+=1
        if !fresh {return}
        s:=&entry.source
        // Read or not, what waits for this page looks again.
        shows:=resident.picking || slot.phase!=.Fixed
        if shows {
            low,high:=source_page_region(s,slot.grid,slot.index)
            pages_wake(resident,data,slot.id,low,high)
        }
        if !slot.ok {
            page_unread(problems,source_owner(terrains,entry.id),resident.assets,entry.id)
            return
        }
        install :: proc(g:^Grid($T),slot:^Work_Slot,data:^Terrain_Data) -> (first,last:[3]int,ok:bool) {
            if !grid_absent(g,slot.index) || grid_block(g,slot.index).hash!=slot.block.hash {return}
            _,count:=grid_page_extent(g,slot.index)
            if !grid_page_install(g,slot.index,slice.reinterpret([]T,slot.page)[:count]) {return}
            data.samples+=u32(count)
            first,last=grid_page_region(g,slot.index)
            return first,last,true
        }
        first,last:[3]int
        installed:bool
        switch slot.grid {
        case .Field:   first,last,installed=install(&s.field,slot,data)
        case .Weights: first,last,installed=install(&s.weights,slot,data)
        case .Holes:   first,last,installed=install(&s.holes,slot,data)
        case .Paint:   first,last,installed=install(&s.paint,slot,data)
        }
        if !installed {return}
        slot.page=nil
        data.stats.pages_read+=1
        if shows {
            data_pages_arrived(entry,first,last,slot.block.returning)
            // The pieces of its own source that read it are pending already.
            if resident.picking || pages_shared(resident,entry.id) {resident.marks+=1}
        }
    }
    return
}

// How near a piece is to what it is built for, the nearest first: its
// viewers when the terrain streams, else its views.
@(private)
piece_near :: #force_inline proc "contextless" (chunk:^Resident_Chunk,stream:bool) -> f32 {return stream?chunk.reach:chunk.distance}

// The vertices a call publishes of the builds no one waits for: a chunk of the
// most cells at level 0. Past them the rest stay in their slots, and their
// pieces show what they showed, for the calls after.
PUBLISH_VERTICES :: (CHUNK_CELLS_MAX+1)*(CHUNK_CELLS_MAX+1)
// And the time a call spends publishing them, past the first: a burst of
// builds that end together spreads over frames.
PUBLISH_TIME :: 2*time.Millisecond

// Takes what the jobs of the calls before made in this phase: every page,
// and of the builds, within PUBLISH_VERTICES and PUBLISH_TIME but at least
// one, those where nothing shows (urgent), which show at once, and then the
// nearest (piece_near), which show with their neighbors (pieces_show).
@(private)
works_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    Held :: struct {slot:int,distance:f32,urgent:bool}
    held:[WORK_SLOTS_MAX]Held
    count,spent:=0,0
    for slot,i in data.work {
        if !work_due(data,slot,phase) {continue}
        if slot.kind!=.Build {spent+=work_take(c,data,resident,slot,physics,problems,terrains);continue}
        // One whose piece is gone only lets go: first.
        source:=slot.epoch==data.epoch?resident_source_find(resident,slot.id,slot.owner):nil
        distance:=f32(-1)
        if source!=nil && slot.index<source.chunks.count {
            if chunk:=slot_at(&source.chunks,slot.index);chunk!=nil {distance=piece_near(chunk,resident.lod_distances[1]>0)}
        }
        held[count]={i,distance,slot.urgent}
        count+=1
    }
    slice.sort_by(held[:count],proc(a,b:Held) -> bool {return a.urgent!=b.urgent?a.urgent:a.distance<b.distance || a.distance==b.distance && a.slot<b.slot})
    took:=false
    start:=time.tick_now()
    for h,at in held[:count] {
        slot:=data.work[h.slot]
        if took && (spent+len(slot.mesh.geometry.positions)>PUBLISH_VERTICES || time.tick_since(start)>PUBLISH_TIME) {
            if data.phase!=nil {data.phase.left+=u64(count-at)}
            break
        }
        spent+=work_take(c,data,resident,slot,physics,problems,terrains,show=h.urgent)
        if data.phase!=nil {data.phase.taken+=1}
        took=true
    }
    pieces_show(resident,data)
}

// What the pages a build reads wait for, the worst last.
@(private)
Pages_State :: enum u8 {
    Ready,
    Coming,  // jobs read every one it lacks: nothing changes for it until one of them ends (pages_wake)
    Blocked, // the budget of samples holds no more, or one cannot be read: until a page comes or goes (pages_stamp)
    Later,   // a free slot, or its turn
}

// Starts the reading of the pages of a source over a region that are in
// their blocks, as far as there are slots. ahead: for what a call takes soon
// whatever waits (the ground of a chunk): its pages take slots kept for what
// cannot wait (work_slot_ahead). The fixed call makes room when the ground is
// due. covers: for a piece where nothing shows, in any slot. urgent: a call
// that waits (Terrain_Resident.wait) ends with them, as jobs of the frame.
@(private)
pages_start :: proc(data:^Terrain_Data,entry:^Data_Source,low,high:[3]int,phase:core.Phase,problems:^core.Problems,e:core.Entity,resident:^Terrain_Resident,ahead:=false,covers:=false,urgent:=false) -> Pages_State {
    s:=&entry.source
    start :: proc(data:^Terrain_Data,entry:^Data_Source,g:^Grid($T),grid:Grid_Kind,low,high:[3]int,phase:core.Phase,problems:^core.Problems,e:core.Entity,resident:^Terrain_Resident,ahead,covers,urgent:bool) -> Pages_State {
        if !g.paged {return .Ready}
        from,to:=grid_pages(g,low,high)
        state:=Pages_State.Ready
        for pz in from.z..=to.z {for py in from.y..=to.y {for px in from.x..=to.x {
            i:=grid_page_id(g,{px,py,pz})
            if !grid_absent(g,i) {continue}
            state=.Coming
            if reading:=work_page_find(data,entry.id,grid,i);reading!=nil {
                // A cut waits for a block even when a refinement asked for it first.
                reading.covers||=covers
                reading.urgent||=urgent
                continue
            }
            if resident.turn && !ahead && entry.source.kind==.Heightfield {return .Later}
            slot:=ahead?work_slot_ahead(data):work_slot(data,covers,false)
            if slot==nil {return .Later}
            _,count:=grid_page_extent(g,i)
            need:=count-pages_room(data)
            // Under pressure let the current source finish before another
            // visual request can evict the pages it just read.
            if !ahead && need>0 {
                for job in data.work {
                    if job.id!=entry.id && (job.kind==.Page || job.kind==.Build && job.reads) {resident.turn=true;return .Later}
                }
            }
            if need>0 && (ahead || !pages_reclaim(data,resident,entry,need)) {
                if ahead {return .Blocked}
                if work_drawing(data) {resident.turn=true;return .Later}
                budget_report(data,entry,problems,e,resident.assets)
                return .Blocked
            }
            if !work_page(data,slot,entry,grid,i,phase,covers,urgent,urgent && resident.wait) {return .Later}
            // The ground may not be asked for again: no piece tells when these can go.
            entry.whole||=ahead
        }}}
        return state
    }
    state:=start(data,entry,&s.field,.Field,low,high,phase,problems,e,resident,ahead,covers,urgent)
    if state<=.Coming {state=max(state,start(data,entry,&s.weights,.Weights,low,high,phase,problems,e,resident,ahead,covers,urgent))}
    if state<=.Coming {state=max(state,start(data,entry,&s.holes,.Holes,low,high,phase,problems,e,resident,ahead,covers,urgent))}
    if state<=.Coming {state=max(state,start(data,entry,&s.paint,.Paint,low,high,phase,problems,e,resident,ahead,covers,urgent))}
    return state
}

// Whether a job reads a page of source id.
@(private)
pages_coming :: proc "contextless" (data:^Terrain_Data,id:base.Asset_Id) -> bool {
    for slot in data.work {if slot.kind==.Page && slot.id==id {return true}}
    return false
}

// Remaining samples, counting the exact size of in-flight pages, even
// when a source changed since the page job started. A region being admitted
// already counts its own outstanding pages in source_region_cost.
@(private)
pages_room :: proc "contextless" (data:^Terrain_Data,region:=Ground_Region{}) -> (room:int) {
    room=int(data.settings.samples)-int(data.samples)
    for slot in data.work {
        if slot.kind!=.Page {continue}
        if region.entry!=nil && slot.id==region.entry.id && slot.epoch==data.epoch {
            a,b:=source_page_region(&region.entry.source,slot.grid,slot.index)
            if a.x<=region.high.x && a.y<=region.high.y && a.z<=region.high.z &&
               b.x>=region.low.x && b.y>=region.low.y && b.z>=region.low.z {continue}
        }
        #assert(size_of(f32)==size_of(Weights) && size_of(Weights)==size_of(Paint))
        room-=len(slot.page)/(slot.grid==.Holes?1:size_of(f32))
    }
    return
}

@(private)
page_unread :: proc(problems:^core.Problems,e:core.Entity,a:^host.Assets,id:base.Asset_Id) {
    name:[base.ASSET_ID_TEXT]u8
    core.report(problems,e,"terrain.page_unread","a page of terrain source %s could not be read from its file: it changed or is damaged; it is read again when the file is, or save the source again from the editor",host.assets_name(a,id,&name))
}

// The pages a terrain wants in memory do not fit in the samples of Terrain_Settings.
@(private)
budget_report :: proc(data:^Terrain_Data,entry:^Data_Source,problems:^core.Problems,e:core.Entity,a:^host.Assets) {
    name:[base.ASSET_ID_TEXT]u8
    core.report(problems,e,"terrain.budget","the pages of terrain source %s near its viewers need more samples than the %d of Terrain_Settings.samples; raise it, or lower Terrain_Settings.resident_distance",host.assets_name(a,entry.id,&name),data.settings.samples)
}

// What room there is for the pages of a source depends on: a page job taken,
// a page let go, read by an edit or a load, the budget of samples and the
// source itself. A piece for which the budget holds no more waits until it
// changes (Resident_Chunk.waits); never 0.
@(private)
pages_stamp :: proc "contextless" (data:^Terrain_Data,entry:^Data_Source) -> u64 {
    h:=base.hash_mix(u64(data.samples),data.pages_taken)
    h=base.hash_mix(h,data.stats.pages_left)
    h=base.hash_mix(h,u64(data.settings.samples)<<32|u64(data.epoch))
    return base.hash_mix(h,u64(entry.change))|1
}

// What a piece whose pages are all being read waits by: pages_wake ends that
// for those of a page that comes, a change of the source for all of them.
@(private)
coming_stamp :: proc "contextless" (data:^Terrain_Data,entry:^Data_Source) -> u64 {
    return base.hash_mix(base.hash_mix(u64(data.epoch),entry.content),entry.source.origin)|1
}

// What it depends on that a piece alone takes more than the budget of samples.
@(private)
budget_stamp :: proc "contextless" (data:^Terrain_Data,entry:^Data_Source) -> u64 {
    return base.hash_mix(u64(data.settings.samples)<<32|u64(data.epoch),u64(entry.change))|1
}

// Whether the last look at a piece found no room for its pages, and no job
// that runs may make any: it is not coming, so nothing is kept for it and
// nothing waits for it.
@(private)
piece_blocked :: proc "contextless" (data:^Terrain_Data,entry:^Data_Source,chunk:^Resident_Chunk) -> bool {
    if chunk.waits==0 {return false}
    return chunk.waits==budget_stamp(data,entry) || chunk.waits==pages_stamp(data,entry) && !work_drawing(data)
}

// Whether the pages of a region of samples are in memory: if not, a build
// starts reading them in jobs, or one the call waits for (urgent, and
// Terrain_Resident.wait) reads them now, within the budget of samples: past
// it its terrain says so and it waits too. covers: it takes any slot, waited
// for or not.
@(private)
pages_ready :: proc(data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,low,high:[3]int,covers,urgent:bool,phase:core.Phase,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> Pages_State {
    s:=&entry.source
    if source_region_held(s,low,high) {return .Ready}
    // Chunks share the page jobs of Volume nodes, even on a cut.
    if s.kind==.Volume || !urgent || !resident.wait {
        return pages_start(data,entry,low,high,phase,problems,source_owner(terrains,entry.id),resident,covers=covers,urgent=urgent)
    }
    need:=source_region_cost(s,low,high)-pages_room(data)
    if need>0 && !pages_reclaim(data,resident,entry,need) {
        budget_report(data,entry,problems,source_owner(terrains,entry.id),resident.assets)
        return .Blocked
    }
    before:=source_cost(s)
    read:=source_region_read(s,low,high,entry)
    data.samples=u32(int(data.samples)-before+source_cost(s))
    if data.phase!=nil {data.phase.pages+=1}
    if !read {page_unread(problems,source_owner(terrains,entry.id),resident.assets,entry.id)}
    return read?.Ready:.Blocked
}

// A Heightfield node reads source samples inside the detailed tiles and on
// the segments of its border below COARSE_LEVEL, including the normals.
@(private)
node_pages_ready :: proc(data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,index:int,border:^Piece_Border,tiles:u64,urgent:bool,phase:core.Phase,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> (state:Pages_State) {
    s:=&entry.source
    if !source_paged(s) {return}
    low,high:=quad_region(s,&entry.quad,index)
    cells:=int(s.chunk_cells)
    halo:=BORDER_HALO
    if tiles!=0 {
        for z in 0..<TILE_COLUMNS {for x in 0..<TILE_COLUMNS {
            if tiles&tile_bit(x,z)==0 {continue}
            first:=low+[2]int{x,z}*PAGE
            last:=first+PAGE
            from:=[3]int{max(first.x-halo,0),0,max(first.y-halo,0)}
            to:=[3]int{min(min(last.x,high.x)+halo,int(s.samples.x)-1),0,min(min(last.y,high.y)+halo,int(s.samples.z)-1)}
            state=max(state,pages_ready(data,resident,entry,from,to,urgent,urgent,phase,problems,terrains))
        }}
    }
    for side in 0..<4 {for level,k in border.sides[side] {
        if level>=COARSE_LEVEL && border.corners[side][k]>=COARSE_LEVEL && border.corners[side][k+1]>=COARSE_LEVEL {continue}
        from,to:[2]int
        switch side {
        case 0,1:
            x:=side==0?low.x:high.x
            from,to={x,low.y+k*cells},{x,min(low.y+(k+1)*cells,high.y)}
        case 2,3:
            z:=side==2?low.y:high.y
            from,to={low.x+k*cells,z},{min(low.x+(k+1)*cells,high.x),z}
        }
        from,to=from-halo,to+halo
        state=max(state,pages_ready(data,resident,entry,{max(from.x,0),0,max(from.y,0)},{min(to.x,int(s.samples.x)-1),0,min(to.y,int(s.samples.z)-1)},urgent,urgent,phase,problems,terrains))
    }}
    return
}

// A piece that waits to be built, and what puts it before those of any source (pieces_order).
@(private)
Pending_Piece :: struct {
    rank:u32,
    near:f32,
    depth:u32,  // the coarsest first; 0: as they are
    source:u32, // in Terrain_Resident.sources
    index:u32,
}

// Gathers the pending pieces of every source by what comes first, whatever
// source they are of: the distant ones of a Volume last. Of each, what
// nothing shows for, what holds blocks and what covers, then the nearest, and
// the coarsest where they are as near. A chunk of a Volume shows only under
// nodes that are built, so those come with it, and those that already show
// after the rest. A Heightfield goes by depth before distance, the chunks
// before the nodes that cover nothing: its opening cut already has the detail
// near each view. Without memory nothing is gathered.
// covering: a Volume still has a node to build where nothing shows, that the
// budget has or will have room for (piece_blocked). holding:
// a piece holds blocks for its build.
@(private)
pieces_order :: proc(data:^Terrain_Data,resident:^Terrain_Resident,stream:bool) -> (covering,holding:bool) {
    clear(&resident.order)
    for &source,at in resident.sources {
        q:=&source.quad
        if len(source.pending)==0 {continue}
        source.covering=false
        entry:=data_find(data,source.id)
        if entry==nil {continue}
        field:=entry.source.kind==.Heightfield
        volume:=!field && source_paged(&entry.source)
        for index in source.pending {
            chunk:=slot_at(&source.chunks,index)
            near:=piece_near(chunk,stream)
            far:=volume && stream && near>scene.RESIDENT_KEEP
            rank:u32
            for later in ([?]bool{far,!chunk.urgent,!chunk.paging,!chunk.wanted.preview,!chunk.covers,int(index)>=q.first[1] && (chunk.shown || field)}) {rank=rank<<1|u32(later)}
            depth:=u32(quad_depth(q,int(index)))
            if field {rank,depth=rank<<4|(chunk.covers?QUAD_DEPTH_MAX-depth:0),0} else {rank<<=4}
            if append(&resident.order,Pending_Piece{rank,near,depth,u32(at),index})!=1 {
                clear(&resident.order)
                return false,false
            }
            holding||=chunk.paging
            if volume && (chunk.urgent || chunk.covers) && !piece_blocked(data,entry,chunk) {
                covering=true
                source.covering||=chunk.urgent && !far
            }
        }
    }
    slice.sort_by(resident.order[:],proc(a,b:Pending_Piece) -> bool {
        if a.rank!=b.rank {return a.rank<b.rank}
        if a.near!=b.near {return a.near<b.near}
        if a.depth!=b.depth {return a.depth>b.depth}
        return a.source!=b.source?a.source<b.source:a.index<b.index
    })
    for &source in resident.sources {clear(&source.pending)}
    return
}

// What a piece whose pages are not ready waits by (Resident_Chunk.waits); 0: nothing, it is looked at in every call.
@(private)
pages_waits :: proc "contextless" (data:^Terrain_Data,entry:^Data_Source,state:Pages_State) -> u64 {
    #partial switch state {
    case .Coming:  return coming_stamp(data,entry)
    case .Blocked: return pages_stamp(data,entry)
    }
    return 0
}

@(private)
pages_wait :: proc "contextless" (waiting:^Terrain_Pending,blocked:bool) {
    if blocked {waiting.blocked+=1} else {waiting.pages+=1}
}

// Starts the jobs of the pending pieces of every source: a build, or the
// reading of the pages it needs first; lets go of the pieces no owner wants
// or shows.
@(private)
terrain_schedule :: proc(data:^Terrain_Data,resident:^Terrain_Resident,phase:core.Phase,stream:bool,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    covering,holding:=pieces_order(data,resident,stream)
    resident.turn=false
    // Whether a piece finds a slot: one that covers takes any. Jobs that start here only take them.
    free:[2]bool
    asked:=true
    entry:^Data_Source
    for piece in resident.order {
        if asked {free,asked=[2]bool{work_room(data),work_slot(data,true,false)!=nil},false}
        source:=&resident.sources[piece.source]
        if entry==nil || entry.id!=source.id {entry=data_find(data,source.id)}
        s:=&entry.source
        q:=&source.quad
        chunks:=q.first[1]
        index:=piece.index
        i:=int(index)
        chunk:=slot_at(&source.chunks,i)
        keep:=false
        if chunk.next.ready && !staged_fresh(entry,chunk,i) {staged_release(resident,chunk)}
        waiting:=&resident.stats.pending
        build: switch {
        case chunk.working: keep=true;waiting.working+=1
        // Built, it waits to show with its neighbors (pieces_show).
        case chunk.next.ready: keep=true;waiting.staged+=1
        case !chunk.resident:
            if (chunk.shown || chunk.mesh!={}) && !chunk.visible {chunk_evict(resident,source,i)}
        case chunk.shown && chunk.revision==data_version(entry,i) && chunk.built==chunk.wanted && !chunk.bare:
        // Its pages are being read, or the budget holds no more: nothing to look at until one of them comes, or any goes.
        case !(chunk.urgent && resident.wait) && chunk.waits!=0 && (chunk.waits==coming_stamp(data,entry) || chunk.waits==pages_stamp(data,entry) || chunk.waits==budget_stamp(data,entry)):
            keep=true
            pages_wait(waiting,piece_blocked(data,entry,chunk))
        case:
            urgent:=chunk.urgent
            // What covers where nothing shows takes any slot, waited for or not. Of a
            // Heightfield only what its opening cut leaves (work_room).
            covers:=urgent || chunk.covers
            chunk.waits=0
            // Refinements must not hold the blocks the roots around them need.
            room:=urgent || (!source.covering || chunk.paging) && (covers && s.kind==.Volume || free[0])
            // Where its directory holds no surface a piece is empty: nothing is read or built.
            empty:=s.kind==.Volume && chunk.wanted.join==0 && piece_empty(entry,chunk,i,source.join.ground=={})
            // Most of a Volume that streams waits here for a slot, in every call: nothing else is looked at.
            if s.kind==.Volume && !empty && !chunk.paging && !(room && free[int(covers)]) {keep=true;waiting.slots+=1;break build}
            asked=room
            border:^Piece_Border
            edges:[SIDES]Edge_Read
            owner:=resident_owner_find(resident,source.owner,source.id)
            if owner!=nil && (s.kind==.Heightfield || chunk.wanted.join!=0) {edges=owner_edges(resident,data,owner)}
            if s.kind==.Volume {
                if empty {
                    if chunk.mesh!={} && chunk.visible && chunk.edits!=data_edits(entry,i) {
                        chunk.next={revision=data_version(entry,i),built=chunk.wanted,ready=true}
                        if !chunk.listed {chunk.listed=true;append(&source.staged,u32(i))}
                    } else {piece_take_empty(resident,entry,source,i)}
                    break build
                }
                low,high:=piece_pages_region(s,q,i)
                if !room {keep=true;waiting.slots+=1;break build}
                // A piece must fit before it takes any blocks. A partial read of a
                // node fills the slots, and resumes before new nodes on the next pass.
                if source_paged(s) && !chunk.paging && !source_region_held(s,low,high) {
                    if resident.turn {keep=true;waiting.turn+=1;break build}
                    if work_slot(data,covers,false)==nil {keep=true;waiting.slots+=1;break build}
                    cost:=source_region_cost(s,low,high)
                    if cost>int(data.settings.samples) {
                        // Whatever goes: it asks for no room, which others can use.
                        budget_report(data,entry,problems,source.owner,resident.assets)
                        chunk.waits=budget_stamp(data,entry)
                        keep=true
                        pages_wait(waiting,true)
                        break build
                    }
                    need:=cost-pages_room(data,{entry,low,high})
                    // While a Volume covers nothing somewhere, detail leaves it half of the samples.
                    if covering && !covers && need>-int(data.settings.samples)/2 {keep=true;waiting.turn+=1;break build}
                    if need>0 && pages_leave(data,resident,entry) {need=source_region_cost(s,low,high)-pages_room(data,{entry,low,high})}
                    if need>0 {
                        if !pages_reclaim(data,resident,entry,need) {
                            if holding || work_drawing(data) {resident.turn=true;keep=true;waiting.turn+=1;break build}
                            budget_report(data,entry,problems,source.owner,resident.assets)
                            chunk.waits=pages_stamp(data,entry)
                            keep=true
                            pages_wait(waiting,true)
                            break build
                        }
                    }
                    chunk.paging=i>=chunks
                }
                state:=pages_ready(data,resident,entry,low,high,covers,urgent,phase,problems,terrains)
                // And what it reads of the Volumes beside it, while there is room for them: without them its own stand in.
                if state==.Ready {for &edge,k in edges {
                    from,to:=edge_region(s,&edge,k,low,high) or_continue
                    beside:=data_find(data,edge.id)
                    state=pages_ready(data,resident,beside,from,to,covers,urgent,phase,problems,terrains)
                    if state==.Blocked && !pages_coming(data,beside.id) {region_pages_tell(&beside.source,from,to);state=.Ready}
                    if state!=.Ready {break}
                }}
                if state!=.Ready {
                    keep=true
                    stuck:=state==.Blocked && !work_drawing(data)
                    chunk.waits=pages_waits(data,entry,state)
                    if stuck && chunk.paging {
                        // Two nodes that each hold a part and cannot go on: this one gives its own back.
                        chunk.paging=false
                        pages_let_go(entry,low,high)
                        waiting.turn+=1
                    } else {pages_wait(waiting,stuck)}
                    break build
                }
            } else if !room {
                keep=true
                waiting.slots+=1
                break build
            } else if i<chunks {
                if low,high,ok:=chunk_pages_region(s,i);ok {
                    if state:=pages_ready(data,resident,entry,low,high,urgent,urgent,phase,problems,terrains);state!=.Ready {
                        chunk.waits=pages_waits(data,entry,state)
                        keep=true
                        pages_wait(waiting,state==.Blocked && !work_drawing(data))
                        break build
                    }
                }
            } else if s.kind==.Heightfield {
                border=&resident.border
                levels:=resident_border(resident,source)
                a,b:=quad_chunks(q,i)
                piece_border(&levels,a,b,border)
                if state:=node_pages_ready(data,resident,entry,i,border,chunk.wanted.tiles,urgent,phase,problems,terrains);state!=.Ready {
                    keep=true
                    pages_wait(waiting,state==.Blocked && !work_drawing(data))
                    break build
                }
            }
            // Unless this call waits for it, a build runs in the background: what covers where nothing shows
            // on more workers than the rest, so distant Volume peaks finish in frames, not seconds.
            waited:=urgent && resident.wait
            slot:=work_slot(data,covers,!waited,build=true)
            if slot==nil {
                keep=true
                waiting.slots+=1
                break build
            }
            // The pages it reads across a side may go with it, unless what is resident there holds them.
            if s.kind==.Volume {
                low,high:=piece_pages_region(s,q,i)
                for &edge,k in edges {
                    from,to:=edge_region(s,&edge,k,low,high) or_continue
                    if beside:=data_find(data,edge.id);beside!=nil {pages_let_go(beside,from,to)}
                }
            }
            if !work_build(data,slot,entry,source.owner,i,chunk.wanted,covers,urgent,phase,host.assets_limits(resident.assets),border,&source.join,edges,waited) {
                name:[base.ASSET_ID_TEXT]u8
                core.report(problems,source.owner,"terrain.memory","out of memory for the border of a piece of terrain source %s; it is built in a later frame: free memory, or make the source smaller",host.assets_name(resident.assets,entry.id,&name))
                keep=true
                break build
            }
            chunk.working=true
            waiting.working+=1
        }
        if !keep && chunk.paging {
            chunk.paging=false
            if !chunk.working {piece_let_go(entry,i)}
        }
        if keep {append(&source.pending,index)} else {chunk.dirty=false}
    }
}

// Lets go of the pages of a paged source over the regions something stopped
// reading (pages_let_go) that no resident chunk reads nor any other piece,
// once no job reads the source. Only the pieces about those regions are looked
// at. False when there was nothing to look at yet.
@(private)
pages_leave :: proc(data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source) -> bool {
    s:=&entry.source
    if entry.leaving_count==0 || !source_paged(s) || pages_reading(data,entry.id) {return false}
    regions:=entry.leaving[:entry.leaving_count]
    if entry.whole {
        regions=regions[:1]
        regions[0]={{},s.field.size-1}
    }
    shown:=false
    for region in regions {
        for &source in resident.sources {
            if source.id!=entry.id || source.chunks.count!=len(entry.dirty) {continue}
            shown=true
            q:=&source.quad
            if s.kind==.Volume && region[0]=={} && region[1]==s.field.size-1 {
                volume_pages_mark(resident,&source,s,true)
                continue
            }
            // A Volume node keeps blocks only while it pages, builds or is needed for a move.
            for depth in 0..=(s.kind==.Volume?q.depth:0) {
                from,to:=pieces_reading(s,q,depth,region[0],region[1])
                for z in from.z..=to.z {for y in from.y..=to.y {for x in from.x..=to.x {
                    i:=quad_index3(q,depth,{x,y,z})
                    chunk:=slot_at(&source.chunks,i)
                    if !(chunk!=nil && (depth==0 && chunk.resident || chunk.working || chunk.paging) || ground_reads(resident,slot_at(&source.grounds,i))) {continue}
                    low,high:=piece_pages_region(s,q,i)
                    region_pages_mark(s,linalg.max(low,region[0]),linalg.min(high,region[1]))
                }}}
            }
        }
        if !shown {return false}
        // The builds of a Volume wait for the pages they read, on both sides of an edge.
        left,freed:=source_pages_leave(s,returning=s.kind==.Volume,low=region[0],high=region[1])
        data.stats.pages_left+=u64(left)
        data.samples-=u32(freed)
    }
    entry.leaving_count,entry.whole=0,false
    return true
}

// The layers of a source as each piece shows them: the texture of their
// table, made again when its layers or the assets change.
@(private)
resident_layers_override :: proc(resident:^Terrain_Resident,source:^Resident_Source,s:^Source) -> render.Material_Values {
    a:=resident.assets
    stamp:=[2]u64{a.revision,a.structure}
    if source.override_info.layer_count!=s.layer_count || source.override_info.layers!=s.layers || source.override_assets!=stamp {
        source.override_info.layers=s.layers
        source.override_info.layer_count,source.override_assets=s.layer_count,stamp
        // The assets change as pieces come and go: a texture of the same table stays.
        pixels:[4*LAYERS_TEXELS*LAYERS_MAX]u8
        stylized:=layers_table(a,s,pixels[:4*LAYERS_TEXELS*int(s.layer_count)])
        if source.table!={} && pixels==source.table_pixels {return source.override}
        if source.table!={} {resident_texture_release(resident,source.table);source.table={}}
        source.table,_=host.assets_texture_generate(a,pixels[:4*LAYERS_TEXELS*int(s.layer_count)],LAYERS_TEXELS,int(s.layer_count),false,"terrain layers",texels=true)
        source.table_pixels=pixels
        source.override=render.MATERIAL_VALUES_DEFAULT
        render.material_texture(&source.override,base.name_hash("layers"),0,source.table)
        if stylized {render.material_value(&source.override,"stylized",1)}
        // Releasing the texture it held changed the assets.
        source.override_assets={a.revision,a.structure}
    }
    return source.override
}

// Lets go of the mesh of a piece and of the textures of its maps.
@(private)
piece_release :: proc(resident:^Terrain_Resident,chunk:^Resident_Chunk) {
    resident_mesh_release(resident,chunk.mesh)
    resident_maps_release(resident,&chunk.maps)
    chunk.mesh,chunk.shape={},{}
}

@(private)
visible_piece :: proc(s:^Source,q:^Quad,owner:^Resident_Owner,slot:int) -> int {
    coord:=quad_place(s,q,slot)
    for i:=slot;i>=0 && quad_place(s,q,i)==coord;i=quad_parent(q,i) {
        if n:=slot_at(&owner.nodes,i);n!=nil && n.visible {return i}
    }
    return -1
}

// Shows the pieces of a source for an owner: every one when its appearance,
// its count or the chunk tables changed; otherwise only those published or
// let go since the last call, and those it began or stopped showing.
@(private)
owner_publish :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,physics:phys.Physics_Settings,problems:^core.Problems,seen:bool) {
    tint:=owner.tint
    if !seen || owner.full {
        tint=render.MATERIAL_VALUES_DEFAULT
        if value,ok:=core.get(core.read(c.looks),owner.entity);ok {tint.color,tint.emission=value.color,value.emission}
    }
    // A program of its own reads its parameters from its material.
    override:=entry.source.layers_material=={}?resident_layers_override(resident,source,&entry.source):render.MATERIAL_VALUES_DEFAULT
    material:=piece_material(&entry.source)
    appearance:=material!=owner.material || tint!=owner.tint || override!=owner.override
    full:=owner.full || appearance
    owner.material=material
    owner.tint=tint
    owner.override=override
    owner.full=false
    // Each origin shows at most one piece. Retire the previous cut before
    // assigning any slot, even when a turn replaces the whole view.
    changes:=owner.changed[:]
    clear(&owner.changed)
    all:[]u32
    if full {all=owner.visit[:]}
    for list in ([3][]u32{changes,source.changed[:],all}) {
        for index in list {
            coord:=quad_place(&entry.source,&source.quad,int(index))
            slot:=chunk_index(&entry.source,coord)
            if !slots_hold(&owner.nodes,slot) {owner.full=true;continue}
            origin:=slot_at(&owner.nodes,slot)
            if origin.pass==resident.pass {continue}
            origin.pass=resident.pass
            piece:=visible_piece(&entry.source,&source.quad,owner,slot)
            if piece>=0 && slot_at(&source.chunks,piece).shown {
                append(&owner.changed,u32(piece))
                continue
            }
            e:=origin.entity
            if e==core.NONE {continue}
            origin.entity=core.NONE
            if chunk_entity_matches(c,e,owner.entity,coord,0,true) {
                core.destroy(c.commands.entities,e)
            }
        }
    }
    for piece in owner.changed {
        owner_chunk_show(c,data,resident,owner,entry,source,int(piece),appearance,physics,problems)
    }
    clear(&owner.changed)
}

@(private)
owner_chunk_show :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,piece:int,appearance:bool,physics:phys.Physics_Settings,problems:^core.Problems) {
    s,q:=&entry.source,&source.quad
    coord:=quad_place(s,q,piece)
    slot:=chunk_index(s,coord)
    chunk,node:=slot_at(&source.chunks,piece),slot_at(&owner.nodes,piece)
    depth:=u8(quad_depth(q,piece))
    origin:=slot_at(&owner.nodes,slot)
    e:=origin.entity
    created:=false
    // Its entity stands where its mesh is relative to (chunk_place); one of a
    // piece at another place, of another size of the source, goes.
    place:=core.TRANSFORM_IDENTITY
    place.position=chunk_origin(s,coord)
    placed :: proc(c:^Chunk_Tables,e:core.Entity,place:core.Transform) -> bool {
        local,has:=core.get(c.locals,e)
        return has && local==place
    }
    if chunk_entity_matches(c,e,owner.entity,coord,depth,true) && !placed(c,e,place) {
        core.destroy(c.commands.entities,e)
    }
    if !chunk_entity_matches(c,e,owner.entity,coord,depth,true) {
        e=core.commands_create(c.commands)
        core.commands_add(c.commands,e,place)
        core.commands_add(c.commands,e,core.Parent{entity=owner.entity})
        origin.entity=e
        created=true
    }
    old,has_old:=core.get(c.chunks,e)
    held,_:=render.mesh_of(c.meshes,c.generated,e)
    joined:=depth==0 && chunk.built.join!=0
    if has_old && old.depth==depth && old.revision==chunk.revision && old.lod==chunk.built.lod && old.joined==joined && held.mesh==chunk.mesh && !core.has(c.generated,e) && !appearance && !created {resident.stats.reused+=1;return}
    core.add(c.chunks,e,Terrain_Chunk{owner.entity,coord,chunk.revision,chunk.built.lod,depth,joined})
    if chunk.mesh=={} {
        piece_hide(c,e)
        return
    }
    material:=chunk.shape.holed?piece_material(s,true):owner.material
    mesh:=render.Mesh_Renderer{mesh=chunk.mesh,shape=.None,material=material,shadows=true}
    look:=owner.tint
    render.material_values_over(&look,&owner.override)
    piece_values(&look,chunk.maps,chunk.shape)
    if core.has(c.generated,e) {core.remove(c.generated,e)}
    core.add(c.meshes,e,mesh)
    core.add(c.looks,e,look)
}

@(private)
piece_hide :: proc(c:^Chunk_Tables,e:core.Entity) {
    if core.has(c.meshes,e) {core.remove(c.meshes,e)}
    if core.has(c.looks,e) {core.remove(c.looks,e)}
    if core.has(c.generated,e) {core.remove(c.generated,e)}
}

// The loaded source of the terrain a request names; without it the request is a problem of that entity.
// The terrain a request edits and its brush as its source reads it: what an
// edit keys on from here on, also on the network. error: a scale of the
// terrain the brush cannot take (brush_local).
@(private)
edit_resolve :: proc(request:Edit_Request,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,$B)) -> (resolved:Edit_Request,error:Edit_Error,ok:bool) {
    owner:=request.owner
    if owner==core.NONE {owner=dig_owner(request.brush,data,terrains,worlds) or_return}
    kind:=Source_Kind.Heightfield
    if marker,found:=core.get(terrains,owner);found {if entry:=data_find(data,marker.source);entry!=nil {kind=entry.source.kind}}
    resolved.owner=owner
    resolved.brush,error=brush_local(request.brush,edit_place(worlds,owner),kind)
    return resolved,error,true
}

@(private)
edit_place :: proc(worlds:^core.Table(core.World_Transform,$A),owner:core.Entity) -> mm.Transform {
    if world,found:=core.get(worlds,owner);found {return world.transform}
    return mm.TRANSFORM_IDENTITY
}

// The terrain a brush of the world touches: of several, the nearest to its
// center, then the one of the smallest footprint (a Volume over the ground it
// joins). A Heightfield reaches any height.
@(private)
dig_owner :: proc(brush:Brush,data:^Terrain_Data,terrains:^core.Table(Terrain,$A),worlds:^core.Table(core.World_Transform,$B)) -> (owner:core.Entity,ok:bool) {
    best,smallest:=max(f32),max(f32)
    for marker,row in terrains.values[:core.count(terrains)] {
        entry:=data_find(data,marker.source)
        if entry==nil {continue}
        e:=core.entity_at(terrains,row)
        local,_:=brush_local(brush,edit_place(worlds,e),entry.source.kind)
        s:=&entry.source
        low,high:=source_box(s,{},s.field.size-1)
        outside:=linalg.max(low-local.center,local.center-high,[3]f32{})
        distance:=linalg.length(outside)
        reach:=max(local.radius,linalg.length(local.extent))
        area:=(high.x-low.x)*(high.z-low.z)
        if !(distance<=reach) || distance>best || distance==best && area>=smallest {continue}
        owner,ok,best,smallest=e,true,distance,area
    }
    return
}

@(private)
request_source :: proc(data:^Terrain_Data,terrains:^core.Table(Terrain,$A),owner:core.Entity,request:string,problems:^core.Problems,a:^host.Assets) -> (entry:^Data_Source,ok:bool) {
    marker,known:=core.get(terrains,owner)
    if !known {
        core.report(problems,owner,"terrain.request_owner","%s of a terrain named this entity, which has no Terrain; name the entity of the terrain",request)
        return
    }
    if marker.source=={} {
        core.report(problems,owner,"terrain.no_source","%s of this terrain was refused: Terrain.source is empty; set it to a .terrain of the assets",request)
        return
    }
    entry=data_find(data,marker.source)
    if entry==nil {
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,owner,"terrain.not_loaded","%s of this terrain was refused: its source %s is not loaded; another problem of this entity says why",request,host.assets_name(a,marker.source,&name))
        return
    }
    return entry,true
}

@(private)
edit_report :: proc(problems:^core.Problems,owner:core.Entity,a:^host.Assets,entry:^Data_Source,brush:Brush,error:Edit_Error) {
    name:[base.ASSET_ID_TEXT]u8
    source:=host.assets_name(a,entry.id,&name)
    #partial switch error {
    case .None:
    case .Kind:
        core.report(problems,owner,"terrain.edit_kind","a %v brush changed nothing of %s, a %v: %s",brush.kind,source,entry.source.kind,edit_error_fix(error,brush.kind))
    case .Out_Of_Memory:
        core.report(problems,owner,"terrain.memory","a %v of source %s changed nothing: %s",brush.kind,source,edit_error_fix(error,brush.kind))
    case:
        core.report(problems,owner,"terrain.edit_invalid","a %v brush changed nothing of %s: %s",brush.kind,source,edit_error_fix(error,brush.kind))
    }
}

// Changes the layers of a source as a request of request_layer asks.
// Invalid when its layers do not allow it; Out_Of_Memory, applied or not.
@(private)
data_layer :: proc(data:^Terrain_Data,entry:^Data_Source,change:Layer_Change) -> (applied:bool,error:Edit_Error) {
    s:=&entry.source
    work_wait(data,entry.id)
    previous_cost:=source_cost(s)
    if change.remove {
        // Taking a layer away rewrites every weight, page by page; what it cannot take away is invalid.
        if change.index>=s.layer_count || s.layer_count==1 {return false,.Invalid}
        removed:=source_layer_remove(s,int(change.index))
        data.samples=u32(int(data.samples)-previous_cost+source_cost(s))
        if !removed {return false,.Out_Of_Memory}
    } else if !source_layer_set(s,int(change.index),change.layer) {return false,.Invalid}
    source_pages_edited(s)
    data_mark_all(entry)
    data.stats.edits+=1
    return true,.None
}

@(private)
layer_report :: proc(problems:^core.Problems,owner:core.Entity,a:^host.Assets,entry:^Data_Source,change:Layer_Change,error:Edit_Error) {
    name:[base.ASSET_ID_TEXT]u8
    #partial switch error {
    case .Invalid:
        core.report(problems,owner,"terrain.layer_invalid","layer %d of terrain source %s was not changed: a source has from 1 to %d layers, added one after another, with a tiling above zero and up to 10000 m, a height blend from 0 to 1 and ordered ranges, and keeps its last one; name an existing layer, or the next one to add it",change.index,host.assets_name(a,entry.id,&name),LAYERS_MAX)
    case .Out_Of_Memory:
        source_memory(problems,owner,a,entry.id)
    }
}

// The pages of a paged source a brush reads and writes, into memory: an edit
// is applied in its tick wherever it is.
@(private)
brush_pages_read :: proc(entry:^Data_Source,brush:Brush) -> bool {
    s:=&entry.source
    if !source_paged(s) {return true}
    if brush_check(brush)!=.None {return true}
    origin:=source_origin(s)
    reach:=max(brush.radius,brush.extent.x,brush.extent.y,brush.extent.z,0)*1.75/s.cell+max(brush.blend,0)/s.cell+3
    if s.kind==.Volume {reach+=SDF_BAND_CELLS}
    limit:=f32(SAMPLES_MAX)
    low,high:[3]int
    for axis in 0..<3 {
        if s.kind==.Heightfield && axis==1 {continue}
        center:=(brush.center[axis]-origin[axis])/s.cell
        end:=center+(brush.kind==.Ramp || brush.shape==.Capsule?brush.delta[axis]/s.cell:0)
        low[axis],high[axis]=int(clamp(min(center,end)-reach,-1,limit)),int(clamp(max(center,end)+reach,-1,limit))
        if high[axis]<0 {return true}
    }
    return source_region_read(s,low,high,nil)
}

@(private)
terrain_edits :: proc(terrains:^core.Table(Terrain),worlds:^core.Table(core.World_Transform,.Read),
                      data:^Terrain_Data,requests:^Terrain_Requests,digs:^Terrain_Digs,
                      app:^host.App,problems:^core.Problems,playing:bool) {
    zone:=host.profile_part(app,"terrain edits")
    defer base.profile_end(zone)
    pending :: proc(owner:core.Entity,terrains:^core.Table(Terrain),data:^Terrain_Data) -> bool {
        for row in 0..<core.count(terrains) {
            if owner!=core.NONE && core.entity_at(terrains,row)!=owner {continue}
            id:=core.at(terrains,row).source
            if id!={} && data_find(data,id)==nil && !slice.contains(data.unread[:],id) {return true}
        }
        return false
    }
    // A brush over an edge two terrains share writes both.
    compact :: proc(q:^core.Queue($T),kept:int) {
        if kept==0 {_=core.take(q);return}
        if kept<len(q.items) {base.truncate(&q.items,kept);q.changes+=1}
    }
    kept:=0
    for asked in requests.edits.items {
        if playing && pending(asked.owner,terrains,data) {requests.edits.items[kept]=asked;kept+=1;continue}
        spread,count:=edit_spread(asked,data,terrains,worlds);for asked_edit in spread[:count] {
        request,scaled:=edit_resolve(asked_edit,data,terrains,worlds) or_continue
        entry:=request_source(data,terrains,request.owner,"an edit",problems,app.assets) or_continue
        change:=scaled==.None?data_edit(data,entry,request.brush):Change{error=scaled}
        if change.error!=.None {
            edit_report(problems,request.owner,app.assets,entry,request.brush,change.error)
            continue
        }
        if !change.changed {continue}
        if playing {dig_push(digs,request.owner,entry,worlds)}
        entry.source.revision+=1
        for value,row in terrains.values[:core.count(terrains)] {if value.source==entry.id {core.edit_at(terrains,row).revision=entry.source.revision}}
    }}
    compact(&requests.edits,kept)
    kept=0
    for request in requests.layers.items {
        if playing && pending(request.owner,terrains,data) {requests.layers.items[kept]=request;kept+=1;continue}
        entry:=request_source(data,terrains,request.owner,"a layer change",problems,app.assets) or_continue
        applied,error:=data_layer(data,entry,request.change)
        layer_report(problems,request.owner,app.assets,entry,request.change,error)
        if !applied {continue}
        entry.source.revision+=1
        for value,row in terrains.values[:core.count(terrains)] {if value.source==entry.id {core.edit_at(terrains,row).revision=entry.source.revision}}
    }
    compact(&requests.layers,kept)
}

@(step="fixed",prepare,loops="game editor",stage="simulate",before="physics_prepare",stale="World_Transform")
terrain_update :: proc(
    commands:core.Commands,terrains:^core.Table(Terrain),chunks:^core.Table(Terrain_Chunk),
    locals:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),ids:^core.Table(core.Id,.Read),colliders:^core.Table(phys.Collider),
    meshes:^core.Table(render.Mesh_Renderer),looks:^core.Table(render.Material_Values),
    generated:^core.Table(render.Generated_Mesh),
    data:^Terrain_Data,resident:^Terrain_Resident,requests:^Terrain_Requests,digs:^Terrain_Digs,settings:Terrain_Settings,app:^host.App,time:core.Time,frame:core.Frame_Time,
    view:core.View,camera_views:core.Ref(camera.Camera_Views),worlds:^core.Table(core.World_Transform,.Read),sources:core.Ref(scene.Streaming_Sources),simulation:core.Ref(scene.Simulation_Sources),kept:^core.Table(scene.Far_Kept,.Read),physics:phys.Physics_Settings,
    loads:core.Ref(scene.Section_Loads),waits:^scene.Load_Waits,problems:^core.Problems,focus:Terrain_Focus,queries:^core.Ground_Queries,ground:^Terrain_Ground,
    rigids:^core.Table(phys.Rigid_Body,.Read),characters:^core.Table(phys.Character,.Read),references:^core.Table(scene.Scene_Reference,.Read),
    grounds:^core.Table(Terrain_Collider),fields:^core.Table(phys.Collider_Field),collision_meshes:^phys.Collider_Meshes,
) {
    c:=Chunk_Tables{commands,chunks,locals,parents,ids,colliders,meshes,looks,generated,grounds,fields}
    if resident==nil || app.assets==nil || frame.phase!=.Fixed {return}
    if !data_ready(data,settings,app.allocator) || !work_ready(data,&app.jobs,app.allocator) {
        core.report(problems,core.NONE,"terrain.memory","out of memory for the list of %d terrain sources of Terrain_Settings.sources; no terrain shows until it fits: free memory, or lower it",max(settings.sources,1))
        return
    }
    data.settings.resident_distance=settings.resident_distance
    if len(data.entries)==0 && len(data.unread)==0 {data.registry=app.assets.registry.revision}
    // Other data: what the resident of the World it was copied from built for it, or nothing.
    if (!resident.ready || resident.epoch!=data.epoch) && !resident_sync(resident,data,app.assets,app.allocator,problems) {return}
    data_link_set(data,resident.link)
    resident.pass+=1
    resident.picking=!time.playing
    resident.wait=!time.playing
    // What the call does, by its phase: the fixed one is what the simulation reads.
    whole:=host.profile_part(app,"terrain fixed")
    defer base.profile_end(whole)
    data.counts,data.phase=&resident.stats,&resident.stats.fixed
    defer data.counts,data.phase=nil,nil
    data.phase.calls+=1
    // What the jobs of the calls before made shows before the sources change again.
    zone:=host.profile_part(app,"terrain take")
    if !time.playing {works_take(&c,data,resident,frame.phase,physics,problems,terrains)}
    base.profile_end(zone)
    zone=host.profile_part(app,"terrain sources")
    // A source is read again when its file changes, on disk or in the memory
    // of the registry; the revision of an owner is the key of the history of
    // its editor.
    registry_changed:=data.registry!=app.assets.registry.revision
    if registry_changed {
        data.registry=app.assets.registry.revision
        clear(&data.unread)
        for &entry in data.entries {
            if terrain_stamp(app.assets,entry.id)==entry.stamp {continue}
            work_wait(data,entry.id)
            load:^Source_Load
            if time.playing {
                // Play may have inherited its first version from a synchronous editor read.
                load=data_load_begin(resident,app,entry.id,replaces=true)
                if load==nil || !host.content_available(app,&load.ticket) {data.registry=~app.assets.registry.revision;continue}
            }
            data_reload(data,&entry,app.assets,problems,terrains,load)
        }
    }
    named:=make([dynamic]base.Asset_Id,context.temp_allocator)
    scene.loads_waiting(loads.ptr,&named)
    for id in named {
        if data_find(data,id)!=nil || slice.contains(data.unread[:],id) {continue}
        record,found:=asset.registry_find(&app.assets.registry,id)
        if !found || record.kind!=TERRAIN_KIND {continue}
        // The section waits for it: no tick does, nor an explicit step.
        load:=data_load_begin(resident,app,id,ahead=true)
        if load==nil || !host.content_available(app,&load.ticket) {scene.load_wait(waits,id);continue}
        data_load_end(data,load,app.assets,problems,terrains)
    }
    for marker,row in terrains.values[:core.count(terrains)] {
        if marker.source=={} {continue}
        entry:=data_find(data,marker.source)
        if entry==nil {
            if slice.contains(data.unread[:],marker.source) {continue}
            if time.playing {
                load:=data_load_begin(resident,app,marker.source)
                if load==nil || !host.content_available(app,&load.ticket) {continue}
                entry=data_load_end(data,load,app.assets,problems,terrains)
            } else {entry=data_load(data,app.assets,marker.source,problems,terrains.entities[row])}
            if entry==nil {continue}
        }
        if entry.source.revision!=marker.revision && (time.playing || marker.revision==0 || resident_owner_find(resident,terrains.entities[row],marker.source)==nil) {
            core.edit_at(terrains,row).revision=entry.source.revision
        }
    }
    base.profile_end(zone)
    terrain_edits(terrains,worlds,data,requests,digs,app,problems,time.playing)
    if time.playing {
        // Entering Play from an edited World retires editor picking children.
        for row in 0..<core.count(chunks) {
            e:=core.entity_at(chunks,row)
            if !core.has(ids,e) {core.commands_destroy(commands,e)}
        }
    }
    full:=terrain_chunks_prune(&c,terrains,resident)
    recover:=owners_sync(&c,resident,data,terrains,kept,problems,references)
    // Only the editor places children for brush picking.
    if recover && !time.playing {
        for chunk,row in chunks.values {
            marker,known:=core.get(terrains,chunk.owner)
            if !known {continue}
            owner:=resident_owner_find(resident,chunk.owner,marker.source)
            entry:=data_find(data,marker.source)
            if owner==nil || owner.started || entry==nil {continue}
            slot:=chunk_index(&entry.source,chunk.coord)
            e:=chunks.entities[row]
            if slot<0 || !chunk_entity_matches(&c,e,owner.entity,chunk.coord,chunk.depth) {continue}
            if !slots_hold(&owner.nodes,slot) {source_memory(problems,owner.entity,app.assets,owner.source);continue}
            slot_at(&owner.nodes,slot).entity=e
            append(&owner.changed,u32(slot))
        }
    }
    {
        zone=host.profile_part(app,"terrain choose")
        if !resident_bodies(resident,rigids,characters,worlds,references,locals,parents) {
            clear(&resident.bodies);clear(&resident.resting)
            base.profile_end(zone)
            core.report(problems,core.NONE,"terrain.memory","out of memory for body positions. Terrain keeps its previous coverage until it can retry. Free memory or reduce the number of moving bodies")
            return
        }
        // What changed in the data is chosen for in this call. Pieces that only
        // wait to be built choose nothing again: what they wait for changes
        // the marks of the evaluation when it comes (a page read, a piece shown).
        changed:=false
        for &entry in data.entries {changed||=len(entry.pending)>0}
        if time.playing {
            // Only a visual cut consumes the pending list.
            for &entry in data.entries {
                for index in entry.pending {entry.dirty[index]=false}
                clear(&entry.pending)
            }
            for &source in resident.sources {
                for i in source.pending {slot_at(&source.chunks,i).dirty=false}
                clear(&source.pending)
            }
        } else {data_pending_spread(data,resident)}
        resident_joins(resident,data,terrains,ids,worlds,locals,problems)
        owners_sides(resident,data,terrains,worlds,ids)
        if !time.playing {
            resident_lod(resident,data,worlds,lod_views_of(view,camera_views,app),sources,simulation,settings,terrains,&c,problems,changed,focus)
            resident_cut(resident,data)
        }
        // Release pages freed by completed Volume nodes or evicted chunks before
        // scheduling new reads so the next Volume root reuses their sample budget.
        for &entry in data.entries {pages_leave(data,resident,&entry)}
        base.profile_end(zone)
        zone=host.profile_part(app,"terrain colliders")
        around:[]scene.Source
        if time.playing {
            if simulation.ptr!=nil {around=simulation.ptr.items[:clamp(simulation.ptr.count,0,scene.SOURCES_MAX)]}
            if resident.grounds_full {coverage_restore(ground,resident)}
        } else if sources.ptr!=nil {
            around=sources.ptr.items[:clamp(sources.ptr.count,0,scene.SOURCES_MAX)]
        }
        grounds_recover(&c,resident)
        grounds_update(&c,data,resident,collision_meshes,worlds,around,settings,time,frame.phase,physics,problems,terrains)
        base.profile_end(zone)
    }
    if !time.playing {
        schedule_pieces(&c,data,resident,app,frame.phase,settings,physics,problems,terrains)
        zone=host.profile_part(app,"terrain show")
        for &entry in data.entries {pages_leave(data,resident,&entry)}
        seen:=!shown_touched(terrains,&c,&resident.shown)
        for marker,row in terrains.values[:core.count(terrains)] {
            entry:=data_find(data,marker.source)
            if entry==nil {continue}
            source:=resident_source_find(resident,marker.source,terrains.entities[row])
            if source==nil {continue}
            owner:=resident_owner(resident,terrains.entities[row],entry,problems)
            if owner==nil {continue}
            if full {owner.full=true}
            owner_publish(&c,data,resident,owner,entry,source,physics,problems,seen)
        }
        for &source in resident.sources {clear(&source.changed)}
        base.profile_end(zone)
    }
    for &request in core.take(&requests.saves) {
        entry:=request_source(data,terrains,request.owner,"a save",problems,app.assets) or_continue
        work_wait(data,entry.id)
        path:=base.text_get(request.path[:])
        own,_:=terrain_file(app.assets,entry.id)
        if path=="" {path=own}
        name:[base.ASSET_ID_TEXT]u8
        if path=="" {
            core.report(problems,request.owner,"terrain.save_path","terrain source %s was not saved: it has no file in the assets and the request named none; pass the path to write",host.assets_name(app.assets,entry.id,&name))
        } else if time.playing {
            bytes,error:=source_bytes(&entry.source,entry.id,&app.assets.types,app.allocator)
            if error!=.None {source_memory(problems,request.owner,app.assets,entry.id);continue}
            if path==own {entry.source.origin=asset.blob_hash(bytes)}
            if time.resimulating {delete(bytes,app.allocator);continue}
            if resident.writes==nil {resident.writes=make([dynamic]Terrain_Write,app.allocator)}
            if append(&resident.writes,Terrain_Write{request,entry.id,bytes})!=1 {
                delete(bytes,app.allocator)
                source_memory(problems,request.owner,app.assets,entry.id)
            }
        } else if error:=source_save(&entry.source,path,entry.id,&app.assets.types,path==own);error!=.None {
            core.report(problems,request.owner,"terrain.save","terrain source %s was not saved to %s: %v; %s",host.assets_name(app.assets,entry.id,&name),path,error,error==.Invalid?"a value of the source is not finite or is out of range: edit it again before saving":"check that the folder exists and the file can be written")
        } else {
            data.stats.saves+=1
        }
    }
    for i:=len(data.entries)-1;i>=0;i-=1 {
        entry:=&data.entries[i]
        used:=false
        for marker in terrains.values[:core.count(terrains)] {if marker.source==entry.id {used=true;break}}
        // A source a load waits for stays until its section joins.
        if used || slice.contains(named[:],entry.id) {continue}
        work_drop(data,entry.id)
        for j:=len(resident.sources)-1;j>=0;j-=1 {
            if resident.sources[j].id!=entry.id {continue}
            resident_source_free(resident,&resident.sources[j])
            unordered_remove(&resident.sources,j)
        }
        data.samples-=u32(source_cost(&entry.source))
        data_entry_free(entry)
        unordered_remove(&data.entries,i)
    }
    // Section changes fence prediction. Until then a replay may need a file whose
    // last owner went away. A replaced stamp cannot be requested by content_file.
    fenced:=!time.playing || frame.fence.reason==.Section && frame.fence.oldest==time.tick
    if !time.resimulating && (fenced || registry_changed) {
        for i:=len(resident.loads)-1;i>=0;i-=1 {
            load:=resident.loads[i]
            if !host.content_available(app,&load.ticket) {continue}
            if terrain_stamp(app.assets,load.id)==load.stamp {
                if !fenced || source_owner(terrains,load.id)!=core.NONE {continue}
                if slice.contains(named[:],load.id) {continue}
            }
            data_load_free(load)
            unordered_remove(&resident.loads,i)
        }
    }
    // What the owners wrote as they showed is not a change for the next call.
    if !time.playing {_=shown_touched(terrains,&c,&resident.shown)}
    zone=host.profile_part(app,"terrain ground")
    if time.playing {
        if resident.cover_changed || ground.marks!=resident.marks {
            resident.cover_changed=!coverage_keep(ground,resident,terrains)
            if resident.cover_changed {core.report(problems,core.NONE,"terrain.memory","out of memory keeping collision coverage")}
        }
        coverage_collect(resident)
    }
    ground_update(ground,resident,data,terrains,worlds,focus,queries)
    base.profile_end(zone)
    zone=host.profile_part(app,"terrain commit")
    if !time.playing {host.assets_commit(app.assets)}
    base.profile_end(zone)
}

// The terrain e that shows the source of entry; made the first time, with room
// for what it shows and for its nodes in the order of the budget.
@(private)
resident_owner :: proc(resident:^Terrain_Resident,e:core.Entity,entry:^Data_Source,problems:^core.Problems) -> ^Resident_Owner {
    for &owner in resident.owners {if owner.entity==e && owner.source==entry.id {return &owner}}
    allocator:=resident.assets.allocator
    count:=quad_total(&entry.quad)
    owner:=Resident_Owner{entity=e,source=entry.id,quad=entry.quad,kind=entry.source.kind,full=true}
    owner.changed=make([dynamic]u32,allocator)
    owner.visit,owner.kept=make([dynamic]u32,allocator),make([dynamic]u32,allocator)
    reserved:=reserve(&resident.places,len(resident.owners)+1)==nil
    if !slots_init(&owner.nodes,count,allocator) || !reserved || append(&resident.owners,owner)!=1 {
        resident_owner_free(&owner)
        source_memory(problems,e,resident.assets,entry.id)
        return nil
    }
    resident.cut=true
    resident.marks+=1
    return &resident.owners[len(resident.owners)-1]
}


@(private)
schedule_pieces :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,app:^host.App,phase:core.Phase,settings:Terrain_Settings,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    stream:=settings.resident_distance>0
    // A call that waits builds in it what is wanted where nothing shows.
    for round:=0;;round+=1 {
        urgent:=data.phase.urgent
        zone:=host.profile_part(app,"terrain schedule")
        data_pending_spread(data,resident)
        resident.stats.pending={}
        terrain_schedule(data,resident,phase,stream,problems,terrains)
        base.profile_end(zone)
        took:=false
        zone={}
        for slot in data.work {
            if !resident.wait {break}
            if slot.kind==.None {continue}
            // A build that became urgent while it ran is taken now too.
            if !slot.urgent {
                source:=slot.kind==.Build && slot.epoch==data.epoch?resident_source_find(resident,slot.id,slot.owner):nil
                if source==nil || slot.index>=source.chunks.count {continue}
                if chunk:=slot_at(&source.chunks,slot.index);chunk==nil || !chunk.urgent {continue}
            }
            if !took {zone=host.profile_part(app,"terrain urgent")}
            work_await(data,data.jobs,&slot.counter)
            if slot.kind==.Build {data.phase.urgent+=1}
            work_take(c,data,resident,slot,physics,problems,terrains)
            took=true
        }
        resident_cut(resident,data)
        base.profile_end(zone)
        // Each round may open one more node over a chunk near a viewer (owner_cut).
        if !took {break}
        if data.phase.urgent!=urgent {data.phase.rounds+=1}
        if round>QUAD_DEPTH_MAX {break}
    }
    // What is blocked does not come, nor what is built and waits for it alone.
    left:=resident.stats.pending
    if coming:=left.working+left.pages+left.slots+left.turn;coming>0 {app.building+=int(coming+left.staged)}
}

// Serialize at the requesting tick. Only the original run writes those bytes.
Terrain_Write :: struct {request:Save_Request,id:base.Asset_Id,bytes:[]u8}

@(step="frame",loops="game")
terrain_flush :: proc(resident:^Terrain_Resident,assets:^host.Assets,problems:^core.Problems) {
    if resident==nil || assets==nil {return}
    for &write in resident.writes {
        path:=base.text_get(write.request.path[:])
        if path=="" {path,_=terrain_file(assets,write.id)}
        if _,error:=serial.file_write_changed(path,write.bytes);error!=.None {
            core.report(problems,write.request.owner,"terrain.save","could not write terrain to %s: %v",path,error)
        }
        delete(write.bytes,resident.writes.allocator)
    }
    clear(&resident.writes)
}
