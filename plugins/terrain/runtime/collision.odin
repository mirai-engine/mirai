package terrain

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// What a terrain collides with is apart from what it shows, and chosen from
// the World alone: from where its simulation sources and its bodies are, the
// rows that collide already and the tick. No view, no streaming source, no
// frame and no job decides it, so a world collides the same whoever looks at
// it and at whatever frame rate.
//
// The nodes that collide cover a Heightfield once (grounds_cover): every chunk
// of one that does not stream; of one that does, the chunks within the
// reach of a simulation source (scene.resident, from the row it has) or
// within GROUND_REACH of a body, and over the rest the nodes of its quadtree
// that hold none of them. With Terrain_Settings.collision_distance, of those
// only what a simulation source has within it, and what a body stands on.
// Each has an entity of its own with a Collider and the heights a
// Collider_Field names. A node above the chunks takes the coarse grid over
// its region, read in the call. A chunk takes every sample
// (chunk_ground_build), which costs the reading of its samples and no
// triangle, and the coarse grid until they come.
//
// When a chunk takes its samples is chosen in each fixed call too: those
// within GROUND_REACH of a body that moves, a character or a simulation
// source, and those that had them and changed (an edit), in that call, which
// waits for the jobs that read them; and of the rest of every terrain the
// nearest to a simulation source, one every GROUND_TURN ticks (Time.tick),
// read ahead with the GROUND_AHEAD after it, so that the tick of its turn
// finds it read. Jobs read the pages of a source that is read by pages,
// within Terrain_Settings.samples, and the call that needs them waits for
// those jobs (ground_pages). Out of Play nothing simulates: what the editor
// streams around stands for the simulation sources, the first of the rest
// is taken once it was read, and no call waits for it. Terrain_Collider says
// which samples each entity took: a World that is copied or goes back in time
// collides with the same again (grounds_recover), whatever its resident shows.
//
// A Volume collides by tiles of one size (ground_depth), each an entity of its
// own with a Volume collider and the distances of its samples, which the
// physics never sees change: a dig gives the tile others. One without surface
// has no entity. The tiles wanted are every one, or with
// Terrain_Settings.collision_distance those within it of a simulation source
// and within VOLUME_REACH of a body. A tile is taken in the call that wants it,
// which waits for its job, where a body or a simulation source is about to
// touch it (VOLUME_TOUCH), where an edit changed it, and in the call that finds
// a World where nothing collides yet. The rest come in turns, a few at a time,
// what is missing before what a terrain that came or went beside it changed,
// the nearest first. Their jobs run ahead, those of what comes next to any
// source or body too (VOLUME_LEAD): they read copies of their own and keep what
// they built until its call, so that when they end decides nothing.

// Fixed ticks between two chunks that take every sample in their turn: time
// for the jobs that read the next, so that its tick does not wait for them.
GROUND_TURN :: 4
// Chunks whose reading runs ahead of their turn.
GROUND_AHEAD :: 2
// Of a Volume, in widths of a tile from a body or a simulation source: where it
// may touch in this tick, what it collides with, and past that what is built ahead.
VOLUME_TOUCH :: f32(0.25)
VOLUME_REACH :: f32(0.5)
VOLUME_LEAD :: f32(0.5)
// Tiles a turn takes at most, and those built ahead at a time: the other slots
// kept for the ground stay for what a call waits for.
VOLUME_TAKES :: 4
VOLUME_AHEAD_JOBS :: GROUND_SLOTS/2
#assert(VOLUME_AHEAD_JOBS+1+GROUND_AHEAD < GROUND_SLOTS) // A due job of either kind can start.

// What a call found of a node (Ground_Piece.marks), while its seen is that call.
Cover_Mark :: enum u8 {
    Near,   // a chunk within GROUND_REACH of a body or a simulation source, or a tile of a Volume within VOLUME_TOUCH: every sample in this call
    Chunk,  // a chunk a simulation source or a body keeps as a chunk
    Within, // a chunk within Terrain_Settings.collision_distance of a simulation source, or a tile that collides
    Open,   // a node with one of those under it: its children collide in its place
    Member, // it collides
    Reads,  // a chunk whose samples are read ahead of its turn: its pages stay (pages_leave)
    Ahead,  // a tile of a Volume that will collide soon
}

// What marks the chunks about it (grounds_cover).
@(private)
Ground_Point :: enum u8 {
    Body,    // stands there: what it stands on is exact in this call
    Resting, // will once its section is on: exact in its turn
    Source,  // of the simulation
}

// The marks of node i in this call.
@(private)
ground_marks :: #force_inline proc "contextless" (ground:^Ground_Piece,pass:u32) -> ^bit_set[Cover_Mark;u8] {
    if ground.seen!=pass {ground.seen,ground.marks=pass,{}}
    return &ground.marks
}

@(private)
ground_member :: #force_inline proc "contextless" (ground:^Ground_Piece,pass:u32) -> bool {return ground.seen==pass && .Member in ground.marks}

// Whether what waits for its turn has it in this call. Never in one that
// readies the World (host.world_prepare): how many of those run depends on
// what was loaded before.
@(private)
ground_turn :: #force_inline proc "contextless" (time:core.Time) -> bool {return time.playing && time.dt>0 && time.tick%GROUND_TURN==0}

