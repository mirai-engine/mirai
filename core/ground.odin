package core

import "mirai:std/base"
import mm "mirai:std/math"

// The ground of a world, for what stands on it or builds over it without
// knowing who makes it: foliage, navigation. The library that makes it provides
// ground_query_open and pushes where it changes (terrain); without one
// the world has no ground.

Ground_Found :: enum u8 {
    None,     // no ground covers the line
    Ground,   // the hit
    Empty,    // ground covers the line but shows no surface along it: a hole, or a stroke the editor holds
    Unloaded, // ground covers the line but is not in memory there, far from every viewer: a change announces it once it loads
}

Ground_Hit :: struct {
    point,normal:[3]f32,     // in the world
    weights:[4]u8,           // of the layers there, adding up to 255
    layers:[4]base.Asset_Id, // the material of each weight
}

Ground_Query :: struct {
    user:rawptr,
    // The highest ground along the line through each origin along down, into
    // hits and found, as long as origins. Lines near each other cost less
    // asked together.
    probe:proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]Ground_Hit,found:[]Ground_Found),
    spacing:f32,        // m between the finest samples of the ground: what samples it without missing any
    unloaded:[]mm.Aabb, // where ground is but its collision is not loaded
}

// Not shared: its one writer runs before its readers in each stage.
@(storage)
Ground_Queries :: struct {
    changed:Events(mm.Aabb),  // where its surface changed, in the world
    unloaded:Events(mm.Aabb), // where whether its collision is loaded changed (Ground_Query.unloaded)
}

// The highest ground along one line; None where no library makes it.
ground_along :: proc(q:Ground_Query,origin,down:[3]f32) -> (hit:Ground_Hit,found:Ground_Found) {
    if q.probe==nil {return}
    origins,hits,founds:=[1][3]f32{origin},[1]Ground_Hit{},[1]Ground_Found{}
    q.probe(q.user,origins[:],down,hits[:],founds[:])
    return hits[0],founds[0]
}

// The ground of the world w; one without a probe when no library makes it.
ground_query :: proc(w:World_Read,queries:Ref(Ground_Queries)) -> Ground_Query {
    if queries.ptr==nil || w.data==nil || w.info==nil || w.info.ground_query_open==nil {return {}}
    query,_:=w.info.ground_query_open(w)
    return query
}
