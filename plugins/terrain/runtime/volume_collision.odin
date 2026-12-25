package terrain

import "core:math"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import phys "plugins:physics/runtime"

// What a Volume collides with is apart from what it shows, as for a
// Heightfield (collision.odin), and chosen from the World alone: where its
// simulation sources and its bodies are, the rows that collide already and
// the tick. No view, no streaming source, no frame and no job decides it.
//
// The nodes that collide cover the Volume once, each with an entity of its
// own, a Mesh collider and the triangles a Collider_Field names: those of
// its surface as the piece that shows there extracts them
// (volume_ground_build), a chunk every sample and a node above them at its
// level, built by a job with their tree, which the physics takes ready
// (phys.collider_tree_give). A region without surface has no entity.
//
// What the simulation wants as chunks is chosen as for a Heightfield: every
// chunk of a Volume that does not stream; of one that does, the chunks
// within the reach of a simulation source or within GROUND_REACH of a body,
// and over the rest the nodes of its tree that hold none of them. With
// Terrain_Settings.collision_distance, of those only what a simulation
// source has within it, and what a body stands on. A Volume has no coarse
// grid to stand in at once, so what collides goes there by moves that each
// leave it covered once (Volume_Move): a node gives way to its children
// when all of them are built, and nodes to the one over them when it is.
//
// When a move is made is chosen in each fixed call too. In that call, which
// waits for its jobs: where nothing collides, the coarsest node that holds
// no chunk the simulation stands on; a node with a chunk within GROUND_REACH
// of a body or a simulation source under it, down to that chunk; and what
// collides and changed (an edit). Of the rest of every Volume the nearest to
// a simulation source, one every GROUND_TURN ticks, built ahead with the
// GROUND_AHEAD after it so that the tick of its turn finds it built. A Volume
// of a section that is loaded and off (Resident_Owner.held) fills in turns
// too, before any other move: once the section is on, that call waits only
// for what is still missing. What is built ahead stays with its job, out of
// the World, until the call that needs it: which jobs ended decides nothing.
// A move that finds no slot of Physics_Settings leaves what collides there, and its
// terrain says so under the simulation. Out of Play nothing simulates: no
// call waits, and each move is made once it was built.

// Jobs of Volumes that build ahead of the call that takes them, at a time:
// the other slots kept for the ground stay for what a call waits for.
VOLUME_AHEAD_JOBS :: GROUND_SLOTS/2
#assert(VOLUME_AHEAD_JOBS+1+GROUND_AHEAD < GROUND_SLOTS) // A due job of either kind can start.

@(private)
Volume_Move_Kind :: enum u8 {
    Rebuild, // a node that collides and changed: its triangles again
    Fill,    // a node where nothing collides
    Split,   // a node that collides with chunks the simulation keeps under it: its children in its place
    Merge,   // a node the simulation keeps whole with nodes that collide under it: it in their place
}

@(private)
Volume_Move :: struct {
    kind:Volume_Move_Kind,
    now:bool,  // in this call, which waits for its jobs; else in its turn
    owner,node:u32,
    far:f32,   // m from the nearest simulation source: the order of the turns, after what fills
}

// What a target of a move is, as a call asks for it.
@(private)
Volume_Ready :: enum u8 {
    Ready,   // built as its samples are now, or empty
    Working, // a job builds it
    Waits,   // for a slot, or for its pages
    Blocked, // its pages do not fit: not in this call
}

// What the moves of a call are made with.
@(private)
Volume_Call :: struct {
    c:^Chunk_Tables,
    data:^Terrain_Data,
    resident:^Terrain_Resident,
    meshes:^phys.Collider_Meshes,
    worlds:^core.Table(core.World_Transform,.Read),
    sources:[]scene.Source,
    settings:Terrain_Settings,
    phase:core.Phase,
    physics:phys.Physics_Settings,
    problems:^core.Problems,
    playing:bool,
    at:Ground_At,
}

// A key of what node i of a Volume reads past its samples: the ground it
// joins, in the band of its sides, or the Volumes beside it, by their edits.
@(private)
volume_ground_key :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,s:^Source,source:^Resident_Source,q:^Quad,i:int) -> u64 {
    if source.join.ground=={} {
        low,high:=quad_region3(s,q,i)
        return edge_key(resident,data,owner,s,low,high,true)
    }
    return i>=q.first[1] || join_band_chunk(s,i,0)?source.join.hash:0
}