// What the terrains collide with, chosen again: once in each fixed call, and
// out of Play in the call that chooses what shows. sources: those of the
// simulation; out of Play, what the editor streams around.
@(private)
grounds_update :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,time:core.Time,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    pass:=resident.pass
    resident.covered=pass
    // No terrain collides yet in the World, and none is known to hold nothing where it would.
    opening:=core.count(c.grounds)==0
    for &source in resident.sources {
        cursor:=0
        for opening {
            ground,_:=slot_next(&source.grounds,&cursor) or_break
            opening=!ground.empty
        }
    }
    // What this call writes is its own.
    defer {
        core.touched(c.grounds,&resident.grounds_seen[0])
        core.touched(c.fields,&resident.grounds_seen[1])
    }
    members:=&resident.splits
    clear(members)
    clear(&resident.tiles)
    clear(&resident.wants)
    // The terrains in the order of their rows, which a World that is copied keeps.
    for row in 0..<core.count(terrains) {
        e:=core.entity_at(terrains,row)
        marker:=core.at(terrains,row)
        o:=-1
        for &owner,k in resident.owners {if owner.entity==e && owner.source==marker.source {o=k;break}}
        if o<0 || !marker.solid || resident.owners[o].far {continue}
        owner:=&resident.owners[o]
        entry:=data_find(data,owner.source)
        source:=entry!=nil?resident_source_find(resident,owner.source,owner.entity):nil
        if source==nil || source.grounds.count!=owner.nodes.count {continue}
        switch entry.source.kind {
        case .Heightfield: grounds_cover(resident,owner,u32(o),i32(row),entry,source,worlds,sources,settings,pass)
        case .Volume:      volume_cover(c,resident,data,owner,u32(o),i32(row),entry,source,worlds,sources,settings,opening && !owner.held,pass)
        }
        if source.grounds.failed {
            source.grounds.failed=false
            source_memory(problems,e,resident.assets,source.id)
            resident.grounds_full=true
            return
        }
    }
    // Only a complete selection may retire the previous colliders.
    defer volumes_update(c,data,resident,meshes,worlds,sources,settings,time,phase,physics,problems,terrains)
    // What no longer collides gives its slot of Physics_Settings back before anything takes one.
    for row in 0..<core.count(c.grounds) {
        value:=c.grounds.values[row]
        for &source in resident.sources {
            if source.owner!=value.owner || int(value.node)>=source.grounds.count {continue}
            if ground:=slot_at(&source.grounds,value.node);ground!=nil && ground.entity==c.grounds.entities[row] && !ground_member(ground,pass) {ground_remove(c,resident,&source,int(value.node))}
            break
        }
    }
    grounds_room(c,data,resident,members[:],.Heightfield,worlds,sources,settings,physics,problems)
    // Of the chunks that wait for every sample, the nearest to the simulation.
    ahead:[1+GROUND_AHEAD]Split
    waiting:=0
    at:=Ground_At{}
    for member in members {
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        i:=int(member.node)
        ground:=slot_at(&at.source.grounds,i)
        if !ground_member(ground,pass) {continue}
        s:=&at.entry.source
        ground.wanted=ground_key(resident,data,at.owner,s,at.source,i)
        stale:=ground.mesh=={} || ground.revision!=data_edits(at.entry,i) || ground.join!=ground.wanted
        if i<at.owner.quad.first[1] && (stale || !ground.exact) {
            // In this call: under a body, and what had every sample and changed.
            if .Near in ground.marks || ground.exact {continue}
            low,high:=node_box(s,&at.owner.quad,s.coarse.ranges,i)
            waits:=Split{far=ground_distance(&at.place,low,high)*at.place.scale,depth=member.depth,owner=member.owner,node=member.node}
            for k in 0..<len(ahead) {
                if k>=waiting {ahead[k]=waits;waiting+=1;break}
                if split_before(waits,ahead[k]) {waits,ahead[k]=ahead[k],waits}
            }
        }
    }
    // What a job read stays for its chunk while it waits for these samples, whoever comes before it
    // in the turn; what no chunk waits for as it was read is let go once its job ended.
    reading:=0
    for slot in data.work {
        if slot.kind!=.Ground || slot.private || slot.epoch!=data.epoch {continue}
        wanted:=false
        if entry:=data_find(data,slot.id);entry!=nil {
            source:=resident_source_find(resident,slot.id,slot.owner)
            if source!=nil && slot.index<source.grounds.count && slot_at(&source.grounds,slot.index)!=nil {
                ground:=slot_at(&source.grounds,slot.index)
                fresh:=ground.exact && ground.mesh!={} && ground.revision==slot.version && ground.join==ground.wanted
                wanted=ground_member(ground,pass) && !fresh && slot.version==data_edits(entry,slot.index) && slot.key.join==ground.wanted
                if wanted && !(.Near in ground.marks || ground.exact) {reading+=1}
            }
        }
        if wanted {
            slot.asked=pass
        } else if work_pending(slot) {
            // A stale read still occupies a slot shared with the tiles of Volumes.
            reading+=1
        } else {ground_let_go(data,resident,slot)}
    }
    // Every sample, in this call, of what the simulation stands on: as many at a time as there are slots.
    for member in members {
        i:=int(member.node)
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        ground:=slot_at(&at.source.grounds,i)
        if i>=at.owner.quad.first[1] || !ground_member(ground,pass) || !(.Near in ground.marks || ground.exact) {continue}
        if ground.exact && ground.mesh!={} && ground.revision==data_edits(at.entry,i) && ground.join==ground.wanted {continue}
        slot:=ground_working(data,at.owner.entity,at.source.id,i,pass)
        if slot==nil {slot=ground_start(c,data,resident,meshes,at.owner,at.entry,at.source,i,true,true,phase,physics,problems,terrains)}
        if slot!=nil {slot.due,slot.asked=pass,pass}
    }
    grounds_take(c,data,resident,meshes,physics,problems,terrains)
    // Of the rest the nearest: in Play in the tick of its turn, read or not; out of it, where nothing
    // simulates, once it was read. It and those after it are read ahead, as many at a time as the
    // turn looks ahead: the other jobs stay for what the simulation stands on.
    for waits,k in ahead[:waiting] {
        ground_at(&at,data,resident,worlds,sources,settings,waits.owner)
        i:=int(waits.node)
        slot_at(&at.source.grounds,i).marks+={.Reads}
        slot:=ground_working(data,at.owner.entity,at.source.id,i,pass)
        now:=k==0 && (time.playing?ground_turn(time):slot!=nil && !work_pending(slot))
        if time.playing && !now {continue}
        if slot==nil && (now || reading<len(ahead)) {
            slot=ground_start(c,data,resident,meshes,at.owner,at.entry,at.source,i,now,false,phase,physics,problems,terrains)
            if slot!=nil && !now {reading+=1}
        }
        if slot==nil {continue}
        slot.asked=pass
        if now {slot.due=pass}
    }
    grounds_take(c,data,resident,meshes,physics,problems,terrains)
    // Release the pages only the colliders needed before the visual cut asks for its own.
    for &entry in data.entries {pages_leave(data,resident,&entry)}
    // The coarse grid where nothing collides yet, or what did changed and took no sample in this call:
    // after them, so that no node takes heights twice in a call (the rows of an entity made in it are
    // there once it ends: ground_entity_matches would not know it).
    for member in members {
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        i:=int(member.node)
        ground:=slot_at(&at.source.grounds,i)
        if !ground_member(ground,pass) || !coarse_ready(&at.entry.source) {continue}
        if ground.mesh!={} && ground.revision==data_edits(at.entry,i) && ground.join==ground.wanted {continue}
        ground_coarse(c,data,resident,at.owner,at.entry,at.source,i,physics,problems)
    }
}

