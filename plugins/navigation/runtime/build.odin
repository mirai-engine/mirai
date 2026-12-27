package navigation

import "base:runtime"
import "core:math"
import "core:mem"
import "core:math/linalg"
import "core:time"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/ai"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// Builds the tiles of every class where their input changed: the static
// collision (from the change log of the physics), the Nav_Area boxes and the
// bounds. The input of a tile is gathered here, hashed, and built by a job
// when it differs from what the tile was built from; the job's tile is
// published in a later tick if nothing marked the tile again meanwhile. The
// zones of the classes of the air go the same way, from the collision and
// the bounds of the air. Where only sections that are away are, the tiles and
// zones go; each section that loads puts back the tiles and zones of
// its .navmesh, and those still missing build. In a run, those that read only
// where the terrain is not loaded go too, and come back from the bakes of the
// world when it loads. The coarse graph of a section here is made again once
// its tiles, or its zones for a class of a volume, settle with other hashes
// than it was made from. A tile marked only by an area or an obstacle is
// built again from the heightfield its last build kept (Tile_Field), without
// its collision: carving costs no gathering and no voxels.

NAV_CHECKS_PER_TICK :: 64      // tiles gathered and hashed in a tick, built or not
NAV_TICK_TRIANGLES :: 1<<14    // of the input of those tiles; past them the rest wait for the next tick
NAV_BOUNDS_HOLD :: f32(2)      // m the box of the collision may be inside the bounds made from it
NAV_CHANGES_PER_READ :: 256
NAV_TRIANGLES_MAX :: 1<<20     // of the input of one tile
NAV_COARSE_EXPANDED :: 256     // nodes the searches of the ways of a region of the coarse graph expand in a tick
NAV_FIELDS :: 64               // tiles whose heightfield is kept to build them again when an area or an obstacle changes on them
// Minimum age of a background tile build when it can be published.
NAV_BUILD_TICKS :: 4

// What the application keeps to build the meshes of a world: the jobs and
// what the build tracks of the world. None of it is the state of the world.
@(storage,life="world_host",replay_driver)
Navigation_Builds :: struct {
    using tracking:Build_Tracking,
    replay:^Build_Replay,
    checks:[core.CHECK_TICKS]^Build_Replay,
    replaying,recording:bool,
    builds:[dynamic]^Build,
    carve:Build,
    app:^host.App,
    files:[dynamic]^Bake_File,
    boxes:[NAV_CHANGES_PER_READ]mm.Aabb,
    seen:[dynamic]bool,   // scratch of the looks: the entries still there
    fields:[dynamic]Tile_Field, // the heightfields kept, at most NAV_FIELDS: the one unused longest gives its place
    fields_clock:u64,

}

Bake_Version :: struct {id:base.Asset_Id,stamp:host.File_Stamp}

Build_Tracking :: struct {
    using state:Build_State,
    areas:core.Entity_Map(Area_Seen), // each Nav_Area as it was at the last look
    links:core.Entity_Map(Link_Seen), // each Nav_Link as it was put in the meshes
    obstacles:core.Entity_Map(Area_Seen), // each Nav_Obstacle as it was at the last look
    bounds:[dynamic]mm.Aabb,         // of the Nav_Bounds at the last look; empty: the static collision
    air:[dynamic]mm.Aabb,            // of the Nav_Bounds of the air at the last look
    water:[dynamic]mm.Aabb,          // of the water of the Fluid rows at the last look, a plane within the bounds
    dry:[dynamic]mm.Aabb,            // of their dry boxes
    sections:Nav_Sections,           // of this tick
    away:[dynamic]mm.Aabb,           // the boxes away at the last look
    bakes:[dynamic]Bake_Version, // sidecars of the root and active sections
    query:ai.Nav_Query,                  // that finds the ways of the coarse graph
    volume_query:ai.Nav_Volume_Query,    // through the volumes
    region:ai.Nav_Coarse_Build,          // the region of the coarse graph on its way
    // By class, the tiles and zones that went in a run where the terrain is not loaded, with the
    // hash of the one each had (0: none), to read again from the bakes.
    paged:[NAV_CLASS_CAPACITY]base.Hash_Map(u64),
    evicted:[NAV_CLASS_CAPACITY][dynamic]u64, // marks outside the removal radius with a bake to try
}

@(private)
Build_State :: struct {
    uid:u64,          // of the Navigation the builds and the tracking below are for
    next_uid:u64,
    cursor:phys.Static_Cursor,
    bounds_held:bool,                // they are of the static collision
    resident:scene.Simulation_Sources, // in a run, the sources of the navigation with their reach: empty, everything builds (residency_gather)
    // A look of the marks with a reach that found none to build, which is not made again while the
    // reach, the marks (Class_Mesh.marked) and what the ground holds back stay: the marks out of the reach wait.
    idle:struct {looked:bool,marked:u64},
    trimmed:struct {revision:u64,remove:f32,held:bool,paths:core.Seen},
    sections_seen:u64,               // the hash of the sections at the last look
    bake_root:base.Asset_Id,
    bake_registry:u64,
    bakes_seen:core.Seen,
    bakes_waiting:bool, // a sidecar was still opening, or had no memory, at the last look
    coarse_revision,coarse_sections:u64, // what the coarse graph was last checked against
    region_busy:bool,
    region_class:int,
    region_sections:u64,                 // the hash of the sections it began with
    // What each look last saw of its tables: a tick that changed none of them skips it.
    bounds_seen,areas_seen,obstacles_seen,links_seen:[5]core.Seen,
    bounds_unloaded:u64,  // Unloaded.revision the bounds were last made with
    obstacle_colliders:core.Seen,
    settling:int,         // obstacles that are not blocking yet
    unloaded:u64,         // advances with each tick the unloaded ground changed in (core.Ground_Queries.unloaded)
    unloaded_seen:u64,    // Unloaded.revision the marks waiting for it were last looked at with
    paged_seen:u64,       // the revision of the unloaded ground and whether the world ran when they were last looked at
    sections_tables:[3]core.Seen, // what the sections were last gathered from
    looked:u64,           // rows, marks and builds the build went through so far: a tick with nothing to do adds none
    // Who asks for the meshes of each space (demand_update): the classes of a space nothing asks
    // for keep their marks and start no build, and what they have built stays.
    demand:[Nav_Space]Nav_Demands,
    demand_agents:bit_set[Nav_Space;u8], // the spaces the Nav_Agent rows move in, at the last look
    demand_shapes:[5]core.Shape,         // the rows that look was made of
    asked_until:[Nav_Space]u64,          // in ticks, per space: the game (nav_want, nav_rebuild) asks until then
    tools_until:u64,                     // in ticks: the tools (builds_want) ask until then
    tools:bool,                          // a tool asked since the last tick
    ticks:u64,            // that published: the clock of Build.due
}

// The heightfield a tile was last built from, with what it was made of: a
// build that only an area or an obstacle asked for starts from it.
@(private)
Tile_Field :: struct {
    field:ai.Nav_Tile_Field,
    class:int,
    coord:[2]i32,
    geometry:u64,  // the hash of the config and the triangles it was made from
    low,high:f32,  // the heights its collision was read between
    used:u64,      // fields_clock when it was kept or last built from
}

// Whether a table of boxes in the frame of their entities, the poses that
// place them or the Volumes that size them (when there are) changed since
// seen, which it moves to now.
@(private)
boxes_touched :: proc "contextless" (rows:^core.Table($T,.Read),volumes:^core.Table(volume.Volume,.Read),splines:^core.Table(volume.Spline,.Read),transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),seen:^[5]core.Seen) -> bool {
    return core.touched(rows,&seen[0]) | core.touched(transforms,&seen[1]) | core.touched(parents,&seen[2]) | core.touched(volumes,&seen[3]) | core.touched(splines,&seen[4])
}

// The upright prism the Volume of e covers placed at pose, as the navigation
// marks it: a box by its corners, a round one by the octagon around it, an
// outline by the loop of its points. False
// without a Volume or for one without an end, a plane or the whole world,
// which no navmesh can bound.
@(private)
volume_prism :: proc(volumes:^core.Table(volume.Volume,$A),splines:^core.Table(volume.Spline,.Read),e:core.Entity,pose:mm.Transform,area:u8) -> (box:mm.Aabb,prism:ai.Nav_Area_Volume,ok:bool) {
    v,found:=core.get(volumes,e)
    outline:=volume.spline_outline(splines,e)
    if !found || !volume.valid(v,pose,outline) {return}
    box=volume.bounds(v,pose,outline)
    #partial switch v.shape {
    case .Outline:
        for p,i in outline {
            q:=pose.position+mm.quat_rotate(pose.rotation,mm.Vec3{p.position.x*pose.scale.x,0,p.position.z*pose.scale.z})
            prism.points[i]={q.x,q.z}
        }
        prism.count=u8(len(outline))

    case .Box:
        // Upright, turned only by the yaw the rotation gives its corners.
        h:=v.extents*pose.scale
        box=mm.AABB_EMPTY
        signs:=[4][2]f32{{-1,-1},{1,-1},{1,1},{-1,1}}
        for sign,i in signs {
            p:=pose.position+mm.quat_rotate(pose.rotation,mm.Vec3{sign.x*h.x,0,sign.y*h.z})
            prism.points[i]={p.x,p.z}
            box=mm.aabb_add_point(box,p-{0,h.y,0})
            box=mm.aabb_add_point(box,p+{0,h.y,0})
        }
        // Counter-clockwise on (x, z up) whatever the turn: a mirror would wind them the other way.
        c:=prism.points
        if (c[1].x-c[0].x)*(c[2].y-c[0].y)-(c[1].y-c[0].y)*(c[2].x-c[0].x)<0 {prism.points[1],prism.points[3]=c[3],c[1]}
        prism.count=4
    case .Sphere,.Capsule,.Cylinder,.Cone:
        // Around its box, which a leaning one is longer along one way than the other.
        half:=0.5*(box.max-box.min)/math.cos(f32(math.PI/8))
        for &point,k in prism.points[:8] {
            turn:=(f32(k)+0.5)*math.PI/4
            point={pose.position.x+half.x*math.cos(turn),pose.position.z+half.z*math.sin(turn)}
        }
        prism.count=8
    case:
        return
    }
    prism.area,prism.min_y,prism.max_y=area,box.min.y,box.max.y
    return box,prism,true
}

@(private)
obstacle_prism :: proc(
    volumes:^core.Table(volume.Volume,.Read),splines:^core.Table(volume.Spline,.Read),
    physics:core.Ref(phys.Physics_State),e:core.Entity,pose:mm.Transform,
) -> (box:mm.Aabb,prism:ai.Nav_Area_Volume,ok:bool) {
    if core.has(volumes,e) {return volume_prism(volumes,splines,e,pose,ai.NAV_AREA_BLOCKED)}
    box,ok=phys.collider_bounds(physics,e)
    if !ok {return}
    lo,hi:=box.min,box.max
    prism={count=4,area=ai.NAV_AREA_BLOCKED,min_y=lo.y,max_y=hi.y}
    prism.points[0],prism.points[1],prism.points[2],prism.points[3]=
        {lo.x,lo.z},{hi.x,lo.z},{hi.x,hi.z},{lo.x,hi.z}
    return
}

@(private)
prism_missing :: proc(problems:^core.Problems,e:core.Entity,what:string) {
    core.report(problems,e,"navigation.volume","its %s has no Volume with an end, so the navigation does not see it: give its entity a Volume of shape Box, Sphere, Capsule, Cylinder, Cone or Outline (volume.box, volume.sphere, volume.capsule, volume.cylinder, volume.cone, volume.outline with a Spline)",what)
}

@(private)
seen_reset :: proc(b:^Navigation_Builds,count:int,problems:^core.Problems) -> (seen:[]bool,enough:bool) {
    if resize(&b.seen,count)!=nil {
        core.report(problems,core.NONE,"navigation.memory","No memory to look at %d areas, obstacles or links of the navigation: they are looked at again in the next tick; free memory",count)
        return nil,false
    }
    for &s in b.seen {s=false}
    return b.seen[:],true
}

// Where tiles and zones are made: the bounds of the surface, those of the air,
// and the water with the dry boxes taken out of it.
@(private)
Limits :: struct {surface,air,water,dry:[]mm.Aabb}

// The boxes the zones of a class of a volume fill.
@(private)
limits_of :: proc "contextless" (c:^Class_Mesh,limits:Limits) -> []mm.Aabb {return limits.water if c.class.space==.Water else limits.air}

// The box of where meshes of the surface are made: that of the Nav_Bounds or, without any, of the static
// collision. Empty while nothing asks for meshes.
nav_bounds :: proc "contextless" (builds:core.Ref(Navigation_Builds)) -> mm.Aabb {
    box:=mm.AABB_EMPTY
    if builds.ptr!=nil {for bound in builds.bounds {box=mm.aabb_merge(box,bound)}}
    return box
}

@(private)
Area_Seen :: struct {
    box:mm.Aabb,
    volume:ai.Nav_Area_Volume,
    still:f32,   // s an obstacle has not moved
    blocks:bool, // an obstacle that settled: its volume is in the builds
    instant:bool,
}

Build_Stats :: struct {
    built,emptied,unchanged,discarded:u64, // tiles
    carved:u64,                            // of those built, from the heightfield kept and not from the collision
    failed:u64,                            // builds that did not finish: input too large, no memory
    overflowed:u64,                        // tiles whose input did not all fit
    dropped:u64,                           // tiles and zones that went with their sections, or in a run with the terrain not loaded
    regions:u64,                           // regions of the coarse graph made
}