// Whether node i is known to hold no triangle as its samples are now.
@(private)
volume_empty :: #force_inline proc "contextless" (ground:^Ground_Piece,entry:^Data_Source,i:int) -> bool {
    return ground.empty && ground.revision==data_edits(entry,i) && ground.join==ground.wanted
}

// Whether what node i holds was built as its samples are now.
@(private)
volume_fresh :: #force_inline proc "contextless" (ground:^Ground_Piece,entry:^Data_Source,i:int) -> bool {
    return (ground.empty || ground.mesh!={}) && ground.revision==data_edits(entry,i) && ground.join==ground.wanted
}

// Whether node i may collide by Terrain_Settings.collision_distance: a chunk
// by its mark, a node above them by its own box.
@(private)
volume_within :: proc "contextless" (place:^Ground_Place,s:^Source,q:^Quad,ground:^Ground_Piece,i:int,pass:u32) -> bool {
    if !(place.distance>0) || ground.seen==pass && .Within in ground.marks {return true}
    if i<q.first[1] {return false}
    low,high:=node_box(s,q,s.coarse.ranges,i)
    d:=ground_distance(place,low,high)
    return d<=place.distance || ground.entity!=core.NONE && d<=place.distance*LOD_HYSTERESIS
}

// Whether a node of a Volume may collide in this call: a simulation source or
// a body reaches its box. A world has more Volumes than the simulation reaches.
@(private)
volume_reached :: proc(resident:^Terrain_Resident,place:^Ground_Place,s:^Source,near:f32) -> bool {
    if !(place.distance>0) {return true}
    low,high:=source_box(s,{},s.field.size-1)
    if ground_distance(place,low,high)<=max(near,place.distance*LOD_HYSTERESIS) {return true}
    for bodies in ([2][][3]f32{resident.bodies[:],resident.resting[:]}) {
        for body in bodies {if scene.box_distance(low,high,(place.inverse*[4]f32{body.x,body.y,body.z,1}).xyz)<=near {return true}}
    }
    return false
}

