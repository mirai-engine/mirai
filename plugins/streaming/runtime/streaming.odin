package streaming

import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/spatial"

// The sections whose rule is Spatial load by where the players of this end
// are, with the residency of the sources (scene.resident): a section loads off
// once a source, or where its motion takes it, comes within
// scene.RESIDENT_ADMIT times its distance of its box (Scene_Reference.distance,
// or load; or the distance of the source), turns on within the share of it
// that active is of load, and turns off or drops once every source is
// scene.RESIDENT_KEEP times either away. Each end
// streams its own: the state of a Spatial section does not travel. Only what
// moved is looked at again. When sources move, include current residents
// even if the new positions and predictions are far from their boxes.
//
// Sections that take longer to load than Source.ahead looks (scene.SOURCE_PREFETCH)
// are asked for sooner: they load off around where the motion of each source
// takes it in the time the last ones took (Section_Latency), so a fast vehicle
// or a slow disk finds them there. What turns on, and what loads around a source
// that stands still, stays within the distances of the settings.

@(storage,life="setting")
Streaming_Settings :: struct {
    active:f32 `mirai:"min=0,unit=m"`, // a section turns on when a source comes this near its box
    load:f32 `mirai:"min=0,unit=m"`,   // and loads, off, this near, unless it has a distance of its own
}

STREAMING_SETTINGS_DEFAULT :: Streaming_Settings{active=40,load=80}

LATENCY_MAX :: f32(4) // s: how far ahead of a source the slowest loads have sections asked for
LATENCY_WAITS :: 16   // sections whose load is timed at once

// How long the sections of this end take from being asked for to being loaded, their turn among the others too.
Section_Latency :: struct {
    seconds:f32, // of the last ones: a slower one counts at once, faster ones bring it down little by little
    waits:[LATENCY_WAITS]Section_Wait,
}
Section_Wait :: struct {entity:core.Entity,waited:f32}

// What streaming_sections last looked at.
@(storage,life="world_host")
Streaming_Seen :: struct {
    sources:u64,    // Streaming_Sources.revision
    references:core.Seen, // the table of Scene_Reference
    worlds:core.Seen,
    settings:Streaming_Settings,
    shape:core.Shape,
    tree:spatial.Dynamic_Tree, // by reference row, with each section's own keep distance
    proxies:[dynamic]i32,
    residents,dirty:[dynamic]u64, // bits in reference order, including pending unloads
    ready:bool,
    going:bool, // it asked a loaded section to go, which scene_sections grants one a frame: it looks again at the residents
    latency:Section_Latency,
}

streaming_seen_free :: proc(seen:^Streaming_Seen) {
    spatial.dynamic_tree_destroy(&seen.tree)
    delete(seen.proxies)
    delete(seen.dirty)
    delete(seen.residents)
    seen^={}
}

@(private)
section_index :: proc(seen:^Streaming_Seen,n:int) -> bool {
    if n>0 {
        if len(seen.tree.nodes)==0 {
            if !spatial.dynamic_tree_init(&seen.tree,{proxy_capacity=n}) {return false}
        } else if !spatial.dynamic_tree_reserve(&seen.tree,n) {return false}
    }
    spatial.dynamic_tree_clear(&seen.tree)
    words:=base.bits_words(n)
    if resize(&seen.proxies,n)!=nil || resize(&seen.residents,words)!=nil ||
        resize(&seen.dirty,words)!=nil {return false}
    for &proxy in seen.proxies {proxy=spatial.NULL_NODE}
    base.bits_clear_all(seen.residents[:])
    base.bits_clear_all(seen.dirty[:])
    base.bits_set_range(seen.dirty[:],0,n)
    return true
}

// Times the section of e from here on, while there is room to.
@(private)
latency_begin :: proc "contextless" (l:^Section_Latency,e:core.Entity) {
    free:^Section_Wait
    for &wait in l.waits {
        if wait.entity==e {return}
        if wait.entity==core.NONE && free==nil {free=&wait}
    }
    if free!=nil {free^={entity=e}}
}