// One tile on its way: the job owns it while counter is pending.
@(private)
Build :: struct {
    ticket:host.Content_Job,
    busy:bool,
    due:u64, // earliest tick that can publish it
    using outcome:Build_Outcome,
    config:ai.Nav_Build_Config,
    vertices:[dynamic]mm.Vec3,
    indices:[dynamic]u32,
    volumes:[dynamic]ai.Nav_Area_Volume,
    scratch:ai.Nav_Build_Scratch,
    scratch_ready:bool,
    // A zone of the air, instead of a tile.
    volume_config:ai.Nav_Volume_Config,
    spaces:[dynamic]mm.Aabb,
    holes:[dynamic]mm.Aabb,
    volume_scratch:ai.Nav_Volume_Scratch,
    volume_scratch_ready:bool,
    ns:i64, // what its job took
    // The heightfield of the tile: kept by a build from the collision, or the one it builds from.
    field:ai.Nav_Tile_Field,
    geometry:u64,
    low,high:f32,
}

@(private)
Build_Outcome :: struct {
    class:int,
    coord:[2]i32,
    stamp:u32,
    uid:u64,
    hash:u64,
    result:ai.Nav_Tile_Data,
    status:ai.Nav_Build_Status,
    air:bool,
    zone:[3]i32,
    zone_result:ai.Nav_Volume_Data,
    from_field:bool,
}

navigation_builds_free :: proc(b:^Navigation_Builds) {
    for build in b.builds {
        // A job may still write it.
        host.content_cancel(&build.ticket)
        build_release(build)
        free(build)
    }
    delete(b.builds)
    for file in b.files {
        host.content_file_free(&file.input)
        if file.open {asset.asset_close(&file.asset)}
        free(file,runtime.heap_allocator())
    }
    delete(b.files)
    build_release(&b.carve)
    tracking_free(&b.tracking)
    for r in b.checks {
        if r==nil {continue}
        replay_clear(r)
        delete(r.published)
        tracking_free(&r.before)
        build_release(&r.gather)
        free(r)
    }
    delete(b.seen)
    fields_clear(b)
    delete(b.fields)
    b^={}
}

@(private)
tracking_free :: proc(b:^Build_Tracking) {
    core.entity_map_destroy(&b.areas)
    core.entity_map_destroy(&b.links)
    core.entity_map_destroy(&b.obstacles)
    delete(b.bakes)
    for &paged in b.paged {base.hash_map_destroy(&paged)}
    for &keys in b.evicted {delete(keys)}
    ai.nav_query_destroy(&b.query)
    ai.nav_volume_query_destroy(&b.volume_query)
    ai.nav_coarse_build_destroy(&b.region)
    delete(b.bounds)
    sections_free(&b.sections)
    delete(b.away)
    delete(b.air);delete(b.water);delete(b.dry)
}

@(private)
build_release :: proc(build:^Build) {
    delete(build.vertices);delete(build.indices);delete(build.volumes);delete(build.spaces);delete(build.holes)
    ai.nav_build_scratch_destroy(&build.scratch)
    ai.nav_volume_scratch_destroy(&build.volume_scratch)
    ai.nav_tile_data_free(&build.result)
    ai.nav_volume_data_free(&build.zone_result)
    ai.nav_tile_field_free(&build.field)
}

@(private)
fields_clear :: proc(b:^Navigation_Builds) {
    for &kept in b.fields {ai.nav_tile_field_free(&kept.field)}
    clear(&b.fields)
}

// The heightfield kept of a tile, when it was made of the collision between those heights.
@(private)
field_find :: proc(b:^Navigation_Builds,class:int,coord:[2]i32,low,high:f32) -> ^Tile_Field {
    for &kept in b.fields {
        if kept.class==class && kept.coord==coord {return &kept if kept.low==low && kept.high==high else nil}
    }
    return nil
}

@(private)
field_drop :: proc(b:^Navigation_Builds,class:int,coord:[2]i32) {
    for &kept,i in b.fields {
        if kept.class!=class || kept.coord!=coord {continue}
        ai.nav_tile_field_free(&kept.field)
        unordered_remove(&b.fields,i)
        return
    }
}

// Keeps the heightfield a build made from the collision, taking it from the
// build: in the place of the one of its tile, in a free one, or in that of
// the one unused longest.
@(private)
field_keep :: proc(b:^Navigation_Builds,build:^Build) {
    b.fields_clock+=1
    kept:=Tile_Field{field=build.field,class=build.class,coord=build.coord,geometry=build.geometry,low=build.low,high=build.high,used=b.fields_clock}
    at:=-1
    for &old,i in b.fields {
        if old.class==build.class && old.coord==build.coord {at=i;break}
        if len(b.fields)>=NAV_FIELDS && (at<0 || old.used<b.fields[at].used) {at=i}
    }
    if at<0 {
        if _,error:=append(&b.fields,kept);error!=nil {return}
    } else {
        ai.nav_tile_field_free(&b.fields[at].field)
        b.fields[at]=kept
    }
    build.field={}
}

// The voxels of a class whose size is automatic, in m.
NAV_CELL_LEAST :: f32(0.05)
NAV_CELL_MOST :: f32(0.3)
NAV_CELL_HEIGHT_MOST :: f32(0.2)

// How a class is built.
class_config :: proc "contextless" (settings:^Navigation_Settings,class:Nav_Class) -> ai.Nav_Build_Config {
    // Two voxels across the radius hold its outline, and three up a step tell it from a wall.
    cs:=settings.cell_size if settings.cell_size>0 else clamp(class.radius/2,NAV_CELL_LEAST,NAV_CELL_MOST)
    ch:=settings.cell_height if settings.cell_height>0 else (clamp(class.climb/3,NAV_CELL_LEAST,NAV_CELL_HEIGHT_MOST) if class.climb>0 else 0.1)
    return {
        tile_size=settings.tile_cells if settings.tile_cells>0 else 64,
        cell_size=cs,cell_height=ch,
        agent_radius=class.radius,agent_height=class.height,agent_climb=class.climb,agent_max_slope=class.max_slope,
        min_region_area=64,merge_region_area=400,
        max_edge_length=40*cs,max_edge_error=1.3*cs,
        detail_sample_distance=6*cs,detail_max_error=ch,
    }
}

// How a class of the air or the water is built: voxels of a quarter of its thinner
// extent, and zones of 64 of them a side.
volume_config :: proc "contextless" (class:Nav_Class) -> ai.Nav_Volume_Config {
    return {voxel=max(min(class.radius,class.height*0.5)*0.5,0.05),layers=4,half={class.radius,class.height*0.5,class.radius}}
}

@(private)
settings_same :: proc "contextless" (a,b:^Navigation_Settings) -> bool {
    return a.classes==b.classes && a.cell_size==b.cell_size && a.cell_height==b.cell_height && a.tile_cells==b.tile_cells && a.max_tiles==b.max_tiles && a.max_links==b.max_links
}

// Whether every class is made of what the collision settings say blocks its agents now.
@(private)
filters_same :: proc "contextless" (n:^Navigation,collision:^phys.Collision_Settings) -> bool {
    for &c in n.classes[:n.count] {
        if c.filter!=class_filter(collision,c.class) {return false}
    }
    return true
}

// Makes the meshes of the classes of the settings, empty, with every tile in
// the bounds marked, each made of what blocks its agents under collision
// (nil: the defaults). False without memory.
@(private)
navigation_configure :: proc(n:^Navigation,settings:^Navigation_Settings,collision:^phys.Collision_Settings,problems:^core.Problems) -> bool {
    // The revision goes on from where it was: with the uid it says whose meshes a copy holds (navigation_copy_kept).
    uid,revision,made,tick:=n.uid,n.revision,n.made+1,n.build_tick
    navigation_free(n)
    n.uid,n.revision,n.made,n.build_tick=uid,revision,made,tick
    n.settings=settings^
    for &class in settings.classes {
        if base.text_get(class.name[:])!="" && !class_add(n,class,collision,problems) {
            navigation_free(n)
            n.uid,n.revision,n.made,n.build_tick=uid,revision+1,made,tick
            return false
        }
    }
    n.ready=true
    n.revision+=1
    return true
}

// Makes the mesh or the volume of a class, empty, after those of n; a class that is not valid is reported
// and left out. False without memory, with n as it was.
@(private)
class_add :: proc(n:^Navigation,class:Nav_Class,collision:^phys.Collision_Settings,problems:^core.Problems) -> bool {
    class:=class
    settings:=&n.settings
    filter:=class_filter(collision,class)
    if class.collision==phys.PRESET_CUSTOM || filter.filter.block==0 {
        core.report(problems,core.NONE,"navigation.class","The class %q of Navigation_Settings takes collision preset %d, which blocks nothing: give it the preset of the colliders of its agents (not Custom nor a sensor). It has no mesh",base.text_get(class.name[:]),class.collision)
        return true
    }
    if class.space!=.Surface && (!(class.radius>0) || !(class.height>0) || class.radius>1e3 || class.height>1e3) {
        core.report(problems,core.NONE,"navigation.class","The class %q of Navigation_Settings needs a radius and a height above 0 and below 1000 m: it has no volume",base.text_get(class.name[:]))
        return true
    }
    if class.space==.Surface && (!(class.radius>0) || !(class.height>0) || !(class.climb>=0) || !(class.max_slope>0 && class.max_slope<0.5*mm.PI)) {
        core.report(problems,core.NONE,"navigation.class","The class %q of Navigation_Settings needs a radius and a height above 0, a climb of 0 or more and a slope between 0 and 90 degrees: it has no mesh",base.text_get(class.name[:]))
        return true
    }
    tiles:=int(settings.max_tiles) if settings.max_tiles>0 else NAV_TILES_FIRST
    links:=int(settings.max_links) if settings.max_links>0 else NAV_LINKS_FIRST
    c:=&n.classes[n.count]
    c.class,c.filter=class,filter
    c.automatic={settings.max_tiles<=0,settings.max_links<=0}
    made:bool
    if class.space!=.Surface {
        c.volume_config=volume_config(class)
        made=ai.nav_volume_init(&c.volume,{voxel=c.volume_config.voxel,layers=c.volume_config.layers,max_zones=min(tiles,ai.NAV_VOLUME_SLOT_MAX)})
    } else {
        c.config=class_config(settings,class)
        width:=f32(c.config.tile_size)*c.config.cell_size
        made=ai.nav_mesh_init(&c.mesh,{tile_width=width,climb=class.climb,max_tiles=tiles,max_links=links})
    }
    if !made || !class_marks_init(c,tiles) {class_free(c);return false}
    n.count+=1
    return true
}

// Makes the class an agent asked for (class_ask), when none that came meanwhile holds it, and marks its
// bounds. True when there is a new one.
@(private)
class_generate :: proc(n:^Navigation,class:Nav_Class,collision:^phys.Collision_Settings,limits:Limits,problems:^core.Problems) -> bool {
    if n.count>=len(n.classes) || class_fit(n,class.radius,class.height,class.collision,class.climb,class.max_slope,class.space,-1)>=0 {return false}
    at:=n.count
    if !class_add(n,class,collision,problems) {
        core.report(problems,core.NONE,"navigation.memory","No memory for the navigation mesh of agents of a radius of %.2f m and a height of %.2f m, which no class of Navigation_Settings holds; free memory",class.radius,class.height)
        return false
    }
    if n.count==at {return false}
    c:=&n.classes[at]
    c.generated=true
    for limit in limits.surface {mark_class(c,limit,limits)}
    for limit in limits.air {mark_class(c,limit,limits)}
    n.revision+=1
    return true
}

// Marks the tiles and zones of every class that a box touches, with the
// margin their build reads around them. `volumes`: only an area or an
// obstacle changed there, which no zone reads and which leaves the collision
// under the tiles as their last build read it.
@(private)
mark_box :: proc(n:^Navigation,box:mm.Aabb,limits:Limits,force:=false,volumes:=false,instant:=false) {
    for &c in n.classes[:n.count] {mark_class(&c,box,limits,force,volumes,instant)}
}

@(private)
mark_class :: proc(c:^Class_Mesh,box:mm.Aabb,limits:Limits,force:=false,volumes:=false,instant:=false) {
    if c.class.space!=.Surface {
        if !volumes {mark_zones(c,box,limits_of(c,limits),force)}
        return
    }
    margin:=ai.nav_build_margin(c.config)
    grown:=mm.aabb_expand(box,margin)
    low,high:=ai.nav_mesh_coord(&c.mesh,grown.min),ai.nav_mesh_coord(&c.mesh,grown.max)
    if i64(high.x)-i64(low.x)>4096 || i64(high.y)-i64(low.y)>4096 {return}
    for z in low.y..=high.y {
        for x in low.x..=high.x {
            coord:=[2]i32{x,z}
            if !tile_inside(c,coord,limits.surface) && ai.nav_mesh_tile_at(&c.mesh,coord)==nil {continue}
            mark:=mark_insert(c,coord_key(coord))
            if mark==nil {continue}
            next:=marked(mark^,force,!volumes)
            next.instant|=instant
            mark_set(c,coord_key(coord),mark,next)
        }
    }
}