// Chooses what a Volume collides with in this call: marks the nodes that go
// on colliding (Member) and adds to Terrain_Resident.moves what takes it to
// what the simulation wants. Around each simulation source and each body
// only the chunks it reaches are looked at.
@(private)
volume_cover :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,o:u32,entry:^Data_Source,source:^Resident_Source,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,pass:u32) {
    s,q:=&entry.source,&owner.quad
    place:=ground_place(s,worlds,owner.entity,sources,settings)
    if !place.ok {return}
    chunks:=q.first[1]
    grounds:=source.grounds
    n:=chunk_counts(s)
    origin:=source_origin(s)
    near:=GROUND_REACH*place.width
    if !source.collides && !volume_reached(resident,&place,s,near) {return}
    source.collides=true
    // What a point of the simulation reaches: a body only the ground about it.
    mark :: proc(s:^Source,q:^Quad,grounds:[]Ground_Piece,place:^Ground_Place,n:[3]int,origin:[3]f32,p:[3]f32,near,reach:f32,point:Ground_Point,pass:u32) {
        far:=near
        if point==.Source {far=max(far,place.stream?scene.RESIDENT_KEEP*reach:0,place.distance*LOD_HYSTERESIS)}
        low:=(p-origin-far)/place.width
        high:=(p-origin+far)/place.width
        // Not a number, or out of the terrain: no chunk.
        for axis in 0..<3 {if !(low[axis]<f32(n[axis]) && high[axis]>=0) {return}}
        first,last:[3]int
        for axis in 0..<3 {first[axis],last[axis]=int(max(math.floor(low[axis]),0)),int(min(math.floor(high[axis]),f32(n[axis]-1)))}
        for z in first.z..=last.z {for y in first.y..=last.y {for x in first.x..=last.x {
            i:=chunk_index(s,{i32(x),i32(y),i32(z)})
            if i<0 || i>=len(grounds) {continue}
            ground:=&grounds[i]
            a,b:=node_box(s,q,s.coarse.ranges,i)
            d:=scene.box_distance(a,b,p)
            was:=ground.entity!=core.NONE
            marks:=ground_marks(ground,pass)
            found:bit_set[Cover_Mark;u8]
            if d<=near {found+=point==.Resting?{.Chunk,.Within}:{.Near,.Chunk,.Within}}
            if point==.Source {
                if place.stream && scene.resident(d/reach,was) {found+={.Chunk}}
                if d<=place.distance || was && d<=place.distance*LOD_HYSTERESIS {found+={.Within}}
            }
            fresh:=found-marks^
            marks^+=found
            // The nodes above it open, and know of what is near under them.
            above:bit_set[Cover_Mark;u8]
            if .Near in fresh {above+={.Near,.Open}}
            if .Chunk in fresh {above+={.Open}}
            if above=={} {continue}
            for up:=quad_parent(q,i);up>=0;up=quad_parent(q,up) {
                over:=ground_marks(&grounds[up],pass)
                if above<=over^ {break}
                over^+=above
            }
        }}}
    }
    for body in resident.bodies {
        mark(s,q,grounds,&place,n,origin,(place.inverse*[4]f32{body.x,body.y,body.z,1}).xyz,near,0,.Body,pass)
    }
    for body in resident.resting {
        mark(s,q,grounds,&place,n,origin,(place.inverse*[4]f32{body.x,body.y,body.z,1}).xyz,near,0,.Resting,pass)
    }
    for point,k in place.near.points[:place.near.count] {mark(s,q,grounds,&place,n,origin,point,near,place.near.reaches[k],.Source,pass)}
    // The nodes with something that collides under them.
    for &ground,i in grounds {
        if ground.entity==core.NONE {continue}
        for up:=quad_parent(q,i);up>=0;up=quad_parent(q,up) {
            over:=ground_marks(&grounds[up],pass)
            if .Under in over^ {break}
            over^+={.Under}
        }
    }
    moves:=&resident.moves
    merges:=false
    stack:=&resident.stack
    clear(stack)
    for i in q.first[q.depth]..<quad_total(q) {append(stack,u32(i))}
    for len(stack)>0 {
        i:=int(pop(stack))
        ground:=&grounds[i]
        marks:=ground_marks(ground,pass)
        ground.wanted=volume_ground_key(resident,data,owner,s,source,q,i)
        // A node with chunks the simulation keeps under it.
        open:=i>=chunks && (!place.stream || .Open in marks^)
        within:=volume_within(&place,s,q,ground,i,pass)
        far:=f32(0)
        if within && (open || .Under in marks^ || owner.held) {
            low,high:=node_box(s,q,s.coarse.ranges,i)
            far=ground_distance(&place,low,high)*place.scale
        }
        if ground.entity!=core.NONE {
            // Past the distance it goes (grounds_update), with what is under it.
            if !within {continue}
            marks^+={.Member}
            if !volume_fresh(ground,entry,i) || ground.empty {append(moves,Volume_Move{.Rebuild,true,o,u32(i),0})}
            if open {append(moves,Volume_Move{.Split,.Near in marks^,o,u32(i),far})}
            continue
        }
        if open && (marks^&{.Under,.Near}!={} || volume_empty(ground,entry,i)) {
            for child in quad_children(q,i) {if child>=0 {append(stack,u32(child))}}
            continue
        }
        if !within {continue}
        if !open && .Under in marks^ {
            marks^+={.Merge}
            merges=true
            append(moves,Volume_Move{.Merge,false,o,u32(i),far})
            continue
        }
        // Nothing collides here nor under it: this node, the coarsest, in this call.
        if !volume_empty(ground,entry,i) {append(moves,Volume_Move{.Fill,!owner.held || .Near in marks^,o,u32(i),far})}
    }
    if !merges {return}
    // What collides under a node that takes its place stays until it does.
    for &ground,i in grounds {
        if ground.entity==core.NONE || ground_member(&ground,pass) {continue}
        for up:=quad_parent(q,i);up>=0;up=quad_parent(q,up) {
            if over:=&grounds[up];over.seen==pass && .Merge in over.marks {
                ground_marks(&ground,pass)^+={.Member}
                break
            }
        }
    }
}