// A frame of the sections that are timed. One no longer wanted, or that failed, says nothing.
@(private)
latency_step :: proc(l:^Section_Latency,references:^core.Table(scene.Scene_Reference,.Read),dt:f32) {
    for &wait in l.waits {
        if wait.entity==core.NONE {continue}
        r,found:=core.get(references,wait.entity)
        if !found || r.streamed==.Unloaded || r.scene=={} || r.failed==r.scene {wait={};continue}
        if r.loaded!=r.scene {
            wait.waited+=max(dt,0)
            l.seconds=max(l.seconds,min(wait.waited,LATENCY_MAX))
            continue
        }
        l.seconds+=(min(wait.waited,LATENCY_MAX)-l.seconds)*0.25
        wait={}
    }
}

// Where the motion of the sources takes them past Source.ahead while a section loads: half of the way there
// and all of it. None when sections load within that, nor of a source that stands still.
@(private)
sources_lead :: proc "contextless" (sources:^scene.Streaming_Sources,latency:f32,lead:^scene.Streaming_Sources) {
    lead.count=0
    further:=min(latency,LATENCY_MAX)-scene.SOURCE_PREFETCH
    if !(further>0) {return}
    for source in sources.items[:clamp(sources.count,0,scene.SOURCES_MAX)] {
        way:=(source.ahead-source.position)*(further/scene.SOURCE_PREFETCH)
        if !(linalg.length2(way)>scene.SOURCE_MOVE*scene.SOURCE_MOVE) {continue}
        lead.items[lead.count]={source.ahead+0.5*way,source.ahead+way,source.distance}
        lead.count+=1
    }
}

