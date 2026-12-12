package streaming

import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import mm "mirai:std/math"

// The sections whose rule is Spatial load by where the players of this end
// are, with the residency of the sources (scene.resident): a section loads off
// once a source, or where its motion takes it, comes within
// scene.RESIDENT_ADMIT times its distance of its box (Scene_Reference.distance,
// or load; or the distance of the source), turns on within the share of it
// that active is of load, and turns off or drops once every source is
// scene.RESIDENT_KEEP times either away. Each end
// streams its own: the state of a Spatial section does not travel. Only what
// moved is looked at again: all of them when the sources moved, one whose
// box moved otherwise.

@(storage,setting)
Streaming_Settings :: struct {
    active:f32 `mirai:"min=0,unit=m"`, // a section turns on when a source comes this near its box
    load:f32 `mirai:"min=0,unit=m"`,   // and loads, off, this near, unless it has a distance of its own
}

STREAMING_SETTINGS_DEFAULT :: Streaming_Settings{active=40,load=80}

// What streaming_sections last looked at.
@(storage)
Streaming_Seen :: struct {
    sources:u64,    // Streaming_Sources.revision
    references:core.Seen, // the table of Scene_Reference
    worlds:core.Seen,
    settings:Streaming_Settings,
}

@(step="frame",loops="game editor",after="scene_sources",before="scene_sections")
streaming_sections :: proc(sources:core.Ref(scene.Streaming_Sources),references:^core.Table(scene.Scene_Reference,.Read),worlds:^core.Table(core.World_Transform,.Read),settings:core.Ref(Streaming_Settings),seen:^Streaming_Seen,requests:^scene.Section_Requests) {
    s:=settings.ptr!=nil?settings.ptr^:STREAMING_SETTINGS_DEFAULT
    if sources.ptr==nil || s.load<=0 {return}
    moved:=core.changes(worlds,&seen.worlds)
    edited:=core.changes(references,&seen.references)
    all:=edited.all || moved.all || sources.ptr.revision!=seen.sources || s!=seen.settings
    if !all && !moved.written && !edited.written {return}
    keep:=scene.RESIDENT_KEEP*max(1,s.active/s.load)
    seen.sources,seen.settings=sources.ptr.revision,s
    for row in 0..<core.count(references) {
        reference:=core.at(references,row)
        if reference.rule!=.Spatial {continue}
        e:=core.entity_at(references,row)
        at:=core.row_of(worlds,e)
        if at<0 || !all && !core.changed(references,edited,row) && !core.changed(worlds,moved,at) {continue}
        pose:=core.at(worlds,at).transform
        load:=reference.distance>0?reference.distance:s.load
        half:=reference.extents*linalg.abs(pose.scale)
        want:=scene.Section_State.Unloaded
        if within_reach(sources.ptr,pose.position,linalg.length(half),load,keep) {
            near:=scene.sources_near(sources.ptr,mm.transform_matrix({pose.position,pose.rotation,{1,1,1}}),load)
            nearest:=scene.box_near(&near,-half,half)
            switch {
            case s.active>0 && scene.resident(nearest*s.load/s.active,reference.streamed==.Active): want=.Active
            case scene.resident(nearest,reference.streamed!=.Unloaded):                             want=.Loaded
            }
        }
        if want!=reference.streamed {scene.section_stream(requests,e,want)}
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

// Where each entity that moves was last found to hang, and what it looked at.
@(storage)
Streaming_Crossings :: struct {
    homes:[dynamic]Home, // by entity index
    hierarchy:u64,       // the version of the hierarchy the homes are of
    references:core.Seen, // the table of Scene_Reference it looked at
    worlds:core.Seen,
    boxes:scene.Section_Boxes, // of the sections, as of references and worlds
    holding:[dynamic]scene.Section_Box, // the boxes that hold a point, while one is looked at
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
// looked up again only when the hierarchy changed.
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
    if hierarchy.ptr.version!=crossings.hierarchy {
        clear(&crossings.homes)
        crossings.hierarchy=hierarchy.ptr.version
    }
    moved:=core.changes(worlds,&crossings.worlds)
    sections:=core.touched(references,&crossings.references)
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