// Makes the moves the cover of the Volumes asked for in this call
// (volume_cover), once what no longer collides is gone: those of this call,
// then the nearest of the rest in its turn, and builds ahead those after it.
@(private)
volumes_update :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,time:core.Time,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    v:=Volume_Call{c=c,data=data,resident=resident,meshes=meshes,worlds=worlds,sources=sources,settings=settings,phase=phase,physics=physics,problems=problems,playing=time.playing}
    moves:=resident.moves[:]
    // Where nothing collides and under the simulation first: what changed and still collides after them.
    for rebuilds in ([2]bool{false,true}) {
        volumes_prepare(&v,moves,true,rebuilds,time.playing,terrains)
        for move in moves {
            if move.now && (move.kind==.Rebuild)==rebuilds && volume_ready(&v,move) {volume_apply(&v,move)}
        }
    }
    // Of the rest the nearest: in Play in the tick of its turn, built or not; out of it once it was built.
    ahead:[1+GROUND_AHEAD]Volume_Move
    waiting:=0
    for move in moves {
        if move.now {continue}
        waits:=move
        for k in 0..<len(ahead) {
            if k>=waiting {ahead[k]=waits;waiting+=1;break}
            if volume_move_before(waits,ahead[k]) {waits,ahead[k]=ahead[k],waits}
        }
    }
    for k in 0..<waiting {
        turn:=k==0 && time.playing && time.tick%GROUND_TURN==0
        volumes_prepare(&v,ahead[k:k+1],false,false,turn,terrains)
        if (turn || !time.playing) && volume_ready(&v,ahead[k]) {volume_apply(&v,ahead[k])}
    }
    volumes_sweep(&v)
}

@(private)
volume_move_before :: proc "contextless" (a,b:Volume_Move) -> bool {
    if (a.kind==.Fill)!=(b.kind==.Fill) {return a.kind==.Fill}
    if a.far!=b.far {return a.far<b.far}
    if a.owner!=b.owner {return a.owner<b.owner}
    return a.node<b.node
}

// Whether a move still has something to do: a move before it in the call may have done it.
@(private)
volume_move_live :: proc(v:^Volume_Call,move:Volume_Move) -> bool {
    ground_at(&v.at,v.data,v.resident,v.worlds,v.sources,v.settings,move.owner)
    stands:=v.at.source.grounds[move.node].entity!=core.NONE
    return stands==(move.kind==.Rebuild || move.kind==.Split)
}

// The nodes a move builds, into Terrain_Resident.targets: itself, or of a
// node that gives way its children, down to the chunks the simulation stands
// on when it is made in this call.
@(private)
volume_targets :: proc(v:^Volume_Call,move:Volume_Move) {
    ground_at(&v.at,v.data,v.resident,v.worlds,v.sources,v.settings,move.owner)
    targets:=&v.resident.targets
    clear(targets)
    if move.kind!=.Split {append(targets,move.node);return}
    children :: proc(v:^Volume_Call,targets:^[dynamic]u32,i:int,deep:bool) {
        at:=&v.at
        s,q:=&at.entry.source,&at.owner.quad
        pass:=v.resident.pass
        for child in quad_children(q,i) {
            if child<0 {continue}
            ground:=&at.source.grounds[child]
            if !volume_within(&at.place,s,q,ground,child,pass) {continue}
            if deep && child>=q.first[1] && ground.seen==pass && .Near in ground.marks {children(v,targets,child,true);continue}
            append(targets,u32(child))
        }
    }
    children(v,targets,int(move.node),move.now)
}

// Asks for the targets of the moves of a kind: now those of this call, of
// which rebuilds says whether those that build again what collides, else
// those of the turn. wait: the call waits for their jobs, as many at a time
// as there are slots.
@(private)
volumes_prepare :: proc(v:^Volume_Call,moves:[]Volume_Move,now,rebuilds,wait:bool,terrains:^core.Table(Terrain,$A)) {
    for {
        waits:=false
        for move in moves {
            if move.now!=now || now && (move.kind==.Rebuild)!=rebuilds || !volume_move_live(v,move) {continue}
            volume_targets(v,move)
            for target in v.resident.targets {
                if volume_prepare(v,int(target),wait,move.now,terrains)==.Waits {waits=true}
            }
        }
        if !wait || volumes_take(v,terrains)==0 || !waits {return}
    }
}

// Whether every target of a move is built as its samples are now.
@(private)
volume_ready :: proc(v:^Volume_Call,move:Volume_Move) -> bool {
    if !volume_move_live(v,move) {return false}
    volume_targets(v,move)
    for target in v.resident.targets {
        if !volume_fresh(&v.at.source.grounds[target],v.at.entry,int(target)) {return false}
    }
    return true
}

