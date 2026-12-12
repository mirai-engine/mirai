package terrain

import "core:math"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"
import "mirai:std/base"

// What a Heightfield collides with is apart from what it shows. Each node its
// terrain wants as a piece and that takes a collider (Owner_Node.cut and
// collide: they cover the terrain once) has an entity of its own with a
// Collider and the heights a Collider_Field names. A node above the chunks
// takes the coarse grid over its region, read in the call, so that a node
// that opens or closes leaves no hole and nothing collides twice. A chunk
// takes every sample (chunk_ground_build), which costs the reading of its
// samples and no triangle, and the coarse grid until they come.
//
// When a chunk takes its samples is chosen in each fixed call from what the
// World holds, never from when a job ended: those within GROUND_REACH of a
// body that moves, a character or a simulation source, and those that had
// them and changed (an edit), in that call, which waits for the jobs that
// read them; and of the rest the first in the order of its index, one every
// GROUND_TURN ticks (Time.tick), read ahead with the GROUND_AHEAD first, so
// that the tick of its turn finds it read. Out of Play nothing simulates:
// there the first of the rest is taken once it was read, and no call waits. Terrain_Collider says which heights each
// entity took: a World that is copied or goes back in time collides with the
// same again (grounds_recover), whatever its resident shows.

// Fixed ticks between two chunks that take every sample in their turn: time
// for the jobs that read the next, so that its tick does not wait for them.
GROUND_TURN :: 4
// Chunks whose reading runs ahead of their turn.
GROUND_AHEAD :: 2

// What the terrains collide with, chosen again: once in each fixed call,
// after what each wants and shows (resident_cut).
@(private)
grounds_update :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,worlds:^core.Table(core.World_Transform,.Read),time:core.Time,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    pass:=resident.pass
    // What this call writes is its own.
    defer {
        core.touched(c.grounds,&resident.grounds_seen[0])
        core.touched(c.fields,&resident.grounds_seen[1])
    }
    // What no longer collides gives its slot of Physics_Settings back before anything takes one.
    for &owner in resident.owners {
        source:=resident_source_find(resident,owner.source,owner.entity)
        if source==nil || len(source.grounds)!=len(owner.nodes) {continue}
        for at in owner.visit {if node:=owner.nodes[at];!node.cut || !node.collide {ground_remove(c,resident,source,int(at))}}
    }
    for &owner in resident.owners {
        entry:=data_find(data,owner.source)
        source:=entry!=nil?resident_source_find(resident,owner.source,owner.entity):nil
        if source==nil || entry.source.kind!=.Heightfield || len(source.grounds)!=len(owner.nodes) || len(source.chunks)!=len(owner.nodes) {continue}
        s,q:=&entry.source,&owner.quad
        chunks:=q.first[1]
        grounds_near(resident,s,q,source,worlds,owner.entity,pass)
        coarse:=coarse_ready(s)
        edges:[4]Edge_Read
        edged:=false
        ahead:=0
        for at in owner.visit {
            i:=int(at)
            node:=&owner.nodes[i]
            ground:=&source.grounds[i]
            if !node.cut || !node.collide {continue}
            version,join:=data_edits(entry,i),ground.wanted
            stale:=ground.mesh=={} || ground.revision!=version || ground.join!=join
            if i>=chunks {
                if stale && coarse {ground_coarse(c,data,resident,&owner,entry,source,i,physics,problems)}
                continue
            }
            if ground.exact && !stale {continue}
            slot:=ground_working(data,owner.entity,source.id,i)
            // Read before its chunk changed.
            if slot!=nil && (slot.version!=version || slot.key.join!=join) {
                ground_let_go(data,resident,slot)
                slot=nil
            }
            // In this call: under a body, and what had every sample and changed.
            now:=node.ground<=GROUND_REACH || ground.near==pass || ground.exact
            if !now {
                ahead+=1
                // The first of the rest: in Play in the tick of its turn, read or not; out of it, where
                // nothing simulates, once it was read.
                if ahead==1 {now=time.playing?time.tick%GROUND_TURN==0:slot!=nil && !jobs.pending(&slot.counter)}
            }
            if !now {
                // Until every sample comes, the coarse grid: where nothing collided, or what did changed.
                if stale && coarse {ground_coarse(c,data,resident,&owner,entry,source,i,physics,problems)}
                if ahead>GROUND_AHEAD {continue}
                // Read ahead, once its pages are in memory: jobs read them meanwhile.
                if slot==nil && ground_slot(data)!=nil {
                    if !edged {edges,edged=owner_edges(resident,data,&owner),true}
                    slot=ground_start(c,data,resident,entry,source,i,false,phase,edges,physics,problems,terrains)
                }
                if slot!=nil {slot.asked=pass}
                continue
            }
            if slot==nil {
                if !edged {edges,edged=owner_edges(resident,data,&owner),true}
                slot=ground_start(c,data,resident,entry,source,i,true,phase,edges,physics,problems,terrains)
            }
            if slot!=nil {
                slot.due,slot.asked=pass,pass
            } else if stale && coarse {
                ground_coarse(c,data,resident,&owner,entry,source,i,physics,problems)
            }
        }
    }
    grounds_take(c,data,resident,physics,problems)
}