@(step="frame",loops="game editor",after="scene_sources",before="scene_sections")
streaming_sections :: proc(sources:core.Ref(scene.Streaming_Sources),references:^core.Table(scene.Scene_Reference,.Read),worlds:^core.Table(core.World_Transform,.Read),settings:core.Ref(Streaming_Settings),seen:^Streaming_Seen,requests:^scene.Section_Requests,frame:core.Frame_Time) {
    latency_step(&seen.latency,references,frame.dt)
    s:=settings.ptr!=nil?settings.ptr^:STREAMING_SETTINGS_DEFAULT
    if sources.ptr==nil || s.load<=0 {return}
    moved:=core.changes(worlds,&seen.worlds)
    edited:=core.changes(references,&seen.references)
    n:=core.count(references)
    reshape:=core.reshaped(references,&seen.shape)
    rebuild:=!seen.ready || reshape || edited.all || moved.all || s!=seen.settings
    travel:=sources.ptr.revision!=seen.sources || seen.going
    if !rebuild && !travel && !moved.written && !edited.written && len(moved.gone)==0 {return}
    keep:=scene.RESIDENT_KEEP*max(1,s.active/s.load)
    lead:scene.Streaming_Sources
    sources_lead(sources.ptr,seen.latency.seconds,&lead)
    seen.sources,seen.settings,seen.going=sources.ptr.revision,s,false
    if rebuild {seen.ready=section_index(seen,n)}
    if !rebuild {
        base.bits_clear_all(seen.dirty[:])
        for row in core.each_changed(references,&edited) {base.bits_set(seen.dirty[:],row)}
        for e in moved.gone {
            if row:=core.row_of(references,e);row>=0 {base.bits_set(seen.dirty[:],row)}
        }
        for at in core.each_changed(worlds,&moved) {
            row:=core.row_of(references,core.entity_at(worlds,at))
            if row>=0 {base.bits_set(seen.dirty[:],row)}
        }
    }
    // Refit changed rows before querying the new sources. A streamed-state
    // edit alone leaves the proxy where it is.
    changed:=base.bits_iterator(seen.dirty[:])
    for row in base.bits_iterate(&changed) {
        if !seen.ready {break}
        ref:=core.at(references,row)
        world,placed:=core.get(worlds,core.entity_at(references,row))
        proxy:=&seen.proxies[row]
        base.bits_clear(seen.residents[:],row)
        if !placed || ref.rule!=.Spatial {
            spatial.dynamic_tree_remove(&seen.tree,proxy^)
            proxy^=spatial.NULL_NODE
            continue
        }
        if ref.streamed!=.Unloaded {base.bits_set(seen.residents[:],row)}
        radius:=linalg.length(ref.extents*linalg.abs(world.scale))
        load:=ref.distance>0?ref.distance:s.load
        // Round out at large coordinates too, where SOURCE_MOVE may be below one ulp.
        reach:=radius+scene.SOURCE_MOVE+keep*load
        extent:=[3]f32{reach,reach,reach}+linalg.abs(world.position)*1e-6+reach*1e-6
        box:=mm.Aabb{world.position-extent,world.position+extent}
        if proxy^==spatial.NULL_NODE {
            proxy^,_=spatial.dynamic_tree_insert(&seen.tree,box,u64(row))
        } else if seen.tree.nodes[proxy^].aabb!=box {
            spatial.dynamic_tree_move(&seen.tree,proxy^,box)
        }
    }
    if travel && !rebuild {
        base.bits_or(seen.dirty[:],seen.dirty[:],seen.residents[:])
        for set in ([2]^scene.Streaming_Sources{sources.ptr,&lead}) {
            for source in set.items[:clamp(set.count,0,scene.SOURCES_MAX)] {
                // A source override may exceed any individual section distance.
                r:=max(source.distance,0)*keep*1.000001
                for point,i in ([2][3]f32{source.position,source.ahead}) {
                    if i==1 && point==source.position {continue}
                    query:=spatial.dynamic_tree_query(&seen.tree,{point-r,point+r})
                    for _,row in spatial.tree_query_next(&query) {base.bits_set(seen.dirty[:],int(row))}
                }
            }
        }
    }
    // Without memory, evaluate the full table and retry the index next frame.
    candidates:=base.bits_iterator(seen.dirty[:])
    for row:=0;row<n;row+=1 {
        if seen.ready {
            next,ok:=base.bits_iterate(&candidates)
            if !ok {break}
            row=next
        }
        reference:=core.at(references,row)
        if reference.rule!=.Spatial {continue}
        e:=core.entity_at(references,row)
        world,placed:=core.get(worlds,e)
        if !placed {continue}
        pose:=world.transform
        load:=reference.distance>0?reference.distance:s.load
        half:=reference.extents*linalg.abs(pose.scale)
        want:=scene.Section_State.Unloaded
        placed_at:=mm.transform_matrix({pose.position,pose.rotation,{1,1,1}})
        if within_reach(sources.ptr,pose.position,linalg.length(half),load,keep) {
            near:=scene.sources_near(sources.ptr,placed_at,load)
            nearest:=scene.box_near(&near,-half,half)
            switch {
            case s.active>0 && scene.resident(nearest*s.load/s.active,reference.streamed==.Active): want=.Active
            case scene.resident(nearest,reference.streamed!=.Unloaded):                             want=.Loaded
            }
        }
        if want==.Unloaded && lead.count>0 && within_reach(&lead,pose.position,linalg.length(half),load,keep) {
            near:=scene.sources_near(&lead,placed_at,load)
            if scene.resident(scene.box_near(&near,-half,half),reference.streamed!=.Unloaded) {want=.Loaded}
        }
        if want==reference.streamed {continue}
        if reference.streamed==.Unloaded && reference.loaded!=reference.scene {latency_begin(&seen.latency,e)}
        seen.going||=want==.Unloaded && reference.loaded!={}
        scene.section_stream(requests,e,want)
    }
}