// The job that builds node i of an owner as its samples are now, if one does.
@(private)
volume_working :: proc "contextless" (data:^Terrain_Data,owner:core.Entity,id:base.Asset_Id,i:int,version:u32,key:u64) -> ^Work_Slot {
    for slot in data.work {
        if slot.kind==.Solid && slot.epoch==data.epoch && slot.owner==owner && slot.id==id && slot.index==i && slot.version==version && slot.key.join==key {return slot}
    }
    return nil
}

// Asks for what node i of the terrain of v.at collides with, as its samples
// are now: a job builds it, once its pages are in memory (ground_pages).
// wait: this call takes it, so it finds a slot and its pages now; else it
// builds ahead, a few at a time. near: the simulation stands there.
@(private)
volume_prepare :: proc(v:^Volume_Call,i:int,wait,near:bool,terrains:^core.Table(Terrain,$A)) -> Volume_Ready {
    at:=&v.at
    s,q:=&at.entry.source,&at.owner.quad
    data:=v.data
    pass:=v.resident.pass
    ground:=&at.source.grounds[i]
    ground_marks(ground,pass)^+={.Reads}
    ground.wanted=volume_ground_key(v.resident,data,at.owner,s,at.source,q,i)
    edits:=data_edits(at.entry,i)
    if volume_fresh(ground,at.entry,i) {return .Ready}
    if ground.failed==pass {return .Blocked}
    if slot:=volume_working(data,at.owner.entity,at.source.id,i,edits,ground.wanted);slot!=nil {
        slot.asked=pass
        if v.playing || work_pending(slot) {
            if wait {slot.due=pass}
            return .Working
        }
        volume_take(v,slot,terrains)
        return volume_fresh(ground,at.entry,i)?.Ready:.Blocked
    }
    low,high:[3]int
    if i<q.first[1] {
        valid:bool
        if low,high,valid=chunk_pages_region(s,i);!valid {return .Blocked}
    } else {low,high=node_pages_region(s,q,i)}
    // No block of its own there: no surface, and nothing to build.
    if ground.wanted==0 && volume_region_sign(s,low,high,at.source.join.ground=={})!=0 {
        volume_set_empty(v.resident,ground,edits)
        return .Ready
    }
    slot:=ground_slot(data)
    scale:=[3]f32{1,1,1}
    if world,placed:=core.get(v.worlds,at.owner.entity);placed {scale=world.transform.scale}
    if !wait {
        // Without workers a job runs where it is asked for: in Play, in the call of its turn.
        // Completed jobs still own their slots until their result is taken.
        held:=0
        for other in data.work {if other.kind==.Solid {held+=1}}
        if slot==nil || held>=VOLUME_AHEAD_JOBS || v.playing && data.jobs==nil {return .Waits}
        if v.playing {
            // The band of a joined Volume and a side another goes on from read another source too: in its turn.
            if ground.wanted!=0 || source_region_cost(s,low,high)>int(data.settings.samples) || !work_solid(data,slot,at.entry,at.source.owner,i,0,false,scale,v.phase,nil,private=true,region={low,high}) {return .Waits}
            slot.asked=pass
            return .Working
        }
    }
    regions:[1+SIDES]Ground_Region
    regions[0]={at.entry,low,high}
    count:=1
    edges:[SIDES]Edge_Read
    if ground.wanted!=0 {edges=owner_edges(v.resident,data,at.owner)}
    for &edge,k in edges {
        from,to:=edge_region(s,&edge,k,low,high) or_continue
        regions[count]={data_find(data,edge.id),from,to}
        count+=1
        // They go once what is built from them is.
        side_leave(v.resident,at.owner.sides[k])
    }
    // A chunk in the band of a joined Volume reads the samples of the ground under it.
    if at.source.join.ground!={} && ground.wanted!=0 && i<q.first[1] {
        if joined:=data_find(data,at.source.join.ground);joined!=nil && source_paged(&joined.source) {
            g:=&joined.source
            offset:=at.source.join.offset
            regions[1]={joined,{clamp(offset.x+low.x,0,int(g.samples.x)-1),0,clamp(offset.y+low.z,0,int(g.samples.z)-1)},{clamp(offset.x+high.x,0,int(g.samples.x)-1),0,clamp(offset.y+high.z,0,int(g.samples.z)-1)}}
            count=2
        }
    }
    for region,k in regions[:count] {
        if !source_paged(&region.entry.source) || source_region_held(&region.entry.source,region.low,region.high) {continue}
        if !ground_pages(v.c,data,v.resident,region.entry,region.low,region.high,wait,near,v.phase,v.physics,v.problems,terrains,regions[:k+1]) {return wait?.Blocked:.Waits}
    }
    if slot==nil {slot=ground_slot(data)}
    // Those that build ahead leave some: this call takes what it asked for and goes on (VOLUME_AHEAD_JOBS).
    if slot==nil {return .Waits}
    work_solid(data,slot,at.entry,at.source.owner,i,ground.wanted,wait,scale,v.phase,&at.source.join,edges=edges)
    slot.asked=pass
    if wait {slot.due=pass}
    return .Working
}