@(private)
mark_zones :: proc(c:^Class_Mesh,box:mm.Aabb,air:[]mm.Aabb,force:bool) {
    margin:=c.volume_config.half+c.volume_config.voxel
    low,high:=ai.nav_volume_coord(&c.volume,box.min-margin),ai.nav_volume_coord(&c.volume,box.max+margin)
    if i64(high.x-low.x+1)*i64(high.y-low.y+1)*i64(high.z-low.z+1)>1<<16 {return}
    for z in low.z..=high.z {
        for y in low.y..=high.y {
            for x in low.x..=high.x {
                coord:=[3]i32{x,y,z}
                if !zone_inside(c,coord,air) && ai.nav_volume_zone_at(&c.volume,coord)==nil {continue}
                mark:=mark_insert(c,zone_key(coord))
                if mark==nil {continue}
                mark_set(c,zone_key(coord),mark,marked(mark^,force))
            }
        }
    }
}

// A mark marked again: it waits for a build, and looks again at whether its
// collision is loaded. collision: what marks it may have changed the
// collision under it, and not only its areas and obstacles.
@(private)
marked :: proc "contextless" (mark:Tile_Mark,force:bool,collision:=true) -> Tile_Mark {
    next:=mark
    next.dirty,next.unloaded=true,false
    next.collision|=collision || force
    next.stamp+=1
    if force {next.hash=0}
    return next
}

@(private)
zone_inside :: proc "contextless" (c:^Class_Mesh,coord:[3]i32,air:[]mm.Aabb) -> bool {
    box:=ai.nav_volume_zone_box(&c.volume,coord)
    for limit in air {if mm.aabb_overlaps(box,limit) {return true}}
    return false
}

// Whether a tile lies in the bounds where meshes are made.
@(private)
tile_inside :: proc "contextless" (c:^Class_Mesh,coord:[2]i32,limits:[]mm.Aabb) -> bool {
    rect:=ai.nav_tile_rect(c.config,coord)
    for limit in limits {
        if rect.max.x>limit.min.x && rect.min.x<limit.max.x && rect.max.z>limit.min.z && rect.min.z<limit.max.z {return true}
    }
    return false
}

// Who asks for the meshes of a space. Agents: a Nav_Agent that moves in it, on or off (one far,
// one disabled). Authored: a Nav_Bounds, Nav_Area, Nav_Link or Nav_Obstacle, with which a scene
// is made for agents that come later (a horde it spawns). Sources: a Nav_Source, which says so
// where nothing else does. Bakes: a sidecar of an active scene. Asked: the
// game, with nav_want or nav_rebuild. Tools: the editor, with a view of the meshes or a method
// that reads or builds them.
Nav_Demand :: enum u8 {Agents,Authored,Sources,Bakes,Asked,Tools}
Nav_Demands :: bit_set[Nav_Demand;u8]

// Ticks the game and the tools keep asking past their last request and past the last build.
NAV_WANT_TICKS :: 600

// A tool asks for the meshes of the world of these builds, from any thread between ticks: the
// builds take it in their next tick.
builds_want :: proc "contextless" (b:^Navigation_Builds) {if b!=nil {b.tools=true}}

// Whether a tile or zone of class is within the resident reach of the builds
// (or there is no reach limit): the same gate navigation_build applies before
// starting a dirty mark.
builds_in_reach :: proc "contextless" (n:^Navigation,b:^Build_Tracking,class:int,key:u64) -> bool {
    if b==nil || b.resident.count==0 {return true}
    c:=&n.classes[class]
    mark:=base.hash_map_ptr(&c.marks,key)
    return mark_in_reach(c,key,class_in_volume(n,class),mark,&b.resident)
}

// Who asks for the meshes of each space now. The agents are read again only when the rows of
// their tables are others: an agent without a Character walks the surface, one with it flies the
// air with a Fly, swims the water with a Swim and walks the surface with a Walk or with neither.
// What the game and the tools ask lasts NAV_WANT_TICKS, and while builds run. True when a space
// that nothing asked for is asked for now.
@(private)
demand_update :: proc(
    b:^Navigation_Builds,asked:Nav_Spaces,agents:^core.Table(Nav_Agent,.Read),characters:^core.Table(phys.Character,.Read),
    walks:^core.Table(locomotion.Walk,.Read),flights:^core.Table(locomotion.Fly,.Read),swims:^core.Table(locomotion.Swim,.Read),
    nav_sources:^core.Table(Nav_Source,.Read),
    bounds:^core.Table(Nav_Bounds,.Read),areas:^core.Table(Nav_Area,.Read),links:^core.Table(Nav_Link,.Read),obstacles:^core.Table(Nav_Obstacle,.Read),
) -> (gained:bool) {
    reshaped:=core.reshaped(agents,&b.demand_shapes[0])
    reshaped|=core.reshaped(characters,&b.demand_shapes[1])
    reshaped|=core.reshaped(walks,&b.demand_shapes[2])
    reshaped|=core.reshaped(flights,&b.demand_shapes[3])
    reshaped|=core.reshaped(swims,&b.demand_shapes[4])
    if reshaped {
        b.demand_agents={}
        b.looked+=u64(len(agents.entities))
        for e in agents.entities {
            if core.raw_row(core.raw(characters),e)<0 {
                b.demand_agents+={.Surface}
                continue
            }
            flies:=core.raw_row(core.raw(flights),e)>=0
            swims:=core.raw_row(core.raw(swims),e)>=0
            if flies {b.demand_agents+={.Air}}
            if swims {b.demand_agents+={.Water}}
            if !flies && !swims || core.raw_row(core.raw(walks),e)>=0 {b.demand_agents+={.Surface}}
        }
    }
    building:=builds_busy(b)
    if b.recording {b.replay.busy=building}
    for space in asked {b.asked_until[space]=b.ticks+NAV_WANT_TICKS}
    if b.tools {b.tools_until=b.ticks+NAV_WANT_TICKS}
    b.tools=false
    everywhere:Nav_Demands
    if core.count(bounds)+core.count(areas)+core.count(links)+core.count(obstacles)>0 {everywhere+={.Authored}}
    if core.count(nav_sources)>0 {everywhere+={.Sources}}
    if len(b.bakes)>0 {everywhere+={.Bakes}}
    if b.ticks<b.tools_until {
        everywhere+={.Tools}
        if building {b.tools_until=b.ticks+NAV_WANT_TICKS}
    }
    for space in Nav_Space {
        demand:=everywhere
        if b.ticks<b.asked_until[space] {
            demand+={.Asked}
            if building {b.asked_until[space]=b.ticks+NAV_WANT_TICKS}
        }
        if space in b.demand_agents {demand+={.Agents}}
        gained||=b.demand[space]=={} && demand!={}
        b.demand[space]=demand
    }
    return
}

// Whether nothing asks for the meshes of any space (Nav_Demand), nothing reads them (Nav_Path) and
// no build is on its way: the step then neither makes them nor looks at the world. The tick in which
// something asks looks at every tile it has again (Navigation.behind).
@(private)
navigation_idle :: proc(
    b:^Navigation_Builds,requests:^Nav_Build_Requests,root:core.Ref(scene.Scene_Root),references:^core.Table(scene.Scene_Reference,.Read),app:^host.App,
    agents:^core.Table(Nav_Agent,.Read),paths:^core.Table(Nav_Path,.Read),nav_sources:^core.Table(Nav_Source,.Read),
    bounds:^core.Table(Nav_Bounds,.Read),areas:^core.Table(Nav_Area,.Read),links:^core.Table(Nav_Link,.Read),obstacles:^core.Table(Nav_Obstacle,.Read),
) -> bool {
    if len(agents.entities)+core.count(paths)+core.count(nav_sources)+core.count(bounds)+core.count(areas)+core.count(links)+core.count(obstacles)>0 {return false}
    if len(requests.queue.items)>0 || b.tools || b.ticks<b.tools_until || len(b.bakes)>0 {return false}
    for until in b.asked_until {if b.ticks<until {return false}}
    if builds_busy(b) || b.replaying && len(b.replay.published)>0 {return false}
    if app.assets==nil || !bakes_changed(b,root,references,&app.assets.registry) {return true}
    for row in -1..<core.count(references) {
        // bakes_update looks again.
        if _,found:=bake_of(root,references,&app.assets.registry,row);found {b.bakes_waiting=true;return false}
    }
    b.bakes_waiting=false
    return true
}

@(step="fixed",loops="game editor",stage="react",server)
navigation_build :: proc(
    n:^Navigation,b:^Navigation_Builds,settings:core.Ref(Navigation_Settings),root:core.Ref(scene.Scene_Root),physics:core.Ref(phys.Physics_State),requests:^Nav_Build_Requests,
    bounds:^core.Table(Nav_Bounds,.Read),areas:^core.Table(Nav_Area,.Read),links:^core.Table(Nav_Link,.Read),obstacles:^core.Table(Nav_Obstacle,.Read),colliders:^core.Table(phys.Collider,.Read),volumes:^core.Table(volume.Volume,.Read),splines:^core.Table(volume.Spline,.Read),time:core.Time,transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    ground:core.Ref(core.Ground_Queries),sources:core.Ref(scene.Simulation_Sources),nav_sources:^core.Table(Nav_Source,.Read),paths:^core.Table(Nav_Path,.Read),world:core.World_Ref,references:^core.Table(scene.Scene_Reference,.Read),worlds:^core.Table(core.World_Transform,.Read),ids:^core.Table(core.Id,.Read),app:^host.App,problems:^core.Problems,
    agents:^core.Table(Nav_Agent,.Read),characters:^core.Table(phys.Character,.Read),walks:^core.Table(locomotion.Walk,.Read),flights:^core.Table(locomotion.Fly,.Read),swims:^core.Table(locomotion.Swim,.Read),
    sync_check:core.Ref(core.Sync_Check),
) {
    b.app=app
    defer {b.recording,b.replaying=false,false}
    if !builds_begin(b,n,time,sync_check,problems) {return}
    if ground.ptr!=nil && len(ground.unloaded.items)>0 {b.unloaded+=1}
    if physics.ptr==nil || !physics.ready || settings.ptr==nil {return}
    if navigation_idle(b,requests,root,references,app,agents,paths,nav_sources,bounds,areas,links,obstacles) {
        b.demand={}
        n.behind=n.ready
        if !time.resimulating {host.load_report(app,.Navigation,false)}
        return
    }
    same:=n.uid==0 && b.uid!=0 && n.kept[0]==b.uid && n.build_tick==b.ticks
    // A replay can take the physics alone from its copy of the tick, when a load between ticks wrote it.
    if same || b.replaying && n.uid!=0 && n.uid==b.uid {
        n.uid=b.uid
        if !static_resume(n,b,physics) {b.cursor=n.cursor}
    }
    // A section away is not loaded: like the terrain that is not, its tiles wait for it.
    if core.touched(references,&b.sections_tables[0]) | core.touched(worlds,&b.sections_tables[1]) | core.touched(ids,&b.sections_tables[2]) || !n.ready {
        sections_gather(&b.sections,references,worlds,ids,problems)
        b.looked+=u64(core.count(references))
    }
    q:=core.ground_query(core.world_read(world),ground)
    gone:=Unloaded{q.unloaded,&b.sections,base.hash_combine(b.unloaded,b.sections.hash)}
    fresh,reset:=false,false
    // A bake fills missing tiles. Its old tiles and in-flight builds must
    // retire together when the new version can replace them.
    if app.assets!=nil && b.bake_registry!=app.assets.registry.revision {
        for bake in b.bakes {
            if bake.stamp==host.file_stamp(app.assets,bake.id) {continue}
            if bake_file(b,bake.id,app)==nil {return}
            n.ready,n.uid=false,0
            break
        }
    }
    // A class is made again when it changes, or when what blocks its agents does (Collision_Settings).
    collision:=&physics.ptr.collision
    if !n.ready || !settings_same(&n.settings,settings.ptr) || !filters_same(n,collision) {
        if !navigation_configure(n,settings.ptr,collision,problems) {
            core.report(problems,core.NONE,"navigation.memory","No memory for the navigation meshes of Navigation_Settings: lower max_tiles or max_links")
            return
        }
        if !b.replaying {fields_clear(b)}
        fresh,reset=true,true
    }
    // What changes no mesh (area costs, budgets) takes effect at once.
    if n.settings!=settings.ptr^ {n.settings=settings.ptr^}
    // A copy that holds the meshes it came with (navigation_copy): they are those of the collision it was
    // copied with, and its marks those of what was still to build there. Only what changed since marks more.
    // A partial restore can keep the uid but rewind the publication clock.
    rewound:=n.uid==b.uid && b.ticks!=n.build_tick && !b.replaying
    adopt:=!reset && (n.uid==0 || rewound) && meshes_of(n)[0]!=0
    copied:=false
    if n.uid==0 || n.uid!=b.uid || rewound {
        copied=adopt
        // Another copy of the world, or the first look: what is building was for another.
        b.next_uid+=1
        if b.next_uid==n.kept[0] {b.next_uid+=1}
        n.uid,n.kept=b.next_uid,{}
        for &c in n.classes[:n.count] {
            it:=base.hash_map_iterator(&c.marks)
            for key,mark in base.hash_map_iterate(&it) {
                if !mark.building {continue}
                next:=mark^
                next.dirty,next.building=true,false
                mark_set(&c,key,mark,next)
            }
        }
        b.uid=n.uid
        core.entity_map_clear(&b.areas)
        core.entity_map_clear(&b.links)
        core.entity_map_clear(&b.obstacles)
        if !b.replaying {
            for build in b.builds {if build.busy {build.uid=0}}
        }
        b.idle.looked=false
        b.demand_shapes,b.demand_agents={},{}
        if !b.replaying {fields_clear(b)}
        b.region_busy=false
        fresh=true
        if copied {copied=static_resume(n,b,physics)}
        if !copied {b.asked_until,b.tools_until,b.demand={},0,{}}
    }
    if fresh && !adopt {
        clear(&b.bakes)
        for &keys in b.evicted {clear(&keys)}
    }
    bakes_update(n,b,root,references,app,problems,fresh,adopt)
    // A check leaves the live collision log intact. Resume its cursor,
    // not the cursor into the copy that was just replayed.
    if !time.resimulating && n.cursor.epoch==physics.epoch {b.cursor=n.cursor}
    // A world the builds did not see, or stopped looking at, is looked at everywhere, but for a copy whose
    // meshes are of its collision: the log says nothing more, and what it holds is not the same in a copy.
    whole:=fresh && !copied || n.behind
    n.behind=false
    if whole {b.cursor,_,_=phys.static_changes(physics,{physics.epoch,max(u64)},nil)}
    next,count,overflow:=phys.static_changes(physics,b.cursor,b.boxes[:])
    limits:=bounds_update(n,b,bounds,volumes,splines,transforms,parents,physics,gone,fresh,whole || count>0 || overflow,problems)
    if whole {
        for limit in limits.surface {mark_box(n,limit,limits)}
        for limit in limits.air {mark_box(n,limit,limits)}
    }
    areas_update(n,b,areas,volumes,splines,transforms,parents,limits,fresh,problems)
    obstacles_update(n,b,obstacles,colliders,volumes,splines,transforms,parents,physics,limits,time,fresh,problems)
    requested:Nav_Spaces
    joined:=false
    for asked in core.take(&requests.queue) {
        if asked.class.radius>0 {joined|=class_generate(n,asked.class,collision,limits,problems);continue}
        requested+=asked.spaces if asked.want && asked.spaces!={} else {.Surface,.Air,.Water}
        if asked.want {continue}
        if asked.box=={} {
            for limit in limits.surface {mark_box(n,limit,limits,true)}
            for limit in limits.air {mark_box(n,limit,limits,true)}
        } else {mark_box(n,asked.box,limits,true)}
    }
    // Where the static collision changed in this tick, for the arcs of the links over it.
    changed:=mm.Aabb{-max(f32),max(f32)} if whole else mm.AABB_EMPTY
    for {
        b.cursor=next
        if overflow {
            for limit in limits.surface {mark_box(n,limit,limits)}
            for limit in limits.air {mark_box(n,limit,limits)}
            changed={-max(f32),max(f32)}
        }
        for box in b.boxes[:count] {
            mark_box(n,box,limits)
            changed=mm.aabb_merge(changed,box)
        }
        if count<len(b.boxes) {break}
        next,count,overflow=phys.static_changes(physics,b.cursor,b.boxes[:])
    }
    n.cursor=b.cursor
    for &c in n.classes[:n.count] {
        if c.marks.failed==0 {continue}
        core.report(problems,core.NONE,"navigation.tiles","The bounds of class %q have more tiles than its room of %d, and the rest has no mesh: raise max_tiles in Navigation_Settings or its cell_size, or give the walkable place a Nav_Bounds",base.text_get(c.class.name[:]),c.marks.capacity)
        c.marks.failed=0
    }
    sections_update(n,b,limits,fresh)
    paging_update(n,b,q.unloaded,time.playing,fresh,reset,app,problems)
    n.build_tick+=1
    b.ticks=n.build_tick
    // No tick waits for a job of the builds, in the editor as in a run: a wait runs the job on
    // this thread when it is still queued, a whole tile in the frame.
    published,spent:=builds_publish(n,b,problems)
    if !time.resimulating && published>0 {host.load_phase_add(app,.Nav_Tiles,spent,published)}
    reach:scene.Simulation_Sources
    residency_gather(&reach,settings.ptr,sources.ptr,nav_sources,worlds,time.playing,problems)
    moved:=scene.sources_moved(b.resident.items[:b.resident.count],reach.items[:reach.count])
    if moved {b.resident=reach;b.idle.looked=false}
    trim:=reach.count>0 && (fresh || moved || b.trimmed.revision!=n.revision ||
        b.trimmed.remove!=settings.resident_remove || b.trimmed.held && core.touched(paths,&b.trimmed.paths))
    wanted:=marks_wanted(n,b,paths,worlds,trim)
    if moved || trim || wanted {residency_restore(n,b,app,problems)}
    if trim {residency_trim(n,b,problems)}
    // A look that found nothing to build saw only the classes asked for then.
    if demand_update(b,requested,agents,characters,walks,flights,swims,nav_sources,bounds,areas,links,obstacles) {b.idle.looked=false}
    instant,carve_ns:=builds_start(n,b,physics,limits,gone,time.playing,sources.ptr,problems)
    if !time.resimulating && instant>0 {host.load_phase_add(app,.Nav_Tiles,carve_ns,instant)}
    // Tiles building keep a load from being resident.
    if !time.resimulating {host.load_report(app,.Navigation,builds_busy(b))}
    links_update(n,b,links,transforms,parents,physics,changed,fresh || joined,problems)
    links_generate(n,physics,problems)
    coarse_update(n,b,problems)
}