// Marks the chunks of a Heightfield within GROUND_REACH of a body that moves
// or a character (Terrain_Resident.bodies): only those around each body are
// looked at.
@(private)
grounds_near :: proc(resident:^Terrain_Resident,s:^Source,q:^Quad,source:^Resident_Source,worlds:^core.Table(core.World_Transform,.Read),owner:core.Entity,pass:u32) {
    if len(resident.bodies)==0 {return}
    near:=bodies_near(s,worlds,owner)
    if !near.ok {return}
    n:=chunk_counts(s)
    origin:=source_origin(s)
    reach:=GROUND_REACH*near.width
    for body in resident.bodies {
        local:=(near.inverse*[4]f32{body.x,body.y,body.z,1}).xyz
        // Not a number, or out of the terrain: no chunk.
        if !(abs(local.x-origin.x)<f32(n.x+2)*near.width && abs(local.z-origin.z)<f32(n.z+2)*near.width) {continue}
        from:=[2]int{int(math.floor((local.x-origin.x-reach)/near.width)),int(math.floor((local.z-origin.z-reach)/near.width))}
        to:=[2]int{int(math.floor((local.x-origin.x+reach)/near.width)),int(math.floor((local.z-origin.z+reach)/near.width))}
        for z in max(from.y,0)..=min(to.y,n.z-1) {
            for x in max(from.x,0)..=min(to.x,n.x-1) {
                i:=chunk_index(s,{i32(x),0,i32(z)})
                if i<0 || i>=len(source.grounds) {continue}
                low,high:=node_box(s,q,s.coarse.ranges,i)
                if scene.box_distance(low,high,local)<=reach {source.grounds[i].near=pass}
            }
        }
    }
}

// The job that reads the ground of chunk i of an owner, if one does.
@(private)
ground_working :: proc "contextless" (data:^Terrain_Data,owner:core.Entity,id:base.Asset_Id,i:int) -> ^Work_Slot {
    for slot in data.work {if slot.kind==.Ground && slot.epoch==data.epoch && slot.owner==owner && slot.id==id && slot.index==i {return slot}}
    return nil
}

// Lets go of what a job read of the ground, once it ended.
@(private)
ground_let_go :: proc(data:^Terrain_Data,resident:^Terrain_Resident,slot:^Work_Slot) {
    work_await(data,data.jobs,&slot.counter)
    if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
    resident.stats.stale+=1
    work_release(slot)
}

// Asks a job for every sample of chunk i. now: its pages are read in this
// call when they are not in memory; else jobs start reading them, and it is
// asked for again. Without a free slot those this call takes are taken
// first, and then one that reads ahead is let go. nil without its pages.
@(private)
ground_start :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,source:^Resident_Source,i:int,now:bool,phase:core.Phase,edges:[4]Edge_Read,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> ^Work_Slot {
    s:=&entry.source
    if low,high,paged:=chunk_pages_region(s,i);paged && !source_region_held(s,low,high) {
        if !now {
            pages_start(data,entry,low,high,phase,problems,source_owner(terrains,entry.id),resident.assets,ahead=true)
            return nil
        }
        if ready,_:=pages_ready(data,resident,entry,low,high,true,phase,problems,terrains);!ready {return nil}
    }
    slot:=ground_slot(data)
    if slot==nil {
        grounds_take(c,data,resident,physics,problems)
        slot=ground_slot(data)
    }
    if slot==nil {
        for other in data.work {
            if other.kind!=.Ground || other.due==resident.pass {continue}
            ground_let_go(data,resident,other)
            slot=other
            break
        }
    }
    if slot==nil {return nil}
    work_ground(data,slot,entry,source.owner,i,source.grounds[i].wanted,phase,&source.join,edges)
    return slot
}