// The terrain of a node that collides, as the loops of a call go over them: looked up when it changes.
@(private)
Ground_At :: struct {
    index:int, // of owner among those of the resident, plus one
    owner:^Resident_Owner,
    entry:^Data_Source,
    source:^Resident_Source,
    place:Ground_Place,
}

@(private)
ground_at :: proc(at:^Ground_At,data:^Terrain_Data,resident:^Terrain_Resident,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,owner:u32) {
    if at.index==int(owner)+1 {return}
    at.index=int(owner)+1
    at.owner=&resident.owners[owner]
    at.entry=data_find(data,at.owner.source)
    at.source=resident_source_find(resident,at.owner.source,at.owner.entity)
    at.place=ground_place(&at.entry.source,worlds,at.owner.entity,sources,settings)
}

// A terrain as the simulation is about it: its sources and where they go, in
// the space of its source, and how far each keeps its chunks.
@(private)
Ground_Place :: struct {
    near:scene.Sources_Near,
    inverse:mm.Mat4,
    scale:f32,   // m of the world in one of its source
    width:f32,   // of a chunk, in its source
    stream:bool, // it keeps as chunks only what its sources reach
    distance:f32, // Terrain_Settings.collision_distance in its source; 0: none
    ok:bool,
}

@(private)
ground_place :: proc(s:^Source,worlds:^core.Table(core.World_Transform,.Read),owner:core.Entity,sources:[]scene.Source,settings:Terrain_Settings) -> (place:Ground_Place) {
    placed:=mm.MAT4_IDENTITY
    if world,known:=core.get(worlds,owner);known {placed=mm.transform_matrix(world.transform)}
    place.scale=max(linalg.length(placed[0].xyz),linalg.length(placed[1].xyz),linalg.length(placed[2].xyz))
    if !(place.scale>0) {return}
    place.inverse=linalg.inverse(placed)
    place.width=s.cell*f32(s.chunk_cells)
    place.stream=settings.resident_distance>0
    // Without a resident distance no reach is read: every source is kept for its place.
    place.near=scene.sources_near_of(sources,placed,place.stream?settings.resident_distance:1)
    place.distance=max(settings.collision_distance,0)/place.scale
    place.ok=true
    return
}

// How far a box of a source is from the nearest simulation source, in its
// space; max(f32) without sources, so that a collision distance leaves only
// what is under the bodies.
@(private)
ground_distance :: proc "contextless" (place:^Ground_Place,low,high:[3]f32) -> f32 {
    nearest:=max(f32)
    for point in place.near.points[:place.near.count] {nearest=min(nearest,scene.box_distance(low,high,point))}
    return nearest
}

// A key of what node i reads past its samples: the cells a Volume takes and
// the terrains beside it, by their edits.
@(private)
ground_key :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,s:^Source,source:^Resident_Source,i:int) -> u64 {
    if i>=owner.quad.first[1] {
        low,high:=quad_region(s,&owner.quad,i)
        return join_cut_region_key(source.join.cuts[:],low,high)
    }
    low,high,_:=chunk_region(s,chunk_coord(s,i))
    return join_cut_key(s,source.join.cuts[:],i)~edge_key(resident,data,owner,s,low,high,true)
}