// Where the builds of a copy that holds the meshes it came with read the
// changes of the static collision from, so that only what changed since its
// meshes were built marks tiles: from where the builds of the world it was
// copied from left off, when the physics is still of that timeline (the world
// went back to an older copy of itself); or from where the change log of the
// physics began again, when the physics was copied with it (a copy of the
// world restarts the log, and the collision it copied is that its meshes were
// built from: what changed since is all that differs). False when the log
// holds no such place, as after it dropped changes: the first read then
// takes everything as changed, and the copy is built as a world not seen.
@(private)
static_resume :: proc(n:^Navigation,b:^Navigation_Builds,physics:core.Ref(phys.Physics_State)) -> bool {
    if n.cursor.epoch==physics.epoch {
        b.cursor=n.cursor
        return true
    }
    // A cursor past the newest change overflows, and gives the newest change.
    head,_,_:=phys.static_changes(physics,{physics.epoch,max(u64)},nil)
    // The floor of the log: a cursor below it overflows, one at it or above does not.
    low,high:=u64(0),head.next
    for low<high {
        middle:=low+(high-low)/2
        if _,_,overflow:=phys.static_changes(physics,{physics.epoch,middle},nil);overflow {low=middle+1} else {high=middle}
    }
    // The floor is where the log began again unless the ring dropped changes since: it then lies a whole ring behind the head.
    capacity:=u64(max(physics.ptr.world.desc.static_change_capacity,0))
    if head.next-low>=capacity {return false}
    b.cursor={physics.epoch,low}
    return true
}

// The bounds where meshes are made: those of the Nav_Bounds, or the box of
// the static collision and of where it is not loaded, which does not shrink
// when a terrain lets its colliders go; those of the air; and the water of the
// Fluid rows, up to its surface, a plane within the bounds of the
// surface, with its dry boxes. Tiles and zones that leave them are removed;
// those that enter are marked.
@(private)
bounds_update :: proc(n:^Navigation,b:^Navigation_Builds,bounds:^core.Table(Nav_Bounds,$A),volumes:^core.Table(volume.Volume,$B),splines:^core.Table(volume.Spline,.Read),transforms:^core.Table(core.Transform,$C),parents:^core.Table(core.Parent,$D),physics:core.Ref(phys.Physics_State),unloaded:Unloaded,fresh,collision_changed:bool,problems:^core.Problems) -> Limits {
    // The water and the box of the collision change with the collision, through its change log.
    moved:=boxes_touched(bounds,volumes,splines,transforms,parents,&b.bounds_seen) || unloaded.revision!=b.bounds_unloaded
    if !fresh && !collision_changed && !moved {return {b.bounds[:],b.air[:],b.water[:],b.dry[:]}}
    b.bounds_unloaded=unloaded.revision
    b.looked+=u64(core.count(bounds))+1
    surface,air:[64]mm.Aabb
    count,count_air:=0,0
    for i in 0..<core.count(bounds) {
        e:=core.entity_at(bounds,i)
        pose,ok:=core.world_of(transforms,parents,e)
        if !ok {continue}
        bound:=bounds.values[i]
        box,_,bounded:=volume_prism(volumes,splines,e,pose,0)
        if !bounded {
            prism_missing(problems,e,"Nav_Bounds")
            continue
        }
        if bound.air {
            if count_air<len(air) {air[count_air]=box;count_air+=1}
        } else if count<len(surface) {surface[count]=box;count+=1}
    }
    if count==0 {
        box,ok:=phys.static_bounds(physics)
        if !ok {box=mm.AABB_EMPTY}
        for gone in unloaded.ground {box=mm.aabb_merge(box,gone)}
        if unloaded.sections!=nil {for gone in unloaded.sections.away {box=mm.aabb_merge(box,gone)}}
        if !mm.aabb_is_empty(box) {
            // What moves at its border, as something that floats, does not move the bounds with it.
            if b.bounds_held && len(b.bounds)==1 {
                held:=b.bounds[0]
                for axis in 0..<3 {
                    if box.min[axis]>=held.min[axis] && box.min[axis]<=held.min[axis]+NAV_BOUNDS_HOLD {box.min[axis]=held.min[axis]}
                    if box.max[axis]<=held.max[axis] && box.max[axis]>=held.max[axis]-NAV_BOUNDS_HOLD {box.max[axis]=held.max[axis]}
                }
            }
            surface[0]=box
            count=1
        }
        b.bounds_held=true
    } else {b.bounds_held=false}
    water,dry:[64]mm.Aabb
    count_water,count_dry:=0,0
    fluids:[64]phys.Fluid_Info
    far:=f32(1e30)
    for info in fluids[:min(phys.fluids_in(physics,{{-far,-far,-far},{far,far,far}},fluids[:]),len(fluids))] {
        if info.desc.density<=0 {
            if count_dry<len(dry) {dry[count_dry]=info.bounds;count_dry+=1}
        } else if info.desc.shape==.Prism || info.desc.shape==.Round {
            if count_water<len(water) {water[count_water]=info.bounds;count_water+=1}
        } else {
            for limit in surface[:count] {
                box:=mm.Aabb{limit.min,{limit.max.x,min(limit.max.y,info.top),limit.max.z}}
                if box.max.y>box.min.y && count_water<len(water) {water[count_water]=box;count_water+=1}
            }
        }
    }
    same :: proc(current:[]mm.Aabb,kept:[dynamic]mm.Aabb) -> bool {
        if len(current)!=len(kept) {return false}
        for box,i in current {if box!=kept[i] {return false}}
        return true
    }
    if same(surface[:count],b.bounds) && same(air[:count_air],b.air) && same(water[:count_water],b.water) && same(dry[:count_dry],b.dry) && !fresh {
        return {b.bounds[:],b.air[:],b.water[:],b.dry[:]}
    }
    previous:=make([]mm.Aabb,len(b.bounds),context.temp_allocator)
    copy(previous,b.bounds[:])
    previous_air:=make([]mm.Aabb,len(b.air),context.temp_allocator)
    copy(previous_air,b.air[:])
    previous_water:=make([]mm.Aabb,len(b.water),context.temp_allocator)
    copy(previous_water,b.water[:])
    previous_dry:=make([]mm.Aabb,len(b.dry),context.temp_allocator)
    copy(previous_dry,b.dry[:])
    // Room for the four first: without it the bounds stay as they were, and are looked at again.
    if reserve(&b.bounds,count)!=nil || reserve(&b.air,count_air)!=nil || reserve(&b.water,count_water)!=nil || reserve(&b.dry,count_dry)!=nil ||
       resize(&b.bounds,count)!=nil || resize(&b.air,count_air)!=nil || resize(&b.water,count_water)!=nil || resize(&b.dry,count_dry)!=nil {
        b.bounds_seen,b.bounds_unloaded={},0
        core.report(problems,core.NONE,"navigation.memory","No memory for the bounds of the navigation: it keeps those it had; free memory")
        return {b.bounds[:],b.air[:],b.water[:],b.dry[:]}
    }
    copy(b.bounds[:],surface[:count])
    copy(b.air[:],air[:count_air])
    copy(b.water[:],water[:count_water])
    copy(b.dry[:],dry[:count_dry])
    limits:=Limits{b.bounds[:],b.air[:],b.water[:],b.dry[:]}
    if fresh {return limits}
    // Tiles and zones outside the new bounds go; the new parts are marked.
    for i in 0..<n.count {
        c:=&n.classes[i]
        if class_in_volume(n,i) {
            for &zone in c.volume.zones {
                if zone.used && !zone_inside(c,zone.data.coord,limits_of(c,limits)) {
                    coord:=zone.data.coord
                    ai.nav_volume_remove_zone(&c.volume,coord)
                    mark_remove(c,zone_key(coord))
                    n.revision+=1
                }
            }
            continue
        }
        for &tile in c.mesh.tiles {
            if tile.used && !tile_inside(c,tile.data.coord,limits.surface) {
                coord:=tile.data.coord
                ai.nav_mesh_remove_tile(&c.mesh,coord)
                mark_remove(c,coord_key(coord))
                links_mark(n,i,coord)
                n.revision+=1
            }
        }
    }
    mark_new :: proc(n:^Navigation,boxes,previous:[]mm.Aabb,limits:Limits) {
        for box in boxes {
            inside:=false
            for old in previous {if old==box {inside=true;break}}
            if !inside {mark_box(n,box,limits)}
        }
    }
    mark_new(n,limits.surface,previous,limits)
    mark_new(n,limits.air,previous_air,limits)
    mark_new(n,limits.water,previous_water,limits)
    mark_new(n,limits.dry,previous_dry,limits)
    // What a box that went covered is built again too.
    mark_new(n,previous_water,limits.water,limits)
    mark_new(n,previous_dry,limits.dry,limits)
    return limits
}