// Outside the enclosing sphere even at the larger keep distance, neither
// the current point nor the prediction can keep the oriented box resident.
@(private)
within_reach :: proc "contextless" (sources:^scene.Streaming_Sources,center:[3]f32,radius,load,keep:f32) -> bool {
    for source in sources.items[:clamp(sources.count,0,scene.SOURCES_MAX)] {
        // Leave a source movement step to the exact test at rounding boundaries.
        reach:=radius+scene.SOURCE_MOVE+keep*(source.distance>0?source.distance:load)
        a,b:=center-source.position,center-source.ahead
        if min(linalg.dot(a,a),linalg.dot(b,b))<=reach*reach {return true}
    }
    return false
}

// Where each entity that moves was last found to hang, and what it looked at. It goes back with
// the World, for a rollback to look again at what moved since; all of it follows from the tables,
// so a tick run again may find more of it again and the state of the World is the same.
@(storage)
Streaming_Crossings :: struct {
    homes:[dynamic]Home `mirai:"transient"`, // by entity index
    hierarchy:u64 `mirai:"transient"`, // the version of the hierarchy the homes are of
    references:core.Seen, // the table of Scene_Reference it looked at
    worlds:core.Seen,
    boxes:scene.Section_Boxes `mirai:"transient"`, // of the sections, as of references and worlds
    holding:[dynamic]scene.Section_Box `mirai:"transient"`, // the boxes that hold a point, while one is looked at
}

// The section an entity hangs in, unless it moves with something that moves.
Home :: struct {entity,section:core.Entity}

// What moves out of the box of its section (a crate, a vehicle, an NPC) hangs
// from the section on whose box holds it, or from the root, where it is:
// dropping a section does not take what already left it. It stops being of
// the scene it came from, which leaves a tombstone of it when it is dropped.
// What roams (scene.Roaming) and hangs from the root, on or off, hangs again
// from a section that is loaded and on where it is. Only what moved, or what
// a section that changed may hold, is looked at, and where each hangs is
// looked up again only when the hierarchy or a section changed.
//
// The other step that writes Parent is inp.input_mounts, which hangs a rider
// from its mount and marks it core.Carried: the Parent of what is carried is
// its own. This step reads Carried, so it runs after it (stage intent after
// input), and touches no carried entity, even on the tick it mounts.
@(step="fixed",stage="intent")
streaming_crossings :: proc(
    motions:^core.Table(core.Motion,.Read),references:^core.Table(scene.Scene_Reference,.Read),worlds:^core.Table(core.World_Transform,.Read),roaming:^core.Table(scene.Roaming,.Read),
    carried:^core.Table(core.Carried,.Read),
    hierarchy:core.Ref(core.Hierarchy),parents:^core.Table(core.Parent),transforms:^core.Table(core.Transform),places:^core.Places,members:^core.Table(scene.Section_Member),
    crossings:^Streaming_Crossings,problems:^core.Problems,
) {
    // With no sections, motion cannot cross a boundary. Revisit every mover when a section arrives.
    if core.count(references)==0 {
        clear(&crossings.homes);clear(&crossings.holding)
        crossings.worlds,crossings.references={},{}
        return
    }
    moved:=core.changes(worlds,&crossings.worlds)
    sections:=core.touched(references,&crossings.references)
    if sections || hierarchy.ptr.version!=crossings.hierarchy {
        clear(&crossings.homes)
        crossings.hierarchy=hierarchy.ptr.version
    }
    if !moved.written && !sections {return}
    // The boxes follow the references and where they are.
    reshaped:=sections || moved.all
    if !reshaped && moved.written {
        for row in 0..<core.count(references) {
            at:=core.row_of(worlds,core.entity_at(references,row))
            if at>=0 && core.changed(worlds,moved,at) {reshaped=true;break}
        }
    }
    if reshaped && !scene.section_boxes_build(&crossings.boxes,references,worlds) {
        core.report(problems,core.NONE,"streaming.memory","out of memory to find the boxes of the sections; what moves stays in the section it hangs from: free memory")
    }
    for row in 0..<core.count(motions) {
        if !core.at(motions,row).awake {continue}
        e:=core.entity_at(motions,row)
        at:=core.row_of(worlds,e)
        if at<0 || !core.changed(worlds,moved,at) || core.has(carried,e) {continue}
        index:=core.entity_index(e)
        if index>=len(crossings.homes) && resize(&crossings.homes,index+1)!=nil {
            core.report(problems,e,"streaming.memory","out of memory to follow what moves between sections; this entity stays in the section it hangs from: free memory")
            continue
        }
        if crossings.homes[index].entity!=e {
            section:=core.NONE
            for up:=core.parent_of(hierarchy,e);up!=core.NONE;up=core.parent_of(hierarchy,up) {
                if core.has(references,up) {section=up;break}
                if core.has(motions,up) {break}
            }
            crossings.homes[index]={e,section}
        }
        section:=crossings.homes[index].section
        if section==core.NONE {continue}
        reference,_:=core.get(references,section)
        home,placed:=core.get(worlds,section)
        if !placed || reference.extents=={} || scene.section_holds(reference,home.transform,core.at(worlds,at).position) {continue}
        if !crossing_hang(crossings,worlds,hierarchy,parents,transforms,places,e,at,section,problems) {continue}
        core.remove(members,e)
        crossings.homes[index]={}
    }
    // What roams from the root, its rows on or off.
    t:=core.raw(roaming)
    for row in 0..<core.raw_count(t) {
        e:=t.entities[row]
        at:=core.row_of(worlds,e)
        if at<0 || core.raw_row(core.raw(parents),e)>=0 || core.has(carried,e) || !sections && !core.changed(worlds,moved,at) {continue}
        crossing_hang(crossings,worlds,hierarchy,parents,transforms,places,e,at,core.NONE,problems,false)
    }
}