// Chooses the nodes of a Heightfield that collide in this call and adds them
// to Terrain_Resident.splits in the order of their index, with the row of
// their terrain as depth: around each simulation source and each body only
// the chunks it reaches are looked at, and of a terrain that streams only
// the nodes over them.
@(private)
grounds_cover :: proc(resident:^Terrain_Resident,owner:^Resident_Owner,o:u32,rank:i32,entry:^Data_Source,source:^Resident_Source,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,pass:u32) {
    s,q:=&entry.source,&owner.quad
    place:=ground_place(s,worlds,owner.entity,sources,settings)
    if !place.ok {return}
    chunks:=q.first[1]
    grounds:=&source.grounds
    n:=chunk_counts(s)
    origin:=source_origin(s)
    near:=GROUND_REACH*place.width
    // What a point of the simulation reaches: a body only the ground under it.
    mark :: proc(s:^Source,q:^Quad,grounds:^Slots(Ground_Piece),place:^Ground_Place,n:[3]int,origin:[3]f32,p:[3]f32,near,reach:f32,point:Ground_Point,pass:u32) {
        far:=near
        if point==.Source {far=max(far,place.stream?scene.RESIDENT_KEEP*reach:0,place.distance*LOD_HYSTERESIS)}
        low:=(p.xz-origin.xz-far)/place.width
        high:=(p.xz-origin.xz+far)/place.width
        // Not a number, or out of the terrain: no chunk.
        if !(low.x<f32(n.x) && low.y<f32(n.z) && high.x>=0 && high.y>=0) {return}
        for z in int(max(math.floor(low.y),0))..=int(min(math.floor(high.y),f32(n.z-1))) {
            for x in int(max(math.floor(low.x),0))..=int(min(math.floor(high.x),f32(n.x-1))) {
                i:=chunk_index(s,{i32(x),0,i32(z)})
                if i<0 || i>=grounds.count {continue}
                if !slots_hold(grounds,i) {continue}
                ground:=slot_at(grounds,i)
                a,b:=node_box(s,q,s.coarse.ranges,i)
                d:=scene.box_distance(a,b,p)
                was:=ground.entity!=core.NONE
                marks:=ground_marks(ground,pass)
                if d<=near {marks^+=point==.Resting?{.Chunk,.Within}:{.Near,.Chunk,.Within}}
                if point==.Source {
                    if place.stream && scene.resident(d/reach,was) {marks^+={.Chunk}}
                    if d<=place.distance || was && d<=place.distance*LOD_HYSTERESIS {marks^+={.Within}}
                }
                if !place.stream || .Chunk not_in marks^ {continue}
                for up:=quad_parent(q,i);up>=0;up=quad_parent(q,up) {
                    if !slots_hold(grounds,up) {return}
                    over:=ground_marks(slot_at(grounds,up),pass)
                    if .Open in over^ {break}
                    over^+={.Open}
                }
            }
        }
    }
    for body in resident.bodies {
        mark(s,q,grounds,&place,n,origin,(place.inverse*[4]f32{body.x,body.y,body.z,1}).xyz,near,0,.Body,pass)
    }
    for body in resident.resting {
        mark(s,q,grounds,&place,n,origin,(place.inverse*[4]f32{body.x,body.y,body.z,1}).xyz,near,0,.Resting,pass)
    }
    for point,k in place.near.points[:place.near.count] {mark(s,q,grounds,&place,n,origin,point,near,place.near.reaches[k],.Source,pass)}
    members:=&resident.splits
    first:=len(members)
    member :: proc(members:^[dynamic]Split,grounds:^Slots(Ground_Piece),place:^Ground_Place,s:^Source,q:^Quad,o:u32,rank:i32,i:int,chunks:int,pass:u32) {
        if !slots_hold(grounds,i) {return}
        ground:=slot_at(grounds,i)
        marks:=ground_marks(ground,pass)
        if place.distance>0 && .Within not_in marks^ {
            // A node above the chunks: by its own box.
            if i<chunks {return}
            low,high:=node_box(s,q,s.coarse.ranges,i)
            d:=ground_distance(place,low,high)
            if !(d<=place.distance || ground.entity!=core.NONE && d<=place.distance*LOD_HYSTERESIS) {return}
        }
        if append(members,Split{depth=rank,owner=o,node=u32(i)})==1 {marks^+={.Member}}
    }
    if !place.stream {
        for i in 0..<chunks {member(members,grounds,&place,s,q,o,rank,i,chunks,pass)}
        return
    }
    stack:=&resident.stack
    clear(stack)
    for i in q.first[q.depth]..<quad_total(q) {append(stack,u32(i))}
    for len(stack)>0 {
        i:=int(pop(stack))
        if ground:=slot_at(grounds,i);i>=chunks && ground!=nil && ground.seen==pass && .Open in ground.marks {
            for child in quad_children(q,i) {if child>=0 {append(stack,u32(child))}}
            continue
        }
        member(members,grounds,&place,s,q,o,rank,i,chunks,pass)
    }
    slice.sort_by(members[first:],proc(a,b:Split) -> bool {return a.node<b.node})
}

// The slots of Physics_Settings the nodes that collide take, those of a kind: when what is
// left for them is less than they need, the ground the simulation stands on
// first, then the chunks nearest to a simulation source, then the nodes above
// them; those without a slot collide with nothing, and their terrain says so
// when the simulation stands there.
@(private)
grounds_room :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,members:[]Split,kind:phys.Collider_Kind,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,physics:phys.Physics_Settings,problems:^core.Problems) {
    at:=Ground_At{}
    need:=0
    for member in members {
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        if slot_at(&at.source.grounds,member.node).entity==core.NONE {need+=1}
    }
    // Another collider of the World may have taken what one of them held.
    free:=room_left(resident,c,physics,kind)
    if need<=free {return}
    for &member in members {
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        s:=&at.entry.source
        i:=int(member.node)
        ground:=slot_at(&at.source.grounds,i)
        low,high:=node_box(s,&at.owner.quad,s.coarse.ranges,i)
        member.near=.Near in ground.marks?0:i<at.owner.quad.first[1]?1:2
        // One that collides keeps its slot from one a little nearer.
        member.far=ground_distance(&at.place,low,high)*at.place.scale*(ground.entity!=core.NONE?1:LOD_HYSTERESIS)
    }
    slice.sort_by(members,split_before)
    for member in members[max(len(members)-(need-free),0):] {
        ground_at(&at,data,resident,worlds,sources,settings,member.owner)
        i:=int(member.node)
        ground:=slot_at(&at.source.grounds,i)
        ground.marks-={.Member}
        ground_remove(c,resident,at.source,i)
        if .Near not_in ground.marks {continue}
        resident.stats.starved+=1
        starved_report(problems,at.owner.entity,resident.assets,at.entry.id,quad_place(&at.entry.source,&at.owner.quad,i),kind,physics)
    }
    // Back in the order they take their heights in.
    for &member in members {member.near,member.far=0,0}
    slice.sort_by(members,split_before)
}

// The job that reads the ground of chunk i of an owner as this call wants it, if one does.
@(private)
ground_working :: proc "contextless" (data:^Terrain_Data,owner:core.Entity,id:base.Asset_Id,i:int,pass:u32) -> ^Work_Slot {
    for slot in data.work {if slot.kind==.Ground && slot.epoch==data.epoch && slot.asked==pass && slot.owner==owner && slot.id==id && slot.index==i {return slot}}
    return nil
}

// Lets go of what a job read of the ground, once it ended.
@(private)
ground_let_go :: proc(data:^Terrain_Data,resident:^Terrain_Resident,slot:^Work_Slot) {
    work_await(data,data.jobs,&slot.counter)
    if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
    resident.stats.stale+=1
    // The pages it was read from may go.
    if entry:=data_find(data,slot.id);entry!=nil {source_let_go(entry)}
    work_release(data,slot)
}