// Node i holds no triangle as its samples are now.
@(private)
volume_set_empty :: proc(resident:^Terrain_Resident,ground:^Ground_Piece,edits:u32) {
    // What collides keeps its triangles until its entity goes (volume_apply).
    if ground.entity==core.NONE {
        resident_mesh_release(resident,ground.mesh)
        ground.mesh={}
    }
    resident.marks+=1
    ground.empty,ground.revision,ground.join,ground.failed=true,edits,ground.wanted,0
}

// Takes what the jobs this call waits for built, waiting for them, and lets
// go of those of data that is gone; how many slots it freed.
@(private)
volumes_take :: proc(v:^Volume_Call,terrains:^core.Table(Terrain,$A)) -> (taken:int) {
    for slot in v.data.work {
        if slot.kind!=.Solid || slot.epoch==v.data.epoch && slot.due!=v.resident.pass {continue}
        work_await(v.data,v.data.jobs,&slot.counter)
        volume_take(v,slot,terrains)
        taken+=1
    }
    return
}

// What a job built goes to the assets and its tree to the physics: node
// slot.index holds it from here on, until it collides with it (volume_stand)
// or no move asks for it (volumes_sweep). One whose samples changed
// meanwhile is let go.
@(private)
volume_take :: proc(v:^Volume_Call,slot:^Work_Slot,terrains:^core.Table(Terrain,$A)) {
    data,resident:=v.data,v.resident
    defer work_release(slot)
    if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
    entry:=data_find(data,slot.id)
    if slot.epoch!=data.epoch || entry==nil {resident.stats.stale+=1;return}
    source:=resident_source_find(resident,slot.id,slot.owner)
    if source==nil || slot.index>=len(source.grounds) {return}
    // The pages it was read from may go.
    source.leave=true
    ground:=&source.grounds[slot.index]
    if data_edits(entry,slot.index)!=slot.version || ground.wanted!=slot.key.join {resident.stats.stale+=1;return}
    // Not again in this call.
    ground.failed=resident.pass
    if !slot.ok {
        if slot.private {page_unread(v.problems,source_owner(terrains,entry.id),resident.assets,entry.id);return}
        source_memory(v.problems,source_owner(terrains,entry.id),resident.assets,entry.id)
        return
    }
    m:=&slot.mesh.geometry
    if len(m.indices)==0 {
        volume_set_empty(resident,ground,slot.version)
        return
    }
    normals:=len(m.normals)==len(m.positions)?m.normals[:]:nil
    mesh,made:=host.assets_collision_generate(resident.assets,{positions=m.positions[:],indices=m.indices[:],normals=normals},slot.mesh.disabled_edges[:],"terrain ground")
    if !made {
        source_memory(v.problems,source_owner(terrains,entry.id),resident.assets,entry.id)
        return
    }
    // Without it the physics builds the tree in the tick that names the mesh.
    phys.collider_tree_give(v.meshes,resident.assets,mesh,slot.scale,&slot.tree)
    resident_mesh_release(resident,ground.mesh)
    resident.cover_changed=true
    ground.mesh,ground.empty,ground.revision,ground.join,ground.failed=mesh,false,slot.version,slot.key.join,0
    if data.phase!=nil {data.phase.exact+=1}
}