// Takes the ground this call asked for, waiting for the jobs that read it:
// every sample of its chunk goes to its collider. One no call asks for any
// more is let go once it ended.
@(private)
grounds_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,physics:phys.Physics_Settings,problems:^core.Problems) {
    pass:=resident.pass
    for slot in data.work {
        if slot.kind!=.Ground {continue}
        if slot.epoch==data.epoch && slot.due!=pass {
            if slot.asked!=pass && !jobs.pending(&slot.counter) {ground_let_go(data,resident,slot)}
            continue
        }
        work_await(data,data.jobs,&slot.counter)
        defer work_release(slot)
        if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
        entry:=data_find(data,slot.id)
        if slot.epoch!=data.epoch || entry==nil || &entry.source!=slot.source {resident.stats.stale+=1;continue}
        source:=resident_source_find(resident,slot.id,slot.owner)
        owner:=resident_owner_find(resident,slot.owner,slot.id)
        if source==nil || owner==nil || slot.index>=len(source.grounds) || slot.index>=len(owner.nodes) {continue}
        node:=&owner.nodes[slot.index]
        if !slot.ok || !node.cut || !node.collide || data_edits(entry,slot.index)!=slot.version || source.grounds[slot.index].wanted!=slot.key.join {
            if slot.ok {resident.stats.stale+=1}
            continue
        }
        if ground_set(c,data,resident,owner,entry,source,slot.index,chunk_ground_field(&slot.mesh),slot.mesh.origin,true,physics,problems) && data.phase!=nil {data.phase.exact+=1}
    }
}

// The coarse grid over the region of node i as what it collides with, read
// here: about a sample every COARSE of the source, without the cells the far
// pieces leave out: where a cell of the coarse grid is at least half holes,
// and those a Volume that joins it takes.
@(private)
ground_coarse :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,i:int,physics:phys.Physics_Settings,problems:^core.Problems) {
    s,q:=&entry.source,&owner.quad
    low,high:=quad_region(s,q,i)
    if high.x<=low.x || high.y<=low.y {return}
    columns,rows:=(high.x-low.x+COARSE-1)/COARSE+1,(high.y-low.y+COARSE-1)/COARSE+1
    heights:=&resident.ground_heights
    if heights.allocator.procedure==nil {heights^=make([dynamic]f32,resident.assets.allocator)}
    if resize(heights,columns*rows)!=nil {return}
    step:=[2]f32{f32(high.x-low.x)/f32(columns-1),f32(high.y-low.y)/f32(rows-1)}
    for row in 0..<rows {
        for column in 0..<columns {heights[row*columns+column]=coarse_height_between(s,f32(low.x)+f32(column)*step.x,f32(low.y)+f32(row)*step.y)}
    }
    holes:=&resident.ground_holes
    clear(holes)
    cuts:=source.join.cuts[:]
    if holed:=!grid_none(&s.coarse.holes);holed || len(cuts)>0 {
        if holes.allocator.procedure==nil {holes^=make([dynamic]u8,resident.assets.allocator)}
        if resize(holes,(columns-1)*(rows-1))!=nil {return}
        size:=s.coarse.holes.size
        for row in 0..<rows-1 {
            for column in 0..<columns-1 {
                x,z:=int(f32(low.x)+(f32(column)+0.5)*step.x),int(f32(low.y)+(f32(row)+0.5)*step.y)
                out:=holed && grid_get(&s.coarse.holes,min(x/COARSE,size.x-1),min(z/COARSE,size.z-1))>=128
                for cut in cuts {out||=x>=cut.low.x && x<cut.high.x && z>=cut.low.y && z<cut.high.y}
                holes[row*(columns-1)+column]=u8(out)
            }
        }
    }
    origin:=chunk_origin(s,quad_place(s,q,i))
    field:=host.Assets_Heightfield{heights=heights[:],columns=columns,rows=rows,cell={step.x*s.cell,1,step.y*s.cell},holes=holes[:]}
    if ground_set(c,data,resident,owner,entry,source,i,field,origin,false,physics,problems) && data.phase!=nil {data.phase.coarse+=1}
}