// Hangs e where it is from an active section whose box holds it, or from the
// root when root is true. The Transform owner applies a queued place this tick.
@(private)
crossing_hang :: proc(crossings:^Streaming_Crossings,worlds:^core.Table(core.World_Transform,.Read),hierarchy:core.Ref(core.Hierarchy),parents:^core.Table(core.Parent),transforms:^core.Table(core.Transform),places:^core.Places,e:core.Entity,at:int,from:core.Entity,problems:^core.Problems,root:=true) -> (hung:bool) {
    target:=core.NONE
    target_pose:=mm.TRANSFORM_IDENTITY
    clear(&crossings.holding)
    scene.section_boxes_at(&crossings.boxes,core.at(worlds,at).position,&crossings.holding)
    for box in crossings.holding {
        if box.entity==from || box.reference.loaded=={} || scene.section_state(box.reference)!=.Active {continue}
        target,target_pose=box.entity,box.pose
        break
    }
    if target==core.NONE && !root {return false}
    pose:=core.at(worlds,at).transform
    local:=mm.transform_relative(pose,target_pose) or_return
    current:=core.get(transforms,e) or_return
    owner:=core.owner(transforms,e)
    if owner!=0 && current.scale!=local.scale {
        core.report(problems,e,"streaming.scale",
            "a section crossing would rescale a body whose Transform is owned; use matching section scales to let it change sections")
        return false
    }
    if target==core.NONE {
        core.remove(parents,e)
    } else {
        last:i32=-1
        for child:=core.first_child(hierarchy,target);child!=core.NONE;child=core.next_sibling(hierarchy,child) {
            if p,has:=core.get(parents,child);has {last=max(last,p.order)}
        }
        if !core.add(parents,e,core.Parent{target,last+1}) {return false}
    }
    if row:=core.free(transforms,e);row!=nil {
        row^=core.from_math(local)
        return true
    }
    return core.place({transforms=transforms,parents=core.read(parents),places=places},e,pose.position,pose.rotation)

}