// Asks a job for every sample of chunk i. now: in this call, which waits
// for its pages (ground_pages), and without a free slot those this call
// takes are taken first, and then one no chunk waits for is waited for and
// let go; else jobs start reading its pages, it is asked for again, and it
// takes a slot only if one is free. near: the simulation stands on it. nil
// without its pages or a slot.
@(private)
ground_start :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,i:int,now,near:bool,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> ^Work_Slot {
    s:=&entry.source
    slot:=ground_slot(data)
    if slot==nil && !now {return nil}
    low,high,valid:=chunk_region(s,chunk_coord(s,i))
    if !valid {return nil}
    edges,beside:=owner_edges_for(resident,data,owner,low,high)
    // A collider reads the layer rules and its borders, never a visual LOD's normals.
    halo:=max(1,LAYER_RULE_SAMPLES)
    regions:[1+PIECE_READS_MAX]Ground_Region
    regions[0]={entry,{max(low.x-halo,0),0,max(low.z-halo,0)},{min(high.x+halo,int(s.samples.x)-1),0,min(high.z+halo,int(s.samples.z)-1)}}
    count:=1
    for edge in edges[:beside] {
        if !edge_on(s,int(edge.side),edge.side%2==0?low:high) {continue}
        // edge_read checks the whole cell at the sample. On the far side that includes
        // the previous sample, and on the near side the one after it.
        first,last:=low.xz-edge.offset.xz,high.xz-edge.offset.xz
        end:=[2]int{int(edge.s.samples.x)-1,int(edge.s.samples.z)-1}
        if last.x<0 || last.y<0 || first.x>end.x || first.y>end.y {continue}
        other:=data_find(data,edge.id)
        regions[count]={other,{max(first.x-1,0),0,max(first.y-1,0)},{min(last.x+2,end.x),0,min(last.y+2,end.y)}}
        // They go once what is built from them is.
        if other!=nil {pages_let_go(other,regions[count].low,regions[count].high)}
        count+=1
    }
    for region,k in regions[:count] {
        if source_region_held(&region.entry.source,region.low,region.high) {continue}
        if !ground_pages(c,data,resident,region.entry,region.low,region.high,now,near,phase,physics,problems,terrains,regions[:k+1]) {return nil}
    }
    if slot==nil {
        grounds_take(c,data,resident,meshes,physics,problems,terrains)
        slot=ground_slot(data)
    }
    if slot==nil {
        for other in data.work {
            if other.kind!=.Ground || other.private || other.asked==resident.pass {continue}
            ground_let_go(data,resident,other)
            slot=other
            break
        }
    }
    if slot==nil {return nil}
    work_ground(data,slot,entry,source.owner,i,slot_at(&source.grounds,i).wanted,phase,&source.join,edges[:beside])
    slot.asked=resident.pass
    return slot
}

@(private)
Ground_Region :: struct {entry:^Data_Source,low,high:[3]int}

// Read ahead opportunistically. On the tick a chunk is due, take its own
// page jobs in batches. Pressure can change their number, never their turn.
@(private)
ground_pages :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,entry:^Data_Source,low,high:[3]int,now,near:bool,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A),keep:[]Ground_Region=nil) -> bool {
    s:=&entry.source
    e:=source_owner(terrains,entry.id)
    for {
        pages_start(data,entry,low,high,phase,problems,e,resident,ahead=true)
        if !now {return false}
        progress:=false
        for slot in data.work {
            if slot.kind!=.Page || slot.id!=entry.id {continue}
            first,last:=source_page_region(s,slot.grid,slot.index)
            if first.x>high.x || first.y>high.y || first.z>high.z || last.x<low.x || last.y<low.y || last.z<low.z {continue}
            work_await(data,data.jobs,&slot.counter)
            ok:=slot.ok
            work_take(c,data,resident,slot,physics,problems,terrains)
            if !ok {return false}
            progress=true
        }
        if source_region_held(s,low,high) {return true}
        if progress {continue}
        // Other page jobs may hold the last slots or samples. Take their
        // results before reclaiming pages. Never take a drawing job here.
        for slot in data.work {
            if slot.kind!=.Page {continue}
            work_await(data,data.jobs,&slot.counter)
            work_take(c,data,resident,slot,physics,problems,terrains)
            progress=true
        }
        need:=source_region_cost(s,low,high)-pages_room(data)
        if need<=0 {
            if progress {continue}
            source_memory(problems,e,resident.assets,entry.id)
            return false
        }
        region:=[1]Ground_Region{{entry,low,high}}
        if pages_reclaim(data,resident,entry,need,len(keep)>0?keep:region[:]) {continue}
        name:[base.ASSET_ID_TEXT]u8
        core.report(problems,e,"terrain.ground_budget","terrain source %s needs more than %d samples for one collision region %s with the resident source data. Raise Terrain_Settings.samples",host.assets_name(resident.assets,entry.id,&name),data.settings.samples,near?"under the simulation":"on its turn")
        return false
    }
}

// Takes the ground this call asked for, waiting for the jobs that read it:
// every sample of its chunk or tile goes to its collider, in the order of the
// rows of the terrains and of their nodes, whatever slots the jobs took. How
// many slots it freed.
@(private)
grounds_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) -> (count:int) {
    pass:=resident.pass
    due:[GROUND_SLOTS]^Work_Slot
    for slot in data.work {
        if slot.kind!=.Ground || slot.epoch==data.epoch && slot.due!=pass {continue}
        due[count]=slot
        count+=1
    }
    for k in 1..<count {
        for j:=k;j>0;j-=1 {
            a,b:=due[j-1],due[j]
            ra,rb:=core.row_of(terrains,a.owner),core.row_of(terrains,b.owner)
            if ra<rb || ra==rb && a.index<=b.index {break}
            due[j-1],due[j]=b,a
        }
    }
    for slot in due[:count] {
        work_await(data,data.jobs,&slot.counter)
        defer work_release(data,slot)
        if data.counts!=nil {work_timing_count(&data.counts.grounds,slot.timing)}
        entry:=data_find(data,slot.id)
        if slot.epoch!=data.epoch || entry==nil {resident.stats.stale+=1;continue}
        source:=resident_source_find(resident,slot.id,slot.owner)
        owner:=resident_owner_find(resident,slot.owner,slot.id)
        if source==nil || owner==nil || slot.index>=source.grounds.count || slot.index>=owner.nodes.count {continue}
        ground:=slot_at(&source.grounds,slot.index)
        if !slot.ok || ground==nil || !ground_member(ground,pass) || data_edits(entry,slot.index)!=slot.version || ground.wanted!=slot.key.join {
            if slot.ok {resident.stats.stale+=1} else if slot.private {page_unread(problems,slot.owner,resident.assets,entry.id)}
            continue
        }
        if slot.private {
            volume_take(c,data,resident,meshes,owner,entry,source,slot,physics,problems)
            continue
        }
        if ground_set(c,data,resident,owner,entry,source,slot.index,chunk_ground_field(&slot.mesh),slot.mesh.origin,true,physics,problems) && data.phase!=nil {data.phase.exact+=1}
        // The pages it was read from may go.
        source_let_go(entry)
    }
    return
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

// Gives node i of a Heightfield the heights it collides with from here on, in
// an asset of their own (ground_stand). False without room in the assets or
// for its collider: nothing collides there, and the terrain says so.
@(private)
ground_set :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,i:int,field:host.Assets_Heightfield,origin:[3]f32,exact:bool,physics:phys.Physics_Settings,problems:^core.Problems) -> bool {
    mesh,made:=host.assets_heightfield_generate(resident.assets,field,"terrain ground")
    if !made {
        source_memory(problems,owner.entity,resident.assets,entry.id)
        ground_remove(c,resident,source,i)
        return false
    }
    return ground_stand(c,data,resident,owner,entry,source,i,.Heightfield,mesh,origin,exact,physics,problems)
}