// Marks where a Nav_Area was and is, when it moved, changed or went.
@(private)
areas_update :: proc(n:^Navigation,b:^Navigation_Builds,areas:^core.Table(Nav_Area,.Read),volumes:^core.Table(volume.Volume,.Read),splines:^core.Table(volume.Spline,.Read),transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),limits:Limits,fresh:bool,problems:^core.Problems) {
    if !boxes_touched(areas,volumes,splines,transforms,parents,&b.areas_seen) && !fresh {return}
    seen,enough:=seen_reset(b,len(b.areas.values),problems)
    if !enough {b.areas_seen={};return}
    b.looked+=u64(core.count(areas))+u64(len(seen))
    for i in 0..<core.count(areas) {
        e:=core.entity_at(areas,i)
        pose,ok:=core.world_of(transforms,parents,e)
        if !ok {continue}
        area:=areas.values[i]
        box,prism,bounded:=volume_prism(volumes,splines,e,pose,u8(area.area))
        if !bounded {
            prism_missing(problems,e,"Nav_Area")
            continue
        }
        now:=Area_Seen{box=box,volume=prism}
        at:=core.entity_map_index(&b.areas,e)
        if at>=0 {
            if at<len(seen) {seen[at]=true}
            if b.areas.values[at]!=now {
                if !fresh {mark_box(n,b.areas.values[at].box,limits,volumes=true);mark_box(n,box,limits,volumes=true)}
                b.areas.values[at]=now
            }
            continue
        }
        core.entity_map_put(&b.areas,e,now)
        if !fresh {mark_box(n,box,limits,volumes=true)}
    }
    for at:=len(seen)-1;at>=0;at-=1 {
        if seen[at] {continue}
        mark_box(n,b.areas.values[at].box,limits,volumes=true)
        core.entity_map_remove_at(&b.areas,at)
    }
}

// The sources of the navigation in a run (Nav_Source): each simulation
// source with Navigation_Settings.resident, and each Nav_Source with its
// distance. None when one reaches everywhere, outside a run, or when none
// has a reach: everything builds then.
@(private)
residency_gather :: proc(r:^scene.Simulation_Sources,settings:^Navigation_Settings,sources:^scene.Simulation_Sources,marks:^core.Table(Nav_Source,.Read),worlds:^core.Table(core.World_Transform,.Read),playing:bool,problems:^core.Problems) {
    r.count=0
    if !playing {return}
    if settings.resident>0 && sources!=nil {
        for source in sources.items[:clamp(sources.count,0,scene.SOURCES_MAX)] {
            r.items[r.count]={source.position,source.ahead,settings.resident}
            r.count+=1
        }
    }
    dropped:=0
    for row in 0..<core.count(marks) {
        reach:=core.at(marks,row).distance
        if !(reach>0) {reach=settings.resident}
        if !(reach>0) {r.count=0;return}
        pose,placed:=core.get(worlds,core.entity_at(marks,row))
        if !placed {continue}
        if r.count==scene.SOURCES_MAX {dropped+=1;continue}
        r.items[r.count]={pose.position,pose.position,reach}
        r.count+=1
    }
    if dropped>0 {
        core.report(problems,core.NONE,"navigation.sources","%d sources of the navigation past the %d it reads: no mesh builds around them but on the way of an agent; take Nav_Source or Streaming_Source from the entities that do not need it",dropped,scene.SOURCES_MAX)
    }
}

// Keep existing geometry current in the band, but start new tiles only at the inner radius.
@(private)
mark_in_reach :: proc "contextless" (
    c:^Class_Mesh,key:u64,volume:bool,mark:^Tile_Mark,reach:^scene.Simulation_Sources,
) -> bool {
    return reach.count==0 || mark!=nil && mark.wanted ||
           mark_distance(c,key,volume,reach)==0 || mark_present(c,key,volume)
}

@(private)
mark_present :: proc "contextless" (c:^Class_Mesh,key:u64,volume:bool) -> bool {
    if volume {return ai.nav_volume_zone_at(&c.volume,zone_of_key(key))!=nil}
    return ai.nav_mesh_tile_at(&c.mesh,coord_of_key(key))!=nil
}

@(private)
drop_geometry :: proc(n:^Navigation,i:int,key:u64,volume:bool) {
    c:=&n.classes[i]
    if volume {
        ai.nav_volume_remove_zone(&c.volume,zone_of_key(key))
    } else {
        coord:=coord_of_key(key)
        ai.nav_mesh_remove_tile(&c.mesh,coord)
        ai.nav_mesh_remove_links_of(&c.mesh,generated_owner(coord))
        links_mark(n,i,coord)
    }
    n.stats.dropped+=1
    n.revision+=1
}

// Dropping a tile invalidates its input hash. Its mark stays queued for the return journey.
@(private)
residency_trim :: proc(n:^Navigation,b:^Navigation_Builds,problems:^core.Problems) {
    outer:=b.resident
    remove:=n.settings.resident_remove
    for &source in outer.items[:outer.count] {
        reach:=source.distance
        source.distance=remove if remove>reach && remove<=max(f32) else min(reach*1.25,max(f32))
    }
    b.trimmed.held=false
    for i in 0..<n.count {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        it:=base.hash_map_iterator(&c.marks)
        for key,mark in base.hash_map_iterate(&it) {
            held:=mark.on_path
            mark.on_path=false
            b.looked+=1
            if !mark_present(c,key,volume) || mark_distance(c,key,volume,&outer)==0 {continue}
            if held {b.trimmed.held=true;continue}
            drop_geometry(n,i,key,volume)
            if len(b.bakes)>0 {
                if _,err:=append(&b.evicted[i],key);err!=nil {
                    core.report(problems,core.NONE,"navigation.memory","No memory to track a trimmed tile for bake restoration")
                }
            }
            next:=marked(mark^,true)
            next.links,next.instant,next.wanted=false,false,false
            mark_set(c,key,mark,next)
        }
    }
    b.trimmed.revision,b.trimmed.remove=n.revision,remove
}

// An unloaded section or a terrain page may have taken over a mark while it was away.
@(private)
residency_restore :: proc(n:^Navigation,b:^Navigation_Builds,app:^host.App,problems:^core.Problems) {
    back:[NAV_CLASS_CAPACITY]base.Hash_Map(u64)
    returning:=false
    for &keys,i in b.evicted[:n.count] {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        kept:=0
        b.looked+=u64(len(keys))
        for key in keys {
            mark:=base.hash_map_ptr(&c.marks,key)
            if mark==nil {continue}
            if !mark_in_reach(c,key,volume,mark,&b.resident) {
                keys[kept]=key
                kept+=1
                continue
            }
            if mark_present(c,key,volume) {continue}
            if back[i].capacity==0 && !base.hash_map_init(&back[i],len(keys),context.temp_allocator) {
                core.report(problems,core.NONE,"navigation.memory","No memory to restore trimmed tiles from a bake")
                continue
            }
            base.hash_map_set(&back[i],key,0)
            returning=true
        }
        base.truncate(&keys,kept)
    }
    if returning {bakes_restore(n,b,&back,app,problems)}
}

// Gathers, hashes and starts the builds of marked tiles, up to the free jobs:
// first those a waiting agent stands on or goes to, as it finds no way until
// they are built; then those nearest the simulation sources, in metres past
// what each keeps around it (scene.sources_distance); without sources, in the
// order of the marks. In a run with sources of the navigation, a tile no
// agent wants waits until one comes within its reach. With no build free it
// looks at no mark.
@(private)
builds_start :: proc(n:^Navigation,b:^Navigation_Builds,physics:core.Ref(phys.Physics_State),limits:Limits,unloaded:Unloaded,playing:bool,sources:^scene.Simulation_Sources,problems:^core.Problems) -> (carved:int,ns:i64) {
    asked:Nav_Demands
    for demand in b.demand {asked+=demand}
    if asked=={} {return}
    per_tick:=int(n.settings.builds) if n.settings.builds>0 else 4
    for !b.replaying && len(b.builds)<per_tick*NAV_BUILD_TICKS {
        build,error:=new(Build)
        if error!=nil {break}
        append(&b.builds,build)
    }
    if b.recording {
        b.replay.slots=0
        for build in b.builds {if !build.busy {b.replay.slots+=1}}
    }
    start:=Build_Start{n=n,b=b,physics=physics,limits=limits,problems=problems,per_tick=per_tick,due=b.ticks+NAV_BUILD_TICKS}
    if build_free(&start)==nil {
        instant:=false
        for &c in n.classes[:n.count] {instant|=c.instant_ready>0}
        if !instant {return}
    }
    defer {
        carved=start.carved
        ns=start.carve_ns
    }
    // The marks nearest the sources, nearest first: no tick gathers more than NAV_CHECKS_PER_TICK.
    nearest:[NAV_CHECKS_PER_TICK]Build_Near
    count:=0
    // The marks that wait for their collision are looked at again when what is not loaded changes.
    revision:=unloaded.revision
    loaded:=revision!=b.unloaded_seen
    // A ready mark found loaded is not looked at again while what is not loaded and the copy
    // of the world stay (Tile_Mark.loaded): each tick reads only the distance of the others.
    look:=base.hash_combine(revision,n.uid)|1
    marked:u64
    for &c in n.classes[:n.count] {marked+=u64(c.marked)}
    r:=&b.resident
    if b.idle.looked && !loaded && marked==b.idle.marked && r.count>0 {return}
    paging:=unloaded.ground if playing else nil
    for i in 0..<n.count {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        if loaded {
            #reverse for key in c.loading_keys[:c.loading] {
                b.looked+=1
                build_mark_load(n,b,i,key,volume,unloaded,paging,look)
            }
        }
        if b.demand[c.class.space]=={} {continue}
        #reverse for key in c.ready_keys[:c.ready] {
            b.looked+=1
            mark:=base.hash_map_ptr(&c.marks,key)
            if mark.loaded!=look && !build_mark_load(n,b,i,key,volume,unloaded,paging,look) {continue}
            if !mark_in_reach(c,key,volume,mark,r) {continue}
            // Kept in order, the last of a full list giving its place.
            at:=Build_Near{mark_distance(c,key,volume,sources),mark.instant,mark.wanted,i,key}
            slot:=count
            for slot>0 && near_before(at,nearest[slot-1]) {slot-=1}
            if slot>=len(nearest) {continue}
            last:=min(count,len(nearest)-1)
            copy(nearest[slot+1:last+1],nearest[slot:last])
            nearest[slot]=at
            count=last+1
        }
    }
    b.unloaded_seen=revision
    b.idle.looked=r.count>0 && count==0
    if b.idle.looked {b.idle.marked=marked}
    for entry in nearest[:count] {
        mark:=base.hash_map_ptr(&n.classes[entry.class].marks,entry.key)
        if mark!=nil && !build_start(&start,entry.class,entry.key,mark) {return}
    }
    return
}

@(private)
build_mark_load :: proc(
    n:^Navigation,b:^Navigation_Builds,class:int,key:u64,volume:bool,
    unloaded:Unloaded,paging:[]mm.Aabb,look:u64,
) -> bool {
    c:=&n.classes[class]
    mark:=base.hash_map_ptr(&c.marks,key)
    box:=mark_box_of(c,key,volume)
    waits:=unloaded_overlaps(unloaded,box,!volume)
    next:=mark^
    next.unloaded=waits
    next.loaded=0 if waits else look
    if waits {
        if !mark_present(c,key,volume) && (sections_covered(&b.sections,box,!volume) ||
                     boxes_cover(paging,box,!volume) && paged_put(&b.paged[class],key,0)) {
            next.dirty,next.unloaded,next.wanted=false,false,false
        }
    }
    if next!=mark^ {mark_set(c,key,mark,next)}
    return !waits
}

@(private)
Build_Near :: struct {distance:f32,instant,wanted:bool,class:int,key:u64}

@(private)
near_before :: #force_inline proc "contextless" (a,b:Build_Near) -> bool {
    if a.instant!=b.instant {return a.instant}
    if a.wanted!=b.wanted {return a.wanted}
    if a.distance!=b.distance {return a.distance<b.distance}
    return a.class<b.class || a.class==b.class && a.key<b.key
}