// Gives node i the heights it collides with from here on, in an asset of
// their own, and its entity the first time: a child of its terrain at
// origin, with the collider Physics_Settings has a slot for. False without
// room in the assets or without that slot: nothing collides there, and the
// terrain says so.
@(private)
ground_set :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,i:int,field:host.Assets_Heightfield,origin:[3]f32,exact:bool,physics:phys.Physics_Settings,problems:^core.Problems) -> bool {
    ground:=&source.grounds[i]
    e:=ground.entity
    if !ground_entity_matches(c,e,owner.entity,i) {
        if !room_take(resident,c,physics,.Heightfield,1) {
            resident.room.starved=true
            resident.stats.starved+=1
            starved_report(problems,owner.entity,resident.assets,entry.id,quad_place(&entry.source,&owner.quad,i),.Heightfield,physics)
            ground_remove(c,resident,source,i)
            return false
        }
        e=core.NONE
    }
    mesh,made:=host.assets_heightfield_generate(resident.assets,field,"terrain ground")
    if !made {
        if e==core.NONE {room_give(resident,.Heightfield)}
        source_memory(problems,owner.entity,resident.assets,entry.id)
        ground_remove(c,resident,source,i)
        return false
    }
    resident_mesh_release(resident,ground.mesh)
    if e==core.NONE {
        place:=core.TRANSFORM_IDENTITY
        place.position=origin
        e=core.commands_create(c.commands)
        core.commands_add(c.commands,e,place)
        core.commands_add(c.commands,e,core.Parent{entity=owner.entity})
        collider:=phys.COLLIDER_DEFAULT
        collider.kind=.Heightfield
        core.add(c.colliders,e,collider)
        if data.phase!=nil {data.phase.colliders+=1}
        resident.marks+=1
    }
    core.add(c.grounds,e,Terrain_Collider{owner.entity,u32(i),data_edits(entry,i),exact})
    // The physics makes its shape again from the heights it names now.
    core.add(c.fields,e,phys.Collider_Field{mesh=mesh})
    ground.entity,ground.mesh,ground.exact=e,mesh,exact
    ground.revision,ground.join=data_edits(entry,i),ground.wanted
    return true
}

// Whether e is still the entity that collides for node i of owner: not one
// that someone else changed, or of another World.
@(private)
ground_entity_matches :: proc(c:^Chunk_Tables,e,owner:core.Entity,i:int) -> bool {
    if e==core.NONE || !core.alive(c.commands.entities,e) || core.has(c.ids,e) {return false}
    ground,has:=core.get(c.grounds,e)
    return has && ground.owner==owner && int(ground.node)==i && core.has(c.colliders,e) && core.has(c.fields,e)
}

// Node i collides with nothing from here on: its entity goes and its heights
// are let go.
@(private)
ground_remove :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,source:^Resident_Source,i:int) {
    ground:=&source.grounds[i]
    if ground.entity==core.NONE && ground.mesh=={} {return}
    if ground_entity_matches(c,ground.entity,source.owner,i) {
        room_give(resident,.Heightfield)
        core.destroy(c.commands.entities,ground.entity)
        resident.marks+=1
    }
    resident_mesh_release(resident,ground.mesh)
    ground^={near=ground.near,wanted=ground.wanted}
}

// What the World holds is what collides: the resident takes the entities of
// its terrains as they are, with the heights each says it took. One whose
// heights it does not hold (a World copied without what built it, or that
// went back in time) reads them again in this call, the same ones; what it
// held for an entity that is not there is let go, and an entity of a terrain
// that is gone, or that someone else changed, goes.
@(private)
grounds_recover :: proc(c:^Chunk_Tables,resident:^Terrain_Resident) {
    if !(resident.grounds_full | core.touched(c.grounds,&resident.grounds_seen[0]) | core.touched(c.fields,&resident.grounds_seen[1])) {return}
    resident.grounds_full=false
    entities:=c.commands.entities
    for value,row in c.grounds.values[:core.count(c.grounds)] {
        e:=c.grounds.entities[row]
        if !core.alive(entities,e) {continue}
        i:=int(value.node)
        source:^Resident_Source
        for &candidate in resident.sources {if candidate.owner==value.owner {source=&candidate;break}}
        if source==nil || i>=len(source.grounds) || !ground_entity_matches(c,e,value.owner,i) {
            core.destroy(entities,e)
            continue
        }
        ground:=&source.grounds[i]
        field,_:=core.get(c.fields,e)
        if ground.entity==e && ground.mesh!={} && ground.mesh==field.mesh && ground.exact==value.exact && ground.revision==value.revision {continue}
        // Two for one node: the one it holds stays.
        if ground.entity!=e && ground_entity_matches(c,ground.entity,value.owner,i) {
            core.destroy(entities,e)
            continue
        }
        resident_mesh_release(resident,ground.mesh)
        ground^={entity=e,exact=value.exact,revision=value.revision,wanted=ground.wanted}
    }
    for &source in resident.sources {
        for &ground,i in source.grounds {
            if ground.entity==core.NONE || ground_entity_matches(c,ground.entity,source.owner,i) {continue}
            resident_mesh_release(resident,ground.mesh)
            ground={wanted=ground.wanted}
        }
    }
}

// Whether chunk i of a Heightfield collides: by itself, or within a node above it.
@(private)
ground_covers :: proc "contextless" (source:^Resident_Source,q:^Quad,i:int) -> bool {
    for at:=i;at>=0 && at<len(source.grounds);at=quad_parent(q,at) {
        if source.grounds[at].entity!=core.NONE {return true}
    }
    return false
}