// Node i collides from here on with what mesh names, and its entity is made the
// first time: a child of its terrain at origin, with the collider
// Physics_Settings has a slot for. False without that slot: nothing collides
// there, and the terrain says so.
@(private)
ground_stand :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,i:int,kind:phys.Collider_Kind,mesh:base.Asset_Id,origin:[3]f32,exact:bool,physics:phys.Physics_Settings,problems:^core.Problems) -> bool {
    ground:=slot_at(&source.grounds,i)
    e:=ground.entity
    if !ground_entity_matches(c,e,owner.entity,i) {
        if !room_take(resident,c,physics,kind,1) {
            resident.stats.starved+=1
            starved_report(problems,owner.entity,resident.assets,entry.id,quad_place(&entry.source,&owner.quad,i),kind,physics)
            resident_mesh_release(resident,mesh)
            ground_remove(c,resident,source,i)
            return false
        }
        place:=core.TRANSFORM_IDENTITY
        place.position=origin
        e=core.commands_create(c.commands)
        core.commands_add(c.commands,e,place)
        core.commands_add(c.commands,e,core.Parent{entity=owner.entity})
        collider:=phys.COLLIDER_DEFAULT
        collider.kind=kind
        core.add(c.colliders,e,collider)
        if data.phase!=nil {data.phase.colliders+=1}
        resident.marks+=1
    }
    resident_mesh_release(resident,ground.mesh)
    core.add(c.grounds,e,Terrain_Collider{owner.entity,u32(i),data_edits(entry,i),exact})
    // The physics makes its shape again from what it names now.
    core.add(c.fields,e,phys.Collider_Field{mesh=mesh})
    resident.cover_changed=true
    ground.entity,ground.mesh,ground.exact,ground.empty=e,mesh,exact,false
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
    ground:=slot_at(&source.grounds,i)
    if ground==nil || ground.entity==core.NONE && ground.mesh=={} {return}
    if ground_entity_matches(c,ground.entity,source.owner,i) {
        if collider,has:=core.get(c.colliders,ground.entity);has {room_give(resident,collider.kind)}
        core.destroy(c.commands.entities,ground.entity)
        resident.marks+=1
    }
    resident_mesh_release(resident,ground.mesh)
    ground^={seen=ground.seen,marks=ground.marks,wanted=ground.wanted}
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
        if source==nil || i>=source.grounds.count || !ground_entity_matches(c,e,value.owner,i) {
            core.destroy(entities,e)
            continue
        }
        if !slots_hold(&source.grounds,i) {continue}
        ground:=slot_at(&source.grounds,i)
        field,_:=core.get(c.fields,e)
        if ground.entity==e && ground.mesh!={} && ground.mesh==field.mesh && ground.exact==value.exact && ground.revision==value.revision {continue}
        // Two for one node: the one it holds stays.
        if ground.entity!=e && ground_entity_matches(c,ground.entity,value.owner,i) {
            core.destroy(entities,e)
            continue
        }
        resident_mesh_release(resident,ground.mesh)
        resident.marks+=1
        ground^={entity=e,exact=value.exact,revision=value.revision,wanted=ground.wanted,seen=ground.seen,marks=ground.marks}
    }
    for &source in resident.sources {
        cursor:=0
        for ground,i in slot_next(&source.grounds,&cursor) {
            if ground.entity==core.NONE || ground_entity_matches(c,ground.entity,source.owner,i) {continue}
            resident_mesh_release(resident,ground.mesh)
            resident.marks+=1
            ground^={wanted=ground.wanted,seen=ground.seen,marks=ground.marks}
        }
    }
}

// Whether chunk i collides, by itself or within a node above it, or is in a
// region of a Volume known to hold no surface.
@(private)
ground_covers :: proc "contextless" (source:^Resident_Source,q:^Quad,i:int) -> bool {
    for at:=i;at>=0 && at<source.grounds.count;at=quad_parent(q,at) {
        if ground:=slot_at(&source.grounds,at);ground!=nil && (ground.entity!=core.NONE || ground.empty) {return true}
    }
    return false
}

// The cells a side of the tiles a Volume collides with, whatever its nodes show.
VOLUME_TILE_CELLS :: 64
// The depth of the nodes a Volume collides with: tiles of VOLUME_TILE_CELLS
// cells a side, or its chunks where those are as large.
@(private)
ground_depth :: proc "contextless" (s:^Source,q:^Quad) -> (depth:int) {
    for depth<q.depth && int(s.chunk_cells)<<uint(depth+1)<=VOLUME_TILE_CELLS {depth+=1}
    return
}

// A key of what tile i of a Volume reads past its samples: the ground it
// joins, in the band of its sides, or the Volumes beside it, by their edits.
@(private)
volume_ground_key :: proc(resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,s:^Source,source:^Resident_Source,i:int) -> u64 {
    low,high:=quad_region3(s,&owner.quad,i)
    if source.join.ground=={} {return edge_key(resident,data,owner,s,low,high,true)}
    REACH :: JOIN_BAND+VOLUME_HALO
    banded:=low.x<REACH || low.z<REACH || high.x>int(s.samples.x)-1-REACH || high.z>int(s.samples.z)-1-REACH
    return banded?source.join.hash:0
}

