package core

import mm "mirai:std/math"

// What collides in a world, for what looks into it without knowing who
// simulates it: the arm of a camera, the feet of a rig. The library that
// simulates the world gives it (physics); without one nothing is hit.
World_Hit :: struct {
    point,normal:[3]f32,
    distance:f32,
    entity:Entity,                  // the body hit
    collider:Entity,                // the entity carrying the hit shape, or the body itself
    support:u64,                    // what was hit, whose motion what stands on it follows
    support_transform:mm.Transform, // where the support is
}

World_Fluid :: struct {current:mm.Vec3,density:f32} // m/s and kg/m3 at the point

// An active fluid volume or dry box of the world, for systems that test fluid
// containment without depending on physics (particles).
World_Fluid_Region :: struct {
    entity:Entity,
    priority:i32,     // higher wins where volumes overlap
    dry:bool,         // density 0: dry/air box carving out lower-priority fluids
    plane:bool,       // true: everything under y <= position.y (+Y normal); false: box centered at position
    position:[3]f32,  // world space: point on plane surface or box center
    extents:[3]f32,   // box half-extents (m); unused for plane
    rotation:mm.Quat, // box orientation; identity for plane
}

// Shared by the sphere casts of one frame. The first cast bounds the motion
// since the tick so all subsequent casts can search the same spatial index.
World_Sample :: struct {
    worlds:^Table(World_Transform,.Read),
    propagation:Ref(Propagation),
    alpha:f32,
    padding:f32,
    prepared:bool,
}

World_Query :: struct {
    user:rawptr,
    // The first shape a sphere of radius (a ray at 0) meets going from origin
    // along direction for length, skipping the body of ignore. mask: the
    // collision categories that stop it.
    probe:proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:Entity,mask:u32) -> (World_Hit,bool),
    // Every shape that would stop probe along the length, nearest first and none
    // hiding the next, each at its first contact: distance 0 for those the sphere
    // starts in. Full, hits keeps the nearest. Returns how many it wrote.
    probe_all:proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:Entity,mask:u32,hits:[]World_Hit) -> int,
    // Fraction of the segment a sphere can travel at the displayed poses.
    sweep_drawn:proc(
        user:rawptr,sample:^World_Sample,from,to:mm.Vec3,radius:f32,ignore:Entity,
    ) -> (f32,bool),
    support:proc(user:rawptr,id:u64) -> (mm.Transform,bool), // where a support is now; false once it is gone
    fluid:proc(user:rawptr,point:mm.Vec3) -> (World_Fluid,bool),
    // Active fluid volumes/planes and dry boxes; returns total count (writing up to len(out)) and a change stamp.
    fluids:proc(user:rawptr,out:[]World_Fluid_Region) -> (count:int,stamp:u64),
    solid:proc(user:rawptr,e:Entity) -> bool,                // e has a body
}

@(storage,shared)
World_Queries :: struct {
    ready:bool, // the simulation of this world is available
}

// The query of the world w; one that hits nothing without a library that gives it.
world_query_read :: proc(w:World_Read,queries:Ref(World_Queries)) -> World_Query {
    if queries.ptr==nil || !queries.ready || w.data==nil || w.info==nil || w.info.world_query_open==nil {return {}}
    query,_:=w.info.world_query_open(w)
    return query
}