// Makes a move whose targets are built: what collides in its region changes
// at once, and covers it once before and after.
@(private)
volume_apply :: proc(v:^Volume_Call,move:Volume_Move) {
    at:=&v.at
    q:=&at.owner.quad
    resident:=v.resident
    grounds:=at.source.grounds
    i:=int(move.node)
    ground:=&grounds[i]
    // Its entity goes, and it is known to hold nothing.
    leave :: proc(v:^Volume_Call,i:int) {
        ground:=&v.at.source.grounds[i]
        edits,key:=data_edits(v.at.entry,i),ground.wanted
        ground_remove(v.c,v.resident,v.at.source,i)
        ground.empty,ground.revision,ground.join=true,edits,key
    }
    switch move.kind {
    case .Rebuild:
        if ground.empty {leave(v,i)} else {volume_stand(v,i,true)}
    case .Fill:
        if !ground.empty {volume_stand(v,i,.Near in ground.marks)}
    case .Split:
        targets:=resident.targets[:]
        solid:=0
        for target in targets {if !grounds[target].empty {solid+=1}}
        if room_left(resident,v.c,v.physics,.Mesh)<solid-1 {
            if move.now {volume_starved(v,i)}
            return
        }
        // Children that hold nothing leave nothing here.
        if solid==0 {leave(v,i)} else {ground_remove(v.c,resident,at.source,i)}
        for target in targets {if !grounds[target].empty {volume_stand(v,int(target),move.now)}}
    case .Merge:
        stack:=&resident.stack
        clear(stack)
        append(stack,u32(i))
        for len(stack)>0 {
            for child in quad_children(q,int(pop(stack))) {
                if child<0 {continue}
                under:=&grounds[child]
                if under.entity!=core.NONE {ground_remove(v.c,resident,at.source,child);continue}
                if child>=q.first[1] && under.seen==resident.pass && .Under in under.marks {append(stack,u32(child))}
            }
        }
        if !ground.empty {volume_stand(v,i,false)}
    }
}

@(private)
volume_starved :: proc(v:^Volume_Call,i:int) {
    at:=&v.at
    v.resident.stats.starved+=1
    starved_report(v.problems,at.owner.entity,v.resident.assets,at.entry.id,quad_place(&at.entry.source,&at.owner.quad,i),.Mesh,v.physics)
}

// Node i collides with the triangles it holds from here on: its entity the
// first time, a child of its terrain at the origin of its node with the
// collider Physics_Settings has a slot for. False without that slot: its
// terrain says so when the simulation stands there (near).
@(private)
volume_stand :: proc(v:^Volume_Call,i:int,near:bool) -> bool {
    at:=&v.at
    c,resident:=v.c,v.resident
    ground:=&at.source.grounds[i]
    e:=ground.entity
    if !ground_entity_matches(c,e,at.owner.entity,i) {
        if !room_take(resident,c,v.physics,.Mesh,1) {
            if near {volume_starved(v,i)}
            return false
        }
        place:=core.TRANSFORM_IDENTITY
        place.position=chunk_origin(&at.entry.source,quad_place(&at.entry.source,&at.owner.quad,i))
        e=core.commands_create(c.commands)
        core.commands_add(c.commands,e,place)
        core.commands_add(c.commands,e,core.Parent{entity=at.owner.entity})
        collider:=phys.COLLIDER_DEFAULT
        collider.kind=.Mesh
        core.add(c.colliders,e,collider)
        if v.data.phase!=nil {v.data.phase.colliders+=1}
        resident.marks+=1
    }
    core.add(c.grounds,e,Terrain_Collider{at.owner.entity,u32(i),ground.revision,true})
    // The physics makes its shape again from the triangles it names now.
    core.add(c.fields,e,phys.Collider_Field{mesh=ground.mesh})
    ground.entity,ground.exact=e,true
    return true
}

// What was built for a move that no call asks for any more is let go: the
// jobs that ended, and the triangles of nodes that do not collide.
@(private)
volumes_sweep :: proc(v:^Volume_Call) {
    data,resident:=v.data,v.resident
    pass:=resident.pass
    for slot in data.work {
        if slot.kind!=.Solid || slot.asked==pass || work_pending(slot) {continue}
        if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
        resident.stats.stale+=1
        if source:=resident_source_find(resident,slot.id,slot.owner);source!=nil {source.leave=true}
        work_release(slot)
    }
    for &source in resident.sources {
        entry:=data_find(data,source.id)
        if entry==nil || entry.source.kind!=.Volume || !source.collides {continue}
        source.collides=false
        for &ground in source.grounds {
            if ground.entity==core.NONE && ground.mesh=={} {continue}
            if ground.entity!=core.NONE || ground.seen==pass && .Reads in ground.marks {source.collides=true;continue}
            resident_mesh_release(resident,ground.mesh)
            ground.mesh={}
        }
    }
}