// The samples a build of tile i of a Volume reads of it.
@(private)
volume_ground_region :: proc "contextless" (s:^Source,q:^Quad,i:int) -> (region:[2][3]int) {
    low,high:=quad_region3(s,q,i)
    for axis in 0..<3 {region[0][axis],region[1][axis]=max(low[axis]-VOLUME_HALO,0),min(high[axis]+VOLUME_HALO,int(s.samples[axis])-1)}
    return
}

// Chooses the tiles of a Volume that collide in this call, marked Member and
// added to Terrain_Resident.tiles, and adds to wants those that are not what
// their samples are now, or will collide soon: around each simulation source
// and each body only those it reaches are looked at. opening: this call takes
// every one. rank: the row of its terrain.
@(private)
volume_cover :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,data:^Terrain_Data,owner:^Resident_Owner,o:u32,rank:i32,entry:^Data_Source,source:^Resident_Source,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,opening:bool,pass:u32) {
    s,q,grounds:=&entry.source,&owner.quad,&source.grounds
    place:=ground_place(s,worlds,owner.entity,sources,settings)
    if !place.ok {return}
    depth:=ground_depth(s,q)
    width:=place.width*f32(int(1)<<uint(depth))
    // The tiles within reach of a point of the space of the source; one that collides keeps to it a little farther.
    mark :: proc(s:^Source,q:^Quad,grounds:^Slots(Ground_Piece),depth:int,width:f32,p:[3]f32,reach:f32,mark:Cover_Mark,pass:u32) {
        far:=mark==.Within?reach*LOD_HYSTERESIS:reach
        origin,n:=source_origin(s),[3]int{q.counts[depth].x,q.tall[depth],q.counts[depth].y}
        first,last:[3]int
        for axis in 0..<3 {
            a,b:=(p[axis]-origin[axis]-far)/width,(p[axis]-origin[axis]+far)/width
            // Not a number, or out of the terrain: no tile.
            if !(a<f32(n[axis]) && b>=0) {return}
            first[axis],last[axis]=int(max(a,0)),int(min(b,f32(n[axis]-1)))
        }
        for z in first.z..=last.z {for y in first.y..=last.y {for x in first.x..=last.x {
            i:=quad_index3(q,depth,{x,y,z})
            low,high:=node_box(s,q,nil,i)
            d:=scene.box_distance(low,high,p)
            if d>far || !slots_hold(grounds,i) {continue}
            ground:=slot_at(grounds,i)
            if d<=reach || ground.entity!=core.NONE {ground_marks(ground,pass)^+={mark}}
        }}}
    }
    local :: #force_inline proc "contextless" (place:^Ground_Place,p:[3]f32) -> [3]f32 {return (place.inverse*[4]f32{p.x,p.y,p.z,1}).xyz}
    if !(place.distance>0) {
        for i in q.first[depth]..<q.first[depth+1] {if slots_hold(grounds,i) {ground_marks(slot_at(grounds,i),pass)^+={.Within}}}
    }
    for bodies,k in ([2][][3]f32{resident.bodies[:],resident.resting[:]}) {
        for body in bodies {
            p:=local(&place,body)
            if k==0 {mark(s,q,grounds,depth,width,p,VOLUME_TOUCH*width,.Near,pass)}
            mark(s,q,grounds,depth,width,p,VOLUME_REACH*width,.Within,pass)
            mark(s,q,grounds,depth,width,p,(VOLUME_REACH+VOLUME_LEAD)*width,.Ahead,pass)
        }
    }
    for from in sources[:min(len(sources),scene.SOURCES_MAX)] {
        reach:=max(place.distance,VOLUME_REACH*width)
        mark(s,q,grounds,depth,width,local(&place,from.position),VOLUME_TOUCH*width,.Near,pass)
        for at in ([2][3]f32{from.position,from.ahead}) {mark(s,q,grounds,depth,width,local(&place,at),reach,.Within,pass)}
        mark(s,q,grounds,depth,width,local(&place,2*from.ahead-from.position),reach+VOLUME_LEAD*width,.Ahead,pass)
    }
    cursor:=0
    for ground,i in slot_next(grounds,&cursor) {
        if ground.seen!=pass || i<q.first[depth] || i>=q.first[depth+1] {continue}
        member:=ground.marks&{.Near,.Within}!={}
        if member {ground.marks+={.Member}}
        edits:=data_edits(entry,i)
        wanted:=volume_ground_key(resident,data,owner,s,source,i)
        known:=ground.empty || ground.mesh!={}
        if known && ground.revision==edits && ground.join==wanted {
            if member && !ground.empty {append(&resident.tiles,Split{depth=rank,owner=o,node=u32(i)})}
            continue
        }
        // What the World holds without what it was made of (grounds_recover), and what an edit changed.
        now:=ground.entity!=core.NONE && ground.mesh=={} || known && ground.revision!=edits
        ground.wanted=wanted
        region:=volume_ground_region(s,q,i)
        // No block of its own there: no surface, and nothing to build.
        if wanted==0 && volume_region_sign(&s.field,region[0],region[1],source.join.ground=={})!=0 {
            volume_set_empty(c,resident,source,i,edits)
            continue
        }
        if member {append(&resident.tiles,Split{depth=rank,owner=o,node=u32(i)})}
        low,high:=node_box(s,q,nil,i)
        far:=ground_distance(&place,low,high)
        for bodies in ([2][][3]f32{resident.bodies[:],resident.resting[:]}) {for body in bodies {far=min(far,scene.box_distance(low,high,local(&place,body)))}}
        // In this call, in its turn as it is missing or not, or only built ahead.
        near:=f32(3)
        if member {near=now || !known && (opening || .Near in ground.marks)?0:!known?1:2}
        append(&resident.wants,Split{near,far*place.scale,rank,o,u32(i)})
    }
}

// Tile i holds no surface as its samples are now: nothing collides there.
@(private)
volume_set_empty :: proc(c:^Chunk_Tables,resident:^Terrain_Resident,source:^Resident_Source,i:int,edits:u32) {
    ground_remove(c,resident,source,i)
    ground:=slot_at(&source.grounds,i)
    ground.empty,ground.revision,ground.join=true,edits,ground.wanted
    resident.marks+=1
    resident.cover_changed=true
}