// Marks wanted the dirty tiles or zones on the way of each agent that waits
// for a path, or walks one cut short, from where it stands straight to its
// goal: it finds no way, or one cut short, until they are built.
@(private)
marks_wanted :: proc(n:^Navigation,b:^Navigation_Builds,paths:^core.Table(Nav_Path,.Read),worlds:^core.Table(core.World_Transform,.Read),trim:bool) -> (wanted:bool) {
    ready:=0
    for &c in n.classes[:n.count] {ready+=c.ready}
    if ready==0 && !trim {return}
    b.looked+=u64(core.count(paths))
    for row in 0..<core.count(paths) {
        p:=core.at(paths,row)
        cut:=p.partial && (p.state==.Moving || p.state==.Arrived_Partial)
        wants:=p.state==.Waiting || cut
        if !wants && !(trim && (p.state==.Moving || p.state==.Crossing)) {continue}
        if p.class<0 || int(p.class)>=n.count {continue}
        c:=&n.classes[p.class]
        if c.ready==0 && !trim {continue}
        pose,placed:=core.get(worlds,core.entity_at(paths,row))
        if !placed {continue}
        air:=class_in_volume(n,int(p.class))
        width:=c.volume.zone_size if air else c.mesh.tile_width
        // Every half a tile: no tile the line crosses is skipped by more than a corner.
        span:=linalg.length(p.goal-pose.position)/(width*0.5)
        if !(span<f32(4*len(c.marks.keys))) {span=0}
        steps:=int(span)+1
        last:=~u64(0)
        for step in 0..=steps {
            point:=linalg.lerp(pose.position,p.goal,f32(step)/f32(steps))
            key:=coord_key(ai.nav_mesh_coord(&c.mesh,point))
            if air {key=zone_key(ai.nav_volume_coord(&c.volume,point))}
            if key==last {continue}
            last=key
            mark:=base.hash_map_ptr(&c.marks,key)
            if mark==nil {continue}
            if trim {mark.on_path=true}
            if !wants || !mark.dirty || mark.building || mark.wanted {continue}
            next:=mark^
            next.wanted=true
            mark_set(c,key,mark,next)
            wanted=true
        }
    }
    return
}

// m from a tile, or a zone, to the nearest simulation source.
@(private)
mark_distance :: proc "contextless" (c:^Class_Mesh,key:u64,volume:bool,sources:^scene.Simulation_Sources) -> f32 {
    if volume {
        box:=ai.nav_volume_zone_box(&c.volume,zone_of_key(key))
        return scene.sources_distance(sources,box.min,box.max)
    }
    rect:=ai.nav_tile_rect(c.config,coord_of_key(key))
    return scene.sources_distance(sources,rect.min,rect.max)
}

// A build free to start in this tick: none when every build is busy or the
// tick started as many as it may.
@(private)
build_free :: proc "contextless" (s:^Build_Start) -> (free:^Build) {
    if s.b.replaying {
        r:=s.b.replay
        return &r.gather if r.launched<min(r.slots,s.per_tick) else nil
    }
    started:=0
    for build in s.b.builds {
        if !build.busy {free=build} else if build.due==s.due {started+=1}
    }
    return nil if started>=s.per_tick else free
}

// What the builds a tick starts share.
@(private)
Build_Start :: struct {
    n:^Navigation,
    b:^Navigation_Builds,
    physics:core.Ref(phys.Physics_State),
    limits:Limits,
    problems:^core.Problems,
    per_tick:int,
    due:u64,
    checks,triangles,carved:int,
    carve_ns:i64,
}

// Gathers and hashes a marked tile or zone that waits for a build, and starts
// its build when its input changed. False when the tick starts no more: its
// gathers or its builds are spent, or memory is short.
@(private)
build_start :: proc(s:^Build_Start,i:int,key:u64,mark:^Tile_Mark) -> bool {
    n,b,limits,problems:=s.n,s.b,s.limits,s.problems
    c:=&n.classes[i]
    if s.checks>=NAV_CHECKS_PER_TICK || s.triangles>=NAV_TICK_TRIANGLES {return false}
    free:=build_free(s)
    collision:=mark.collision
    instant:=mark.instant && !collision && !class_in_volume(n,i)
    if free==nil && !instant {return false}
    s.checks+=1
    next:=mark^
    next.dirty,next.collision,next.wanted,next.instant=false,false,false,false
    mark_set(c,key,mark,next)
    if class_in_volume(n,i) {
        zone:=zone_of_key(key)
        if !zone_inside(c,zone,limits_of(c,limits)) {
            if ai.nav_volume_remove_zone(&c.volume,zone) {n.revision+=1}
            mark.hash=0
            return true
        }
        complete,enough:=gather_zone(free,c,b,s.physics,zone)
        s.triangles+=len(free.indices)/3
        if !enough {
            next.dirty=true
            mark_set(c,key,mark,next)
            core.report(problems,core.NONE,"navigation.memory","No memory for the collision under a zone of class %q: it is built in a later tick; free memory",base.text_get(c.class.name[:]))
            return false
        }
        if !complete {
            n.stats.overflowed+=1
            core.report(problems,core.NONE,"navigation.zone_input","A zone of class %q at %v has more than %d triangles of static collision: it is built from part of them",base.text_get(c.class.name[:]),zone,NAV_TRIANGLES_MAX)
        }
        if free.hash==mark.hash {n.stats.unchanged+=1;return true}
        free.busy,free.class,free.air,free.zone,free.stamp,free.uid=true,i,true,zone,mark.stamp,n.uid
        free.volume_config=c.volume_config
        next.building=true
        mark_set(c,key,mark,next)
        build_launch(s,free,key)
        return true
    }
    coord:=coord_of_key(key)
    if !tile_inside(c,coord,limits.surface) {
        if ai.nav_mesh_remove_tile(&c.mesh,coord) {n.revision+=1;links_mark(n,i,coord)}
        mark.hash=0
        return true
    }
    complete,enough:=false,false
    if instant {
        complete,enough=gather(&b.carve,i,c,b,s.physics,coord,false,only_field=true)
        if b.carve.from_field {free=&b.carve}
    }
    if free==nil {
        next.dirty,next.instant=true,true
        mark_set(c,key,mark,next)
        return true
    }
    if free!=&b.carve {
        complete,enough=gather(free,i,c,b,s.physics,coord,collision)
        s.triangles+=len(free.indices)/3
    }
    if !enough {
        next.dirty,next.collision,next.instant=true,collision,instant
        mark_set(c,key,mark,next)
        core.report(problems,core.NONE,"navigation.memory","No memory for the collision under a tile of class %q: it is built in a later tick; free memory, or lower tile_cells in Navigation_Settings",base.text_get(c.class.name[:]))
        return false
    }
    if !complete {
        n.stats.overflowed+=1
        core.report(problems,core.NONE,"navigation.tile_input","A tile of class %q at %v has more than %d triangles of static collision: it is built from part of them; lower tile_cells in Navigation_Settings",base.text_get(c.class.name[:]),coord,NAV_TRIANGLES_MAX)
    }
    if free.hash==mark.hash {
        if free==&b.carve {ai.nav_tile_field_free(&free.field)}
        n.stats.unchanged+=1
        return true
    }
    // No collision here: nothing to build, and a bake keeps no tile of it, so every load asks.
    if !free.from_field && len(free.indices)==0 && len(free.volumes)==0 {
        if !b.replaying {field_drop(b,i,coord)}
        if ai.nav_mesh_remove_tile(&c.mesh,coord) {n.revision+=1;links_mark(n,i,coord)}
        mark.hash=free.hash
        n.stats.emptied+=1
        return true
    }
    free.busy,free.class,free.air,free.coord,free.stamp,free.uid=true,i,false,coord,mark.stamp,n.uid
    free.config=c.config
    next.building=true
    mark_set(c,key,mark,next)
    if free==&b.carve {
        build_job(free,jobs.OWNER)
        publish_build(n,b,free,problems)
        s.carved+=1
        s.carve_ns+=free.ns
    } else {build_launch(s,free,key)}
    return true
}

// The box a tile or a zone reads to build: with the margin of its class, and every height for a tile.
@(private)
mark_box_of :: proc "contextless" (c:^Class_Mesh,key:u64,air:bool) -> mm.Aabb {
    if air {
        box:=ai.nav_volume_zone_box(&c.volume,zone_of_key(key))
        margin:=c.volume_config.half+c.volume_config.voxel
        return {box.min-margin,box.max+margin}
    }
    rect:=ai.nav_tile_rect(c.config,coord_of_key(key))
    margin:=ai.nav_build_margin(c.config)
    return {{rect.min.x-margin,-max(f32),rect.min.z-margin},{rect.max.x+margin,max(f32),rect.max.z+margin}}
}

@(private)
build_launch :: proc(s:^Build_Start,build:^Build,key:u64) {
    r:=s.b.replay
    start:=Build_Launch{build.class,build.air,key,build.stamp}
    if s.b.replaying {
        if r.launched>=r.count || r.started[r.launched]!=start {
            core.report(s.problems,core.NONE,"navigation.replay","Tile launch differs at tick %d",r.tick)
        }
        r.launched+=1
        ai.nav_tile_field_free(&build.field)
        return
    }
    if s.b.recording {
        r.started[r.count]=start
        r.count+=1
    }
    build.due=s.due
    if !host.content_submit(s.b.app,&build.ticket,build_job,build) {
        core.report(s.problems,core.NONE,"navigation.memory","No memory to schedule a navigation tile")
        build_job(build,jobs.OWNER)
    }
}

// The triangles of the static collision in a box that block filter (the
// agents of a class) into a build, up to NAV_TRIANGLES_MAX. False when not
// all of them fit.
@(private)
gather_triangles :: proc(build:^Build,physics:core.Ref(phys.Physics_State),box:mm.Aabb,filter:phys.Query_Filter) -> (complete,enough:bool) {
    size:=4096
    for {
        if resize(&build.vertices,size)!=nil || resize(&build.indices,size*2)!=nil {
            clear(&build.vertices);clear(&build.indices)
            return false,false
        }
        vertex_count,index_count,fit:=phys.static_triangles(physics,box,transmute([][3]f32)build.vertices[:],build.indices[:],filter)
        if fit || size>=NAV_TRIANGLES_MAX {
            base.truncate(&build.vertices,vertex_count)
            base.truncate(&build.indices,index_count)
            return fit,true
        }
        size*=4
    }
}

// The input of a zone into a build, and its hash: the collision the zone,
// grown by the half size of its class, touches, the bounds of the air or the
// water that hold it and the dry boxes in that water. False when not all of
// it fit.
@(private)
gather_zone :: proc(build:^Build,c:^Class_Mesh,b:^Navigation_Builds,physics:core.Ref(phys.Physics_State),zone:[3]i32) -> (complete,enough:bool) {
    box:=ai.nav_volume_zone_box(&c.volume,zone)
    margin:=c.volume_config.half+c.volume_config.voxel
    complete,enough=gather_triangles(build,physics,{box.min-margin,box.max+margin},c.filter)
    if !enough {return}
    clear(&build.spaces)
    clear(&build.holes)
    water:=c.class.space==.Water
    for limit in (b.water if water else b.air) {if mm.aabb_overlaps(limit,box) {append(&build.spaces,limit)}}
    if water {for hole in b.dry {if mm.aabb_overlaps({hole.min-margin,hole.max+margin},box) {append(&build.holes,hole)}}}
    config:=c.volume_config
    h:=base.hash64(mem.ptr_to_bytes(&config),0)
    h=base.hash64(mem.ptr_to_bytes(&box),h)
    h=base.hash_combine(h,triangles_hash(transmute([][3]f32)build.vertices[:],build.indices[:]))
    h=base.hash64(mem.slice_to_bytes(build.spaces[:]),h)
    h=base.hash64(mem.slice_to_bytes(build.holes[:]),h)
    build.hash=h|1
    return
}

// The input of a tile into a build, and its hash. False when not all of it
// fit. Without `collision` (only its areas or obstacles changed since its
// build began) and with the heightfield of its tile kept, the build takes a
// copy of that instead of the collision, which is not read: the hash is the
// same either way.
@(private)
gather :: proc(build:^Build,class:int,c:^Class_Mesh,b:^Navigation_Builds,physics:core.Ref(phys.Physics_State),coord:[2]i32,collision:bool,only_field:=false) -> (complete,enough:bool) {
    rect:=ai.nav_tile_rect(c.config,coord)
    margin:=ai.nav_build_margin(c.config)
    box:=mm.Aabb{{rect.min.x-margin,-1e9,rect.min.z-margin},{rect.max.x+margin,1e9,rect.max.z+margin}}
    for limit in b.bounds {
        box.min.y=min(box.min.y if box.min.y>-1e9 else limit.min.y,limit.min.y)
        box.max.y=max(box.max.y if box.max.y<1e9 else limit.max.y,limit.max.y)
    }
    ai.nav_tile_field_free(&build.field)
    build.from_field,build.low,build.high=false,box.min.y,box.max.y
    if kept:=field_find(b,class,coord,box.min.y,box.max.y);kept!=nil && !collision {
        if field,ok:=ai.nav_tile_field_clone(&kept.field);ok {
            if !b.replaying {b.fields_clock+=1;kept.used=b.fields_clock}
            build.field=field
            build.from_field,build.geometry=true,kept.geometry
            clear(&build.vertices)
            clear(&build.indices)
            complete,enough=true,true
        }
    }
    if !build.from_field {
        if only_field {return false,true}
        complete,enough=gather_triangles(build,physics,box,c.filter)
        if !enough {return}
        config:=c.config
        build.geometry=base.hash_combine(base.hash64(mem.ptr_to_bytes(&config),ai.NAV_BUILD_REVISION),triangles_hash(transmute([][3]f32)build.vertices[:],build.indices[:]))
    }
    clear(&build.volumes)
    // The deep ground under the water first: an area of a Nav_Area or an obstacle there wins.
    for water in b.water {
        if water.max.x<rect.min.x-margin || water.min.x>rect.max.x+margin || water.max.z<rect.min.z-margin || water.min.z>rect.max.z+margin {continue}
        deep:=water.max.y-locomotion.SWIM_DEFAULT.depth
        if !(deep>water.min.y) {continue}
        volume:=ai.Nav_Area_Volume{count=4,area=u8(AREA_WATER),min_y=water.min.y,max_y=deep}
        volume.points[0],volume.points[1],volume.points[2],volume.points[3]={water.min.x,water.min.z},{water.max.x,water.min.z},{water.max.x,water.max.z},{water.min.x,water.max.z}
        append(&build.volumes,volume)
    }
    for seen in b.areas.values {
        box:=seen.box
        if box.max.x<rect.min.x-margin || box.min.x>rect.max.x+margin || box.max.z<rect.min.z-margin || box.min.z>rect.max.z+margin {continue}
        append(&build.volumes,seen.volume)
    }
    // Obstacles after the areas: blocked wins.
    for seen in b.obstacles.values {
        box:=seen.box
        if !seen.blocks || box.max.x<rect.min.x-margin || box.min.x>rect.max.x+margin || box.max.z<rect.min.z-margin || box.min.z>rect.max.z+margin {continue}
        append(&build.volumes,seen.volume)
    }
    build.hash=base.hash64(mem.slice_to_bytes(build.volumes[:]),build.geometry)|1
    return
}