// The job that builds a tile a call wants as its samples are now: the one that
// does, or with room a new one. due: this call takes it. nil without a slot or
// memory.
@(private)
volume_start :: proc(data:^Terrain_Data,resident:^Terrain_Resident,at:^Ground_At,i:int,due,room:bool,phase:core.Phase) -> (slot:^Work_Slot,started:bool) {
    ground:=slot_at(&at.source.grounds,i)
    edits:=data_edits(at.entry,i)
    for other in data.work {
        if other.kind==.Ground && other.private && other.epoch==data.epoch && other.owner==at.owner.entity && other.id==at.source.id && other.index==i && other.version==edits && other.key.join==ground.wanted {slot=other;break}
    }
    if slot==nil {
        if room {slot=ground_slot(data)}
        if slot==nil {return}
        edges:[PIECE_EDGES_MAX]Edge_Read
        count:=0
        if ground.wanted!=0 {edges,count=owner_edges_for(resident,data,at.owner,quad_region3(&at.entry.source,&at.owner.quad,i))}
        if !work_volume(data,slot,at.entry,at.owner.entity,i,ground.wanted,phase,&at.source.join,edges[:count],owner_open(at.owner),volume_ground_region(&at.entry.source,&at.owner.quad,i),due) {return nil,false}
        started=true
    }
    slot.asked=resident.pass
    if due {slot.due=resident.pass}
    return
}

// Takes the tiles of the Volumes this call wants (volume_cover): in Play those
// of now and, in the tick of their turn, the first of the rest, waiting for
// their jobs; out of it those whose jobs ended. The next are built ahead.
@(private)
volumes_update :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,worlds:^core.Table(core.World_Transform,.Read),sources:[]scene.Source,settings:Terrain_Settings,time:core.Time,phase:core.Phase,physics:phys.Physics_Settings,problems:^core.Problems,terrains:^core.Table(Terrain,$A)) {
    pass:=resident.pass
    grounds_room(c,data,resident,resident.tiles[:],.Volume,worlds,sources,settings,physics,problems)
    wants:=resident.wants[:]
    slice.sort_by(wants,split_before)
    at:=Ground_At{}
    due:=0
    if time.playing {
        takes:=ground_turn(time)?VOLUME_TAKES:0
        for due<len(wants) && (wants[due].near==0 || wants[due].near<3 && takes>0) {
            if wants[due].near>0 {takes-=1}
            due+=1
        }
    }
    // They are taken in batches as large as the free slots, which a rollback does not repeat. In the
    // order grounds_take gives a batch, their entities are made in one order whatever the batches.
    for &want in wants[:due] {want.near,want.far=0,0}
    slice.sort_by(wants[:due],split_before)
    ahead :: #force_inline proc "contextless" (slot:^Work_Slot,pass:u32) -> bool {return slot.kind==.Ground && slot.private && slot.due!=pass}
    for k:=0;k<due; {
        want:=wants[k]
        ground_at(&at,data,resident,worlds,sources,settings,want.owner)
        // One that lost its slot of Physics_Settings waits for another.
        if !ground_member(slot_at(&at.source.grounds,want.node),pass) {k+=1;continue}
        if slot,_:=volume_start(data,resident,&at,int(want.node),true,true,phase);slot!=nil {k+=1;continue}
        if grounds_take(c,data,resident,meshes,physics,problems,terrains)>0 {continue}
        // Every slot builds ahead: one of them gives way.
        freed:=false
        for slot in data.work {if ahead(slot,pass) {ground_let_go(data,resident,slot);freed=true;break}}
        if !freed {source_memory(problems,at.owner.entity,resident.assets,at.entry.id);k+=1}
    }
    // Without workers a job runs where it is asked for: in Play, in the call that takes it.
    if !time.playing || data.jobs!=nil {
        held:=0
        for slot in data.work {held+=int(ahead(slot,pass))}
        for want in wants[due:] {
            ground_at(&at,data,resident,worlds,sources,settings,want.owner)
            slot,started:=volume_start(data,resident,&at,int(want.node),false,held<VOLUME_AHEAD_JOBS,phase)
            held+=int(started)
            if slot!=nil && !time.playing && want.near<3 && !work_pending(slot) {slot.due=pass}
        }
    }
    grounds_take(c,data,resident,meshes,physics,problems,terrains)
    // What no call wants any more, as it was read.
    for slot in data.work {if ahead(slot,pass) && slot.asked!=pass && !work_pending(slot) {ground_let_go(data,resident,slot)}}
}

// The distances a job built go to the physics, and its tile collides with them.
@(private)
volume_take :: proc(c:^Chunk_Tables,data:^Terrain_Data,resident:^Terrain_Resident,meshes:^phys.Collider_Meshes,owner:^Resident_Owner,entry:^Data_Source,source:^Resident_Source,slot:^Work_Slot,physics:phys.Physics_Settings,problems:^core.Problems) {
    i:=slot.index
    if len(slot.volume.blocks)==0 {volume_set_empty(c,resident,source,i,slot.version);return}
    mesh,made:=phys.collider_volume_give(meshes,resident.assets,&slot.volume,"terrain ground")
    if !made {source_memory(problems,owner.entity,resident.assets,entry.id);return}
    origin:=chunk_origin(&entry.source,quad_place(&entry.source,&owner.quad,i))
    if ground_stand(c,data,resident,owner,entry,source,i,.Volume,mesh,origin,true,physics,problems) && data.phase!=nil {data.phase.exact+=1}
}

// What tile i of a Volume collides with, in its own space (chunk_origin): the
// samples of its region as every piece reads them (chunk_volume_window), so it
// meets the tiles, the Volumes and the ground beside it. No blocks where its
// region holds no surface.
@(private)
volume_ground_build :: proc(s:^Source,q:^Quad,i:int,samples:^[dynamic]f32,join:Chunk_Join,out:^phys.Collider_Volume) -> bool {
    low,high:=quad_region3(s,q,i)
    grid:geom.Scalar_Grid
    shift,surface,ok:=chunk_volume_window(s,low,high,samples,&grid,join)
    if !ok || !surface {return ok}
    return phys.collider_volume_build(out,{cells=high-low,first=grid.first-shift-low,extent=grid.extent,values=grid.values,unit=s.cell,cell=s.cell})
}