// The hash of a set of triangles, whatever their order: a query of the static
// collision gives them in the order of a tree that depends on how its shapes
// were added, which differs between the world that baked and one that reads
// the bake.
@(private)
triangles_hash :: proc(vertices:[][3]f32,indices:[]u32) -> u64 {
    sum:=u64(len(indices))
    for at:=0;at+2<len(indices);at+=3 {
        triangle:=[3][3]f32{vertices[indices[at]],vertices[indices[at+1]],vertices[indices[at+2]]}
        sum+=base.hash64(mem.ptr_to_bytes(&triangle),0)
    }
    return sum
}

@(private)
build_job :: proc(build:^Build,worker:int) {
    started:=time.tick_now()
    defer build.ns=time.duration_nanoseconds(time.tick_since(started))
    if build.air {
        if !build.volume_scratch_ready {ai.nav_volume_scratch_init(&build.volume_scratch);build.volume_scratch_ready=true}
        ai.nav_volume_data_free(&build.zone_result)
        build.status=ai.nav_volume_build(build.volume_config,build.zone,{vertices=build.vertices[:],indices=build.indices[:],spaces=build.spaces[:],holes=build.holes[:]},&build.volume_scratch,&build.zone_result)
        return
    }
    if !build.scratch_ready {ai.nav_build_scratch_init(&build.scratch);build.scratch_ready=true}
    ai.nav_tile_data_free(&build.result)
    if build.from_field {
        build.status=ai.nav_build_tile_again(build.config,build.coord,&build.field,build.volumes[:],&build.scratch,&build.result)
        return
    }
    build.status=ai.nav_build_tile(build.config,build.coord,{vertices=build.vertices[:],indices=build.indices[:],volumes=build.volumes[:]},&build.scratch,&build.result,field=&build.field)
}

// Puts the tiles of the builds due in this tick in their meshes, when they
// are still what the tile needs: how many builds ended and what their jobs
// took.
@(private)
builds_publish :: proc(n:^Navigation,b:^Navigation_Builds,problems:^core.Problems) -> (ended:int,ns:i64) {
    if b.replaying {
        for &item in b.replay.published {
            build:Build
            if !publication_hold(&build.outcome,&item) {
                core.report(problems,core.NONE,"navigation.memory","No memory to replay a tile")
                continue
            }
            publish_build(n,b,&build,problems)
            ended+=1
        }
        return
    }
    for build in b.builds {
        if !build.busy || build.uid!=0 && build.due>b.ticks {continue}
        if !host.content_available(b.app,&build.ticket) {continue}
        if b.recording {
            item:Build_Outcome
            if !publication_hold(&item,&build.outcome) {
                b.replay.valid=false
                core.report(problems,core.NONE,"navigation.memory","No memory to retain a tile for replay")
            } else {append(&b.replay.published,item)}
        }
        ended+=1
        ns+=build.ns
        publish_build(n,b,build,problems)
    }
    return
}

@(private)
publish_build :: proc(n:^Navigation,b:^Navigation_Builds,build:^Build,problems:^core.Problems) {
    build.busy=false
    b.looked+=1
    defer ai.nav_tile_data_free(&build.result)
    defer ai.nav_volume_data_free(&build.zone_result)
    defer ai.nav_tile_field_free(&build.field)
    if build.uid!=n.uid || build.class>=n.count {n.stats.discarded+=1;return}
    c:=&n.classes[build.class]
    if build.air {
        zone_publish(n,c,build,problems)
        return
    }
    // The heightfield of a build from the collision is that of what it read, whoever marked the
    // tile meanwhile: a mark of the collision since has the next build read it again.
    if !build.from_field && !b.replaying {
        if (build.status==.Built || build.status==.Empty) && build.field.block!=nil {field_keep(b,build)} else {field_drop(b,build.class,build.coord)}
    }
    key:=coord_key(build.coord)
    mark:=base.hash_map_ptr(&c.marks,key)
    if mark==nil {n.stats.discarded+=1;return}
    built:=mark^
    built.building=false
    mark_set(c,key,mark,built)
    if mark.stamp!=build.stamp {n.stats.discarded+=1;return}
    switch build.status {
    case .Built:
        build.result.hash=build.hash
        if class_tile_publish(c,build.result) {
            build.result={}
            mark.hash=build.hash
            n.stats.built+=1
            if build.from_field {n.stats.carved+=1}
            n.revision+=1
            links_mark(n,build.class,build.coord)
        } else {
            n.stats.failed+=1
            core.report(problems,core.NONE,"navigation.tiles","The mesh of class %q has no room for another tile: raise max_tiles in Navigation_Settings",base.text_get(n.classes[build.class].class.name[:]))
        }
    case .Empty:
        if ai.nav_mesh_remove_tile(&c.mesh,build.coord) {n.revision+=1;links_mark(n,build.class,build.coord)}
        mark.hash=build.hash
        n.stats.emptied+=1
    case .Invalid,.Out_Of_Memory,.Too_Large:
        n.stats.failed+=1
        core.report(problems,core.NONE,"navigation.build","A tile of class %q at %v failed to build (%v): check its class in Navigation_Settings and the collision there",base.text_get(n.classes[build.class].class.name[:]),build.coord,build.status)
    }
}

@(private)
zone_publish :: proc(n:^Navigation,c:^Class_Mesh,build:^Build,problems:^core.Problems) {
    key:=zone_key(build.zone)
    mark:=base.hash_map_ptr(&c.marks,key)
    if mark==nil {n.stats.discarded+=1;return}
    built:=mark^
    built.building=false
    mark_set(c,key,mark,built)
    if mark.stamp!=build.stamp {n.stats.discarded+=1;return}
    switch build.status {
    case .Built:
        build.zone_result.hash=build.hash
        if class_zone_publish(c,build.zone_result) {
            build.zone_result={}
            mark.hash=build.hash
            n.stats.built+=1
            n.revision+=1
        } else {
            n.stats.failed+=1
            core.report(problems,core.NONE,"navigation.tiles","The volume of class %q has no room for another zone: raise max_tiles in Navigation_Settings",base.text_get(c.class.name[:]))
        }
    case .Empty:
        if ai.nav_volume_remove_zone(&c.volume,build.zone) {n.revision+=1}
        mark.hash=build.hash
        n.stats.emptied+=1
    case .Invalid,.Out_Of_Memory,.Too_Large:
        n.stats.failed+=1
        core.report(problems,core.NONE,"navigation.build","A zone of class %q at %v failed to build (%v): check its class in Navigation_Settings",base.text_get(c.class.name[:]),build.zone,build.status)
    }
}

// Obstacles block the surface under them once they have been still long
// enough, and stop when they move; outside a run (the editor) they are still.
@(private)
obstacles_update :: proc(n:^Navigation,b:^Navigation_Builds,obstacles:^core.Table(Nav_Obstacle,.Read),colliders:^core.Table(phys.Collider,.Read),volumes:^core.Table(volume.Volume,.Read),splines:^core.Table(volume.Spline,.Read),transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),physics:core.Ref(phys.Physics_State),limits:Limits,time:core.Time,fresh:bool,problems:^core.Problems) {
    moved:=boxes_touched(obstacles,volumes,splines,transforms,parents,&b.obstacles_seen) |
           core.touched(colliders,&b.obstacle_colliders) || fresh
    // Unmoved, only those that settle need the tick.
    if !moved && b.settling==0 {return}
    seen,enough:=seen_reset(b,len(b.obstacles.values) if moved else 0,problems)
    if !enough {b.obstacles_seen={};return}
    running:=time.playing && time.dt>0
    b.settling=0
    b.looked+=u64(core.count(obstacles))+u64(len(seen))
    for i in 0..<core.count(obstacles) {
        e:=core.entity_at(obstacles,i)
        obstacle:=obstacles.values[i]
        at:=core.entity_map_index(&b.obstacles,e)
        if moved {
            pose,ok:=core.world_of(transforms,parents,e)
            if !ok {continue}
            box,volume,bounded:=obstacle_prism(volumes,splines,physics,e,pose)
            if !bounded {
                core.report(problems,e,"navigation.volume","A Nav_Obstacle needs a bounded Volume or a Collider: give its entity one")
                continue
            }
            if at<0 {
                core.entity_map_put(&b.obstacles,e,Area_Seen{box=box,volume=volume,instant=obstacle.settle<=0})
                at=core.entity_map_index(&b.obstacles,e)
                if at<0 {continue}
            } else if at<len(seen) {seen[at]=true}
            o:=&b.obstacles.values[at]
            if o.box!=box {
                if o.blocks {mark_box(n,o.box,limits,volumes=true,instant=o.instant || obstacle.settle<=0)}
                o.box=box
                o.volume=volume
                o.still=0
                o.blocks=false
            }
        } else if at<0 {continue}
        o:=&b.obstacles.values[at]
        o.instant=obstacle.settle<=0
        o.still+=time.dt if running else obstacle.settle
        if !o.blocks && o.still>=obstacle.settle {
            o.blocks=true
            mark_box(n,o.box,limits,volumes=true,instant=o.instant)
        }
        if !o.blocks {b.settling+=1}
    }
    for at:=len(seen)-1;at>=0;at-=1 {
        if seen[at] {continue}
        o:=&b.obstacles.values[at]
        if o.blocks {mark_box(n,o.box,limits,volumes=true,instant=o.instant)}
        core.entity_map_remove_at(&b.obstacles,at)
    }
}

// When the sections change: what a section that comes back covers is marked,
// to build or to check what its bake put there; the tiles and zones where
// only away sections are go, with what marks them.
@(private)
sections_update :: proc(n:^Navigation,b:^Navigation_Builds,limits:Limits,fresh:bool) {
    s:=&b.sections
    if s.hash==b.sections_seen && !fresh {return}
    b.sections_seen=s.hash
    for old in b.away {
        still:=false
        for box in s.away {if box==old {still=true;break}}
        if !still {mark_box(n,old,limits)}
    }
    clear(&b.away)
    if _,error:=append(&b.away,..s.away[:]);error!=nil {
        // What comes back is marked once there is memory to remember what went.
        b.sections_seen=0
        clear(&b.away)
    }
    if len(s.away)==0 {return}
    gone:=make([dynamic]u64,context.temp_allocator)
    for i in 0..<n.count {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        if volume {
            for &zone in c.volume.zones {
                if !zone.used || !sections_covered(s,ai.nav_volume_zone_box(&c.volume,zone.data.coord)) {continue}
                key:=zone_key(zone.data.coord)
                drop_geometry(n,i,key,volume)
                mark_remove(c,key)
            }
        } else {
            for &tile in c.mesh.tiles {
                if !tile.used || !sections_covered(s,tile.data.bounds) {continue}
                key:=coord_key(tile.data.coord)
                drop_geometry(n,i,key,volume)
                mark_remove(c,key)
            }
        }
        // Marks with nothing to keep there wait for nothing.
        clear(&gone)
        it:=base.hash_map_iterator(&c.marks)
        for key,mark in base.hash_map_iterate(&it) {
            if mark.building {continue}
            if !mark_present(c,key,volume) && sections_covered(s,mark_box_of(c,key,volume),!volume) {append(&gone,key)}
        }
        for key in gone {mark_remove(c,key)}
    }
}

// In a run, the tiles and zones that read only where the ground is not
// loaded go, as those of a section away, and are kept in
// paged; when what is not loaded changes, those it no longer covers come back
// from the bakes of the world, and are marked to build what the bakes do not
// have or what changed. The edited world keeps them all: the editor bakes its
// meshes.
@(private)
paging_update :: proc(n:^Navigation,b:^Navigation_Builds,unloaded:[]mm.Aabb,playing,fresh,reset:bool,app:^host.App,problems:^core.Problems) {
    if reset {for &paged in b.paged {base.hash_map_clear(&paged)}}
    seen:=base.hash_combine(b.unloaded,u64(playing))
    if seen==b.paged_seen && !fresh {return}
    b.paged_seen=seen
    boxes:=unloaded if playing else nil
    paging_restore(n,b,boxes,app,problems)
    if len(boxes)==0 {return}
    gone:=make([dynamic]u64,context.temp_allocator)
    for i in 0..<n.count {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        paged:=&b.paged[i]
        if volume {
            for &zone in c.volume.zones {
                if !zone.used {continue}
                coord:=zone.data.coord
                key:=zone_key(coord)
                if !boxes_cover(boxes,mark_box_of(c,key,true)) || !paged_put(paged,key,zone.data.hash) {continue}
                drop_geometry(n,i,key,volume)
                mark_remove(c,key)
            }
        } else {
            for &tile in c.mesh.tiles {
                if !tile.used {continue}
                coord:=tile.data.coord
                key:=coord_key(coord)
                if !boxes_cover(boxes,mark_box_of(c,key,false),true) || !paged_put(paged,key,tile.data.hash) {continue}
                drop_geometry(n,i,key,volume)
                mark_remove(c,key)
            }
        }
        // Marks with nothing to keep there wait for nothing.
        clear(&gone)
        it:=base.hash_map_iterator(&c.marks)
        for key,mark in base.hash_map_iterate(&it) {
            if !mark.building && boxes_cover(boxes,mark_box_of(c,key,volume),!volume) {append(&gone,key)}
        }
        for key in gone {if paged_put(paged,key,0) {mark_remove(c,key)}}
    }
}

// Reads again the tiles and zones of paged that the boxes no longer cover,
// one read of each bake for all of them, and marks them: the build checks
// them against the collision.
@(private)
paging_restore :: proc(n:^Navigation,b:^Navigation_Builds,boxes:[]mm.Aabb,app:^host.App,problems:^core.Problems) {
    back:[NAV_CLASS_CAPACITY]base.Hash_Map(u64)
    restored:=false
    for i in 0..<n.count {
        paged:=&b.paged[i]
        if paged.count==0 || !base.hash_map_init(&back[i],paged.count,context.temp_allocator) {continue}
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        it:=base.hash_map_iterator(paged)
        for key,hash in base.hash_map_iterate(&it) {
            if !boxes_cover(boxes,mark_box_of(c,key,volume),!volume) {base.hash_map_set(&back[i],key,hash^)}
        }
        it=base.hash_map_iterator(&back[i])
        for key in base.hash_map_iterate(&it) {base.hash_map_remove(paged,key)}
        restored||=back[i].count>0
    }
    if restored {bakes_restore(n,b,&back,app,problems)}
}

@(private)
bakes_restore :: proc(n:^Navigation,b:^Navigation_Builds,back:Bake_Keys,app:^host.App,problems:^core.Problems) {
    for bake in b.bakes {bake_load(n,b,bake.id,app,problems,b.replaying,back)}
    for i in 0..<n.count {
        c:=&n.classes[i]
        volume:=class_in_volume(n,i)
        it:=base.hash_map_iterator(&back[i])
        for key in base.hash_map_iterate(&it) {
            restored:=mark_present(c,key,volume)
            if mark:=mark_insert(c,key);mark!=nil {mark_set(c,key,mark,marked(mark^,!restored))}
            // The links of the neighbours that reach into one that came back are made again.
            if !volume && restored {links_mark(n,i,coord_of_key(key))}
        }
    }
}

// Keeps a tile or zone that went, with the hash of the one it had (0: none,
// which leaves one kept before). False without room.
@(private)
paged_put :: proc(paged:^base.Hash_Map(u64),key,hash:u64) -> bool {
    if paged.count>=paged.capacity && !base.hash_map_contains(paged,key) {
        grown:=base.hash_map_init(paged,64) if paged.capacity==0 else base.hash_map_grow(paged,paged.capacity*2)
        if !grown {return false}
    }
    value,_:=base.hash_map_insert(paged,key)
    if value==nil {return false}
    if hash!=0 {value^=hash}
    return true
}

// Whether the scenes that may hold a sidecar, or the registry, changed since the last look, or it left one waiting.
@(private)
bakes_changed :: proc(b:^Navigation_Builds,root:core.Ref(scene.Scene_Root),references:^core.Table(scene.Scene_Reference,.Read),registry:^asset.Registry) -> bool {
    scene_id:=root.scene if root.ptr!=nil else base.Asset_Id{}
    changed:=core.touched(references,&b.bakes_seen) || b.bake_root!=scene_id || b.bake_registry!=registry.revision || b.bakes_waiting
    b.bake_root,b.bake_registry=scene_id,registry.revision
    return changed
}

// The sidecar of the root scene (row -1) or of the active section of a row, if the assets have it.
@(private)
bake_of :: proc(root:core.Ref(scene.Scene_Root),references:^core.Table(scene.Scene_Reference,.Read),registry:^asset.Registry,row:int) -> (id:base.Asset_Id,ok:bool) {
    owner:=root.scene if root.ptr!=nil else base.Asset_Id{}
    if row>=0 {
        reference:=core.at(references,row)
        if scene.section_state(reference)!=.Active {return}
        owner=reference.loaded
    }
    if owner=={} {return}
    id=navmesh_id(owner)
    file,found:=asset.registry_find(registry,id)
    return id,found && file.kind==NAVMESH_KIND
}

// Keep active sidecars in traversal order, moving each existing id into the
// prefix once. A missing sidecar is a scene that builds from collision.
@(private)
bakes_update :: proc(n:^Navigation,b:^Navigation_Builds,root:core.Ref(scene.Scene_Root),
    references:^core.Table(scene.Scene_Reference,.Read),app:^host.App,problems:^core.Problems,
    fresh,adopt:bool,
) {
    if app.assets==nil {clear(&b.bakes);b.bakes_waiting=true;return}
    if !bakes_changed(b,root,references,&app.assets.registry) && !fresh {return}
    b.bakes_waiting=false
    kept:=0
    for row in -1..<core.count(references) {
        id:=bake_of(root,references,&app.assets.registry,row) or_continue
        at:=0
        for at<len(b.bakes) && b.bakes[at].id!=id {at+=1}
        if at<kept {continue}
        if !adopt && bake_file(b,id,app)==nil {b.bakes_waiting=true;continue}
        if at==len(b.bakes) {
            if _,err:=append(&b.bakes,Bake_Version{id,host.file_stamp(app.assets,id)});err!=nil {
                b.bakes_waiting=true
                core.report(problems,core.NONE,"navigation.memory","No memory to track scene bakes")
                return
            }
            if !adopt {bake_load(n,b,id,app,problems,b.replaying)}
        }
        b.bakes[kept],b.bakes[at]=b.bakes[at],b.bakes[kept]
        kept+=1
    }
    base.truncate(&b.bakes,kept)
}

// The hash of the tiles of a class over a box, those that went in a run with
// the hash they had, and whether they settled; 0 for a box too big for the
// coarse graph to cross it.
@(private)
region_hash :: proc(c:^Class_Mesh,paged:^base.Hash_Map(u64),box:mm.Aabb) -> (h:u64,settled:bool) {
    low,high:=ai.nav_mesh_coord(&c.mesh,box.min),ai.nav_mesh_coord(&c.mesh,box.max)
    if i64(high.x)-i64(low.x)>4096 || i64(high.y)-i64(low.y)>4096 {return 0,true}
    config:=c.config
    h=base.hash64(mem.ptr_to_bytes(&config))
    for z in low.y-1..=high.y+1 {
        for x in low.x-1..=high.x+1 {
            key:=coord_key({x,z})
            if mark:=base.hash_map_ptr(&c.marks,key);mark!=nil && (mark.dirty && !mark.unloaded || mark.building || mark.links) {return 0,false}
            tile:=ai.nav_mesh_tile_at(&c.mesh,{x,z})
            hash:=tile.data.hash if tile!=nil else base.hash_map_get(paged,key)
            if hash==0 {continue}
            h=base.hash_combine(base.hash_combine(h,key),hash)
        }
    }
    return h,true
}

// The hash of the zones of a class of a volume over a box, those that went in
// a run with the hash they had, and whether they settled; 0 for a box with no
// zone, or too big for the coarse graph to cross it.
@(private)
region_hash_volume :: proc(c:^Class_Mesh,paged:^base.Hash_Map(u64),box:mm.Aabb) -> (h:u64,settled:bool) {
    low,high:=ai.nav_volume_coord(&c.volume,box.min)-1,ai.nav_volume_coord(&c.volume,box.max)+1
    if i64(high.x-low.x+1)*i64(high.y-low.y+1)*i64(high.z-low.z+1)>1<<16 {return 0,true}
    config:=c.volume_config
    h=base.hash64(mem.ptr_to_bytes(&config))
    zones:=0
    for z in low.z..=high.z {
        for y in low.y..=high.y {
            for x in low.x..=high.x {
                key:=zone_key({x,y,z})
                if mark:=base.hash_map_ptr(&c.marks,key);mark!=nil && (mark.dirty && !mark.unloaded || mark.building) {return 0,false}
                zone:=ai.nav_volume_zone_at(&c.volume,{x,y,z})
                hash:=zone.data.hash if zone!=nil else base.hash_map_get(paged,key)
                if hash==0 {continue}
                h=base.hash_combine(base.hash_combine(h,key),hash)
                zones+=1
            }
        }
    }
    return h if zones>0 else 0,true
}

// Makes again the region of the coarse graph of a section here whose tiles
// or zones settled with other hashes than it was made from, one at a time
// and over ticks (the border of a volume a zone a tick, the ways
// NAV_COARSE_EXPANDED nodes a tick), starting again when what it is made from
// or the sections change meanwhile. Only when a tile, a zone or a section
// changed since it last looked, or a region is on its way.
@(private)
coarse_update :: proc(n:^Navigation,b:^Navigation_Builds,problems:^core.Problems) {
    s:=&b.sections
    if n.revision==b.coarse_revision && s.hash==b.coarse_sections && !b.region_busy {return}
    waiting,going:=false,false
    next:struct {class:int,item:int,hash:u64}
    next.class=-1
    // The portals toward a section away stay: its mesh is not there to show them again.
    for i in 0..<n.count {
        volume:=class_in_volume(n,i)
        c:=&n.classes[i]
        for item,k in s.items {
            if !item.here {continue}
            on_its_way:=b.region_busy && b.region_class==i && b.region.key==item.key
            h:u64
            settled:bool
            if volume {h,settled=region_hash_volume(c,&b.paged[i],item.box)} else {h,settled=region_hash(c,&b.paged[i],item.box)}
            if !settled {waiting=true;going|=on_its_way;continue}
            if h==0 {
                // No free space of the class there: what flies or swims crosses it straight.
                if volume && ai.nav_coarse_remove(&c.coarse,item.key) {n.revision+=1}
                continue
            }
            if region:=ai.nav_coarse_region(&c.coarse,item.key);region!=nil && region.hash==h {continue}
            waiting=true
            if on_its_way && b.region.hash==h {going=true;continue}
            if next.class<0 {next={i,k,h}}
        }
    }
    if !going || b.region_sections!=s.hash {b.region_busy=false}
    if !b.region_busy && next.class>=0 {
        i:=next.class
        c:=&n.classes[i]
        item:=s.items[next.item]
        volume:=class_in_volume(n,i)
        if len(b.query.points)==0 && !ai.nav_query_init(&b.query,1<<15) || volume && len(b.volume_query.points)==0 && !ai.nav_volume_query_init(&b.volume_query,1<<16) {
            core.report(problems,core.NONE,"navigation.memory","No memory to find the ways of the coarse graph")
            return
        }
        ok:bool
        if volume {
            ok=ai.nav_coarse_begin_region_volume(&b.region,&c.coarse,&c.volume,item.key,next.hash,item.box,s.away_keys[:])
        } else {
            filter:=coarse_filter(n,c)
            ok=ai.nav_coarse_begin_region(&b.region,&c.coarse,&c.mesh,&filter,item.key,next.hash,item.box,sections_region_of,s,s.away_keys[:])
        }
        if ok {b.region_busy,b.region_class,b.region_sections=true,i,s.hash} else {coarse_no_memory(c,problems)}
    }
    if b.region_busy {
        c:=&n.classes[b.region_class]
        status:ai.Nav_Coarse_Status
        if class_in_volume(n,b.region_class) {
            status=ai.nav_coarse_step_region_volume(&b.region,&c.coarse,&c.volume,&b.volume_query,sections_region_of,s,NAV_COARSE_EXPANDED)
        } else {
            filter:=coarse_filter(n,c)
            status=ai.nav_coarse_step_region(&b.region,&c.coarse,&c.mesh,&b.query,&filter,NAV_COARSE_EXPANDED)
        }
        switch status {
        case .Running:
        case .Done:
            if !b.region.complete {
                core.report(problems,core.NONE,"navigation.coarse","A section crosses its border in more places than the coarse graph keeps (%d portals): agents far from the players take only some of them",ai.NAV_REGION_PORTALS)
            }
            b.region_busy=false
            n.stats.regions+=1
            n.revision+=1
        case .Failed:
            b.region_busy=false
            coarse_no_memory(c,problems)
            n.revision+=1
        }
    }
    if !waiting {b.coarse_revision,b.coarse_sections=n.revision,s.hash}
}

// What an agent of a class of the surface crosses on the way between two portals.
@(private)
coarse_filter :: proc(n:^Navigation,c:^Class_Mesh) -> ai.Nav_Filter {
    class:=c.class
    return filter_make(&n.settings,Nav_Areas(1<<u64(AREA_WATER)),{up=class.jump_up,across=class.jump_across,down=class.drop})
}

@(private)
coarse_no_memory :: proc(c:^Class_Mesh,problems:^core.Problems) {
    core.report(problems,core.NONE,"navigation.coarse","The coarse graph of class %q has no memory for a section: agents far from the players cross it in a straight line",base.text_get(c.class.name[:]))
}
