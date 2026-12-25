package mirai_physics

import cmath "core:math"
import "core:mem"
import "mirai:std/base"
import math "mirai:std/math"

Fluid_Handle :: distinct base.Handle

Fluid_Shape :: enum u32 {
    Plane, // everything under the height of its position: an ocean
    Prism, // the column over the loop of its points seen from above, from its depth under the height of its position up to that height: a lake, a pool, the air of a room
    Round, // a sphere, a capsule or a cylinder turned any way, from its depth under its highest point up: a hull, a dome, a round pool
    Path,  // water along the curve of its points, with their width, depth and speed (fluid_path.odin)
    Vessel, // the liquid in a vessel of revolution about the vertical through its position, its floor: its points give the radius of the inside (x) at each height (y), bottom up; its volume sets the level (fluid_vessel.odin)
}

// A volume of fluid, or of air with density zero: a dry prism or round takes the fluid of lower priority out of
// where it is, as a base under the sea or the air of a room that floods. Fluids do not overlap each other and dry
// ones do not overlap each other; where two would, the one of higher priority decides.
Fluid_Desc :: struct {
    shape:Fluid_Shape,
    position:Vec3,     // a point of the surface of a plane or a prism; the center of a round
    depth:f32,         // m from the surface of a prism to its floor; of a round, from its highest point: its whole height, or less where water came back into its air
    axis:Vec3,         // of a round, of length 1
    radius,half:f32,   // of a round: across its axis, and along it from its center to an end, without the round ends of caps
    caps:b32,          // of a round: its ends are half spheres; with half 0, a sphere
    density:f32,       // kg/m3: 1000 fresh water, 1025 the sea; zero is dry, only for a prism or a round without waves
    viscosity:f32,     // Pa s, dynamic: the drag of a slow body follows it (fluid_drag_factor); 0 keeps the drag coefficient of its shape at every speed
    surface_tension:f32, // N/m, against the air; 0 none
    volume:f32,        // m3 of liquid in a vessel; past what it holds, it is full to its rim
    motion:Fluid_Motion, // of the liquid in a vessel as it moves (fluid_slosh.odin); Still for any other shape
    ambient:f32,       // kg/m3 of what surrounds a vessel's fluid (the air): a sheet feels g (rho - ambient) / rho
    pour:f32,          // m3/s poured into the middle of a vessel (Shallow or Vof); what passes its rim spills
    pour_height:f32,   // m over the vessel's floor the stream leaves its spout from; 0: at the surface, no fall
    pour_spout:f32,    // m across the spout the stream leaves; 0: POUR_SPOUT
    pour_form:Pour_Form, // how a Vof vessel takes the pour: Source, without momentum; Stream, a jet or its drops that push the liquid
    cells:u32,         // across the volume of fluid of a vessel (Vof): VOF_CELLS_LEAST to VOF_CELLS; 0 VOF_CELLS_DEFAULT
    form:Vof_Form,     // of the volume of fluid of a vessel
    forces:Vof_Forces, // of the volume of fluid of a vessel past gravity: None, Viscous, or Capillary (viscous and surface tension)
    mode:Vof_Mode,     // where the volume of fluid of a vessel steps: Cpu, Gpu_View or Gpu_Synced
    passes:Vof_Passes, // of Minimal's relaxation of its pressure: By_Mode, Until_Solved, or All of them
    wetting:f32,       // of a Capillary volume of fluid, cos of its liquid's contact angle with the vessel's wall (Brackbill et al. eq. 53), -1 to 1: 0 meets it at 90 degrees
    carrier:Body_Handle, // the dynamic body a vessel rides on, which its liquid acts back on (fluid_carried.odin); none
    box:f32,           // m: half the depth along z of a vessel that is a prism of its profile (fluid_vessel.odin), whose x is then half its width along x; 0 a solid of revolution
    obstacle:[3]f32,   // of a box: a block on its floor across its depth, from x [0] to [1] (m from its axis) and [2] m high; [2] 0 none
    gate:f32,          // of a box: m from its axis along x where a wall holds its liquid on the -x side (a dam); 0 none
    gate_open:bool,    // the gate is lifted: the dam breaks (in a Shallow or Vof vessel). Closing it fills the vessel again behind it
    tilt:f32,          // rad a box is rolled about its z, +x side up (fluid_slosh.odin: its liquid feels the gravity of its own frame); 0 upright
    current:Vec3,      // m/s in the world; of a path, across (x) and up (y), z zero
    priority:i32,
    user_data:u64,
    waves:Fluid_Waves, // of a plane or a prism, in the world; a round and a path hold still
}

// Slot of a fluid; the points of a path or a prism are in World.fluid_paths. Plain data, copied by snapshots.
@(private)
Fluid :: struct {
    user_data:u64,
    position:Vec3,
    current:Vec3,
    axis:Vec3,
    radius,half:f32,
    caps:b32,
    depth:f32,
    density:f32,
    viscosity:f32,
    surface_tension:f32,
    volume:f32,     // m3 of liquid in a vessel
    capacity:f32,   // m3 a vessel holds to its rim
    priority:i32,
    shape:Fluid_Shape,
    generation:u32, // odd while the slot is in use
    next_free:i32,
    reach:f32,      // m the waves reach over and under the still surface
    path_count:u32,
    bounds:Aabb,    // the box it fills; a plane reaches without end sideways and down
    // The sloshing of the liquid in a vessel (fluid_slosh.odin), kept through fluid_set.
    motion:Fluid_Motion,
    slosh:[2]f32,      // m: the height of the wave of its first mode at the wall, toward +x and +z of the world
    slosh_rate:[2]f32, // m/s
    slosh2:[2]f32,     // m: of its second mode
    slosh2_rate:[2]f32,
    slosh_radius:f32,  // m of the free surface: the radius of the cylinder of the mode
    slosh_depth:f32,   // m of that cylinder that holds the volume
    slosh_reach:f32,   // m the wave reaches at the wall: the level under it, the rim over it; 0 holds still
    was:[3]f32,        // the floor in the world at the last step
    was_rate:[3]f32,   // m/s the floor moved at over the last step (a carried one's, the slosh mass's point)
    lift:f64,          // m/s2 that point rose by over the last step: the vertical acceleration m1 resists
    steps:u32,         // the steps it has been seen over, to 2: its acceleration needs two
    resisting:f32,     // of its slosh masses the share that resists the carrier's vertical acceleration apart; the rest is in its mass
    _:f32,
    ambient:f32,       // kg/m3, as Fluid_Desc
    pour:f32,          // m3/s, as Fluid_Desc
    pour_height:f32,   // m, as Fluid_Desc
    pour_spout:f32,    // m, as Fluid_Desc
    poured:f32,        // m3/s poured in the last step: a rise over it disturbs the stream (pour_entrains)
    entrained:f32,     // m3 of air the stream's cavity took in the last step; 0 none
    entrained_speed:f32, // m/s down of the stream where it entered
    wetting:f32,       // as Fluid_Desc
    entrained_radius:f32, // m: the Hinze radius of the bubbles of that air (pour_hinze); 0 unknown
    pour_form:Pour_Form, // as Fluid_Desc
    box:f32,           // as Fluid_Desc
    obstacle:[3]f32,   // as Fluid_Desc
    gate:f32,          // as Fluid_Desc
    gate_open:b32,     // as Fluid_Desc
    tilt:f32,          // as Fluid_Desc
    impact:f32,        // m/s toward a wall of the liquid that met one in the last step (vof_walls_met, shallow_walls_met); 0 none
    impact_volume:f32, // m3 of it
    pocket:f32,        // m3 of air a wave holds trapped against a wall (vof_walls_met)
    pocket_new:f32,    // m3 it grew by in the last step, past a quarter of a cell; 0 none
    pocket_section:f32, // m: the radius of a semicircle of the pocket's cross-section on the wall (its air over its length along it)
    pocket_under:f32,   // m from the floor under it up to its middle, Topliss's d
    pocket_over:f32,    // m from its middle up to the liquid's surface over it, Topliss's h
    vof:u32,           // the volume of fluid of the vessel in World.fluid_vofs, plus 1; 0 none
    carrier:Body_Handle, // as Fluid_Desc
    waves:Fluid_Waves,
}

// The fluid at a point. `height` is the surface over a point in the fluid, under a point above it, or the
// underside of the fluid over a point below all of it, whose normal then faces down.
Fluid_Sample :: struct {
    height:f32,
    normal:Vec3,
    current:Vec3,  // m/s, world
    density:f32,   // kg/m3 at the point: zero above the surface and in a dry box
    fluid:Fluid_Handle,
}

// Most dry boxes taken out of the column of one point; more in the same column are ignored.
FLUID_COLUMN_DRY :: 8

@(private)
fluid_read :: #force_inline proc "contextless" (w:^World,h:Fluid_Handle) -> (^Fluid,i32) {
    index:=base.handle_index(base.Handle(h))
    generation:=base.handle_generation(base.Handle(h))
    if index>=u32(w.fluid_high) || generation&1==0 || w.fluids[index].generation!=generation {return nil,-1}
    return &w.fluids[index],i32(index)
}
@(private)
fluid_get :: #force_inline proc "contextless" (w:^World,h:Fluid_Handle) -> (^Fluid,i32) {
    f,index:=fluid_read(w,h)
    if f!=nil {stamp(w,.Fluids,index)}
    return f,index
}

@(private) fluid_handle :: #force_inline proc "contextless" (w:^World,index:i32) -> Fluid_Handle {
    return Fluid_Handle(base.handle_make(u32(index),w.fluids[index].generation))
}

@(private)
fluid_desc_valid :: proc "contextless" (d:Fluid_Desc,points:[]Path_Point) -> bool {
    if !finite(d.position) || !finite(d.current) {return false}
    if !(d.density>=0 && d.density<=max(f32)) {return false}
    if !(d.viscosity>=0 && d.viscosity<=max(f32)) || !(d.surface_tension>=0 && d.surface_tension<=max(f32)) {return false}
    if !waves_valid(d.waves) {return false}
    if d.motion>max(Fluid_Motion) || d.motion!=.Still && d.shape!=.Vessel {return false}
    if !(d.ambient>=0 && d.ambient<=max(f32)) || !(d.pour>=0 && d.pour<=max(f32)) || d.pour>0 && d.motion!=.Shallow && d.motion!=.Vof {return false}
    if !(d.pour_height>=0 && d.pour_height<=max(f32)) || !(d.pour_spout>=0 && d.pour_spout<=max(f32)) {return false}
    if d.cells!=0 && (d.cells<VOF_CELLS_LEAST || d.cells>VOF_CELLS) || d.form>max(Vof_Form) || d.forces>max(Vof_Forces) || !(d.wetting>=-1 && d.wetting<=1) || d.pour_form>max(Pour_Form) {return false}
    if !vessel_box_valid(d) {return false}
    switch d.shape {
    case .Plane: return d.density>0
    // A spectral sea fills a plane alone; a dry box holds no waves nor ripples, a river only still water across.
    case .Prism: return d.waves.model!=.Fourier && (d.density>0 || (d.waves.count==0 && d.waves.ripple_cell==0)) && d.depth>0 && d.depth<=max(f32) && prism_valid(points)
    case .Round:
        long:=dot(d.axis,d.axis)
        return d.waves=={} && finite(d.axis) && abs(long-1)<1e-3 && d.radius>0 && d.radius<=max(f32) && d.half<=max(f32) &&
            (d.half>0 || bool(d.caps) && d.half==0) && d.depth>0 && d.depth<=max(f32)
    case .Path:  return d.waves.model!=.Fourier && d.waves.count==0 && d.density>0 && d.current.z==0 && path_valid(points)
    // A vessel holds still liquid: no waves, no ripples yet, no current.
    case .Vessel: return d.waves.model!=.Fourier && d.waves.count==0 && d.waves.ripple_cell==0 && d.density>0 && d.current==0 && d.volume>0 && d.volume<=max(f32) && vessel_profile_valid(points)
    }
    return false
}

// The loop of a prism: 3 to FLUID_PATH_POINTS finite points that close some area.
@(private)
prism_valid :: proc "contextless" (points:[]Path_Point) -> bool {
    if len(points)<3 || len(points)>FLUID_PATH_POINTS {return false}
    for p in points {if !finite(p.position) {return false}}
    area:=abs(math.loop_area(points))
    return area>0 && area<=max(f32)
}

// The points of a path, whose curve its surface follows (math.path_at), each no higher than the one
// before, or the loop of a prism; zero for a plane or a handle that is gone.
fluid_path :: proc(w:^World,h:Fluid_Handle,out:^[FLUID_PATH_POINTS]Path_Point) -> int {
    f,index:=fluid_read(w,h)
    if f==nil {return 0}
    return copy(out[:],fluid_points(w,index))
}

@(private)
fluid_points :: #force_inline proc "contextless" (w:^World,index:i32) -> []Path_Point {
    return w.fluid_paths[index][:w.fluids[index].path_count]
}

fluid_valid :: proc(w:^World,h:Fluid_Handle) -> bool {
    f,_:=fluid_read(w,h)
    return f!=nil
}

// Null when the description is not usable (a dry plane, a round without size or with waves, a prism without depth or area or with more than
// FLUID_PATH_POINTS points, a dry prism with waves or ripples, a dry path, one with waves or a current along it, with
// fewer than two points or more than FLUID_PATH_POINTS, a point without width or depth or over the one
// before it, values that are not finite, waves of no length or of no direction) or World_Desc.fluid_capacity
// is exhausted. points: of a Path, in the world, one higher than the one before lowered to it; of a Prism,
// its loop (only x and z count).
fluid_create :: proc(w:^World,desc:Fluid_Desc,points:[]Path_Point={}) -> Fluid_Handle {
    if !fluid_desc_valid(desc,points) || !fluid_scratch_make(w) {return {}}
    index:=w.fluid_free
    if index<0 && int(w.fluid_high)>=len(w.fluids) {
        w.stats.fluid_capacity_exhausted+=1
        return {}
    }
    // The ripple grids, with the first fluid that has them, and the grid of a spectral sea are made here, not in
    // a step: without memory for them the fluid is not made, and the world is as it was.
    if desc.waves.ripple_cell>0 && !ripples_room(w) {return {}}
    if (desc.motion==.Shallow || desc.motion==.Vof) && !shallows_room(w) {return {}}
    if desc.motion==.Vof && !vofs_room(w) {return {}}
    if !fluid_spectrum_ready(w,index>=0?index:w.fluid_high,desc) {return {}}
    if desc.waves.ripple_cell>0 {ripples_start(w)}
    if desc.motion==.Shallow || desc.motion==.Vof {shallows_start(w)}
    if desc.motion==.Vof {vofs_start(w)}
    if index>=0 {
        w.fluid_free=w.fluids[index].next_free
    } else {
        index=w.fluid_high
        w.fluid_high+=1
    }
    w.fluid_count+=1
    stamp(w,.Fluids,index)
    fluid_put(w,index,desc,points,w.fluids[index].generation+1)
    refreshed:=fluid_spectra_refresh(w)
    assert(refreshed,"the grid of the sea was made before it")
    fluid_changed(w,w.fluids[index].bounds)
    carried_changed(w,{},fluid_carried_key(&w.fluids[index]))
    return fluid_handle(w,index)
}

fluid_destroy :: proc(w:^World,h:Fluid_Handle) {
    f,index:=fluid_get(w,h)
    if f==nil {return}
    fluid_changed(w,f.bounds)
    vof_release(w,index)
    carried:=fluid_carried_key(f)
    f^={generation=f.generation+1,next_free=w.fluid_free}
    carried_changed(w,carried,{})
    w.fluid_free=index
    w.fluid_count-=1
}

// Changes a fluid in place, as a room that floods; wakes what it covered and what it covers now. False,
// changing nothing, for a description that is not usable or without memory for its grids.
fluid_set :: proc(w:^World,h:Fluid_Handle,desc:Fluid_Desc,points:[]Path_Point={}) -> bool {
    f,index:=fluid_read(w,h)
    if f==nil || !fluid_desc_valid(desc,points) {return false}
    if desc.waves.ripple_cell>0 && !ripples_room(w) {return false}
    if (desc.motion==.Shallow || desc.motion==.Vof) && !shallows_room(w) {return false}
    if desc.motion==.Vof && !vofs_room(w) {return false}
    if !fluid_spectrum_ready(w,index,desc,&f.waves) {return false}
    if desc.waves.ripple_cell>0 {ripples_start(w)}
    if desc.motion==.Shallow || desc.motion==.Vof {shallows_start(w)}
    if desc.motion==.Vof {vofs_start(w)}
    stamp(w,.Fluids,index)
    before:=f.bounds
    carried:=fluid_carried_key(f)
    fluid_put(w,index,desc,points,f.generation)
    refreshed:=fluid_spectra_refresh(w)
    assert(refreshed,"the grid of the sea was made before it")
    fluid_changed(w,before)
    fluid_changed(w,f.bounds)
    carried_changed(w,carried,fluid_carried_key(f))
    return true
}

fluid_desc :: proc(w:^World,h:Fluid_Handle) -> (desc:Fluid_Desc,ok:bool) {
    f,_:=fluid_read(w,h)
    if f==nil {return}
    desc={shape=f.shape,position=f.position,depth=f.depth,axis=f.axis,radius=f.radius,half=f.half,caps=f.caps,density=f.density,viscosity=f.viscosity,surface_tension=f.surface_tension,current=f.current,priority=f.priority,user_data=f.user_data,waves=f.waves,motion=f.motion,ambient=f.ambient,pour=f.pour,pour_height=f.pour_height,pour_spout=f.pour_spout,pour_form=f.pour_form,box=f.box,obstacle=f.obstacle,gate=f.gate,gate_open=bool(f.gate_open),tilt=f.tilt,wetting=f.wetting,carrier=f.carrier,cells=f.vof>0 && int(f.vof)<=len(w.fluid_vofs)?w.fluid_vofs[f.vof-1].n:0,form=f.vof>0 && int(f.vof)<=len(w.fluid_vofs)?w.fluid_vofs[f.vof-1].form:.Minimal,forces=f.vof>0 && int(f.vof)<=len(w.fluid_vofs)?w.fluid_vofs[f.vof-1].forces:.None,mode=f.vof>0 && int(f.vof)<=len(w.fluid_vofs)?w.fluid_vofs[f.vof-1].mode:.Cpu,passes=f.vof>0 && int(f.vof)<=len(w.fluid_vofs)?w.fluid_vofs[f.vof-1].passes:.By_Mode}
    // A vessel is described from its floor and by its volume; the level is the height that holds it.
    if f.shape==.Vessel {desc.position.y,desc.depth,desc.volume=f.position.y-f.depth,0,f.volume}
    return desc,true
}

// The box a fluid fills; a plane reaches without end sideways and down.
fluid_bounds :: proc(w:^World,h:Fluid_Handle) -> Aabb {
    f,_:=fluid_read(w,h)
    return f!=nil?f.bounds:{}
}

// The live fluids and dry boxes whose bounds meet `box`, in slot order; writes up to len(out) of them after
// the first `skip` and returns how many there are in all.
fluids_overlap :: proc(w:^World,box:Aabb,out:[]Fluid_Handle,skip:=0) -> int {
    count:=0
    for &f,i in w.fluids[:w.fluid_high] {
        if f.generation&1==0 || !math.aabb_overlaps(f.bounds,box) {continue}
        if at:=count-skip;at>=0 && at<len(out) {out[at]=fluid_handle(w,i32(i))}
        count+=1
    }
    return count
}

// Whether two fluids or dry boxes meet: a point that both columns hold between bottom and surface, by the
// rule every reader follows (fluid_spot). It looks at points of each about FLUID_MEET_STEP apart over its
// surface, its middle and its floor, just inside them; a plane holds every point under it. False for a
// handle that is gone.
fluids_meet :: proc(w:^World,a,b:Fluid_Handle) -> bool {
    fa,ia:=fluid_read(w,a)
    fb,ib:=fluid_read(w,b)
    if fa==nil || fb==nil || !math.aabb_overlaps(fa.bounds,fb.bounds) {return false}
    if fa.shape==.Plane && fb.shape==.Plane {return true}
    return fluid_reaches(w,ia,ib) || fluid_reaches(w,ib,ia)
}

@(private) FLUID_MEET_STEP :: 1     // m between the points fluids_meet looks at
@(private) FLUID_MEET_POINTS :: 256 // most of them along a side of the box of a prism, an edge of it or a segment of a path
@(private) FLUID_MEET_INSET :: 0.999

// Whether a point of fluid `from`, of those fluids_meet looks at, is held by fluid `into`.
@(private)
fluid_reaches :: proc "contextless" (w:^World,from,into:i32) -> bool {
    held :: proc "contextless" (w:^World,into:i32,p:Vec3) -> bool {
        spot:=fluid_spot(w,into,p)
        return spot.inside && p.y>=spot.bottom && p.y<=spot.top
    }
    pieces :: proc "contextless" (long:f32) -> int {return clamp(int(cmath.ceil(long/FLUID_MEET_STEP)),1,FLUID_MEET_POINTS)}
    f:=&w.fluids[from]
    switch f.shape {
    case .Plane:
    case .Prism:
        // Over the loop, at points of a grid inside it and along its edges just inside them.
        points:=fluid_points(w,from)
        heights:=[3]f32{f.position.y-f.depth*FLUID_MEET_INSET,f.position.y-0.5*f.depth,f.position.y-f.depth*(1-FLUID_MEET_INSET)}
        b:=f.bounds
        nx,nz:=pieces(b.max.x-b.min.x),pieces(b.max.z-b.min.z)
        for i in 0..=nx {
            for k in 0..=nz {
                x,z:=b.min.x+(b.max.x-b.min.x)*f32(i)/f32(nx),b.min.z+(b.max.z-b.min.z)*f32(k)/f32(nz)
                if math.loop_depth(points,x,z)<=0 {continue}
                for y in heights {if held(w,into,{x,y,z}) {return true}}
            }
        }
        turn:=math.loop_area(points)>0?f32(1):-1
        for a,j in points {
            d:=points[(j+1)%len(points)].position-a.position
            inward:=-turn*normalize(Vec3{d.z,0,-d.x})*(1-FLUID_MEET_INSET)
            n:=pieces(length(d))
            for k in 0..<n {
                p:=a.position+d*(f32(k)/f32(n))+inward
                for y in heights {if held(w,into,{p.x,y,p.z}) {return true}}
            }
        }
    case .Vessel:
        // At points of a grid over its box, through the stretch of liquid of each.
        b:=f.bounds
        nx,nz:=pieces(b.max.x-b.min.x),pieces(b.max.z-b.min.z)
        for i in 0..=nx {
            for k in 0..=nz {
                p:=Vec3{b.min.x+(b.max.x-b.min.x)*f32(i)/f32(nx),0,b.min.z+(b.max.z-b.min.z)*f32(k)/f32(nz)}
                spot:=fluid_spot(w,from,p)
                if !spot.inside {continue}
                for t in ([3]f32{1-FLUID_MEET_INSET,0.5,FLUID_MEET_INSET}) {
                    if held(w,into,{p.x,spot.bottom+(spot.top-spot.bottom)*t,p.z}) {return true}
                }
            }
        }
    case .Round:
        // Along the columns of a grid over it, its middle on one of them.
        b:=f.bounds
        nx,nz:=2*pieces(0.5*(b.max.x-b.min.x)),2*pieces(0.5*(b.max.z-b.min.z))
        for i in 0..=nx {
            for k in 0..=nz {
                x,z:=b.min.x+(b.max.x-b.min.x)*f32(i)/f32(nx),b.min.z+(b.max.z-b.min.z)*f32(k)/f32(nz)
                spot:=fluid_spot(w,from,{x,0,z})
                if !spot.inside {continue}
                for t in ([3]f32{1-FLUID_MEET_INSET,0.5,FLUID_MEET_INSET}) {if held(w,into,{x,spot.bottom+(spot.top-spot.bottom)*t,z}) {return true}}
            }
        }
    case .Path:
        points:=fluid_points(w,from)
        for j in 0..<len(points)-1 {
            n:=pieces(length(points[j+1].position-points[j].position))
            for k in 0..=n {
                p,tangent:=math.path_at(points,j,f32(k)/f32(n))
                across:=0.5*p.width*FLUID_MEET_INSET*normalize(Vec3{-tangent.z,0,tangent.x})
                for side in ([3]f32{-1,0,1}) {
                    for depth in ([3]f32{1-FLUID_MEET_INSET,0.5,FLUID_MEET_INSET}) {
                        if held(w,into,p.position+side*across-{0,depth*p.height,0}) {return true}
                    }
                }
            }
        }
    }
    return false
}

// Makes slot index the fluid of a valid description, of that generation.
@(private)
fluid_put :: proc(w:^World,index:i32,d:Fluid_Desc,points:[]Path_Point,generation:u32) {
    f:=&w.fluids[index]
    prior:=f.waves
    vof:=f.vof
    // The same liquid in the same vessel goes on sloshing where it is moved, as it fills or empties.
    sloshing:=generation==f.generation && f.shape==.Vessel && d.shape==.Vessel && f.motion==d.motion && d.motion!=.Still
    slosh,slosh_rate,slosh2,slosh2_rate,was,was_rate,lift,steps:=f.slosh,f.slosh_rate,f.slosh2,f.slosh2_rate,f.was,f.was_rate,f.lift,f.steps
    poured:=f.poured
    was_open:=bool(f.gate_open)
    f^={user_data=d.user_data,position=d.position,current=d.current,density=d.density,viscosity=d.viscosity,surface_tension=d.surface_tension,volume=d.shape==.Vessel?d.volume:0,priority=d.priority,shape=d.shape,axis=d.axis,radius=d.radius,half=d.half,caps=d.caps,waves=waves_of(d.waves),generation=generation,next_free=-1,motion=d.motion,ambient=d.ambient,pour=d.pour,pour_height=d.pour_height,pour_spout=d.pour_spout,pour_form=d.pour_form,box=d.shape==.Vessel?d.box:0,obstacle=d.shape==.Vessel?d.obstacle:{},gate=d.shape==.Vessel?d.gate:0,gate_open=b32(d.gate_open),tilt=d.shape==.Vessel?d.tilt:0,wetting=d.wetting,carrier=d.shape==.Vessel?d.carrier:{}}
    if sloshing {
        f.poured=poured
        f.slosh,f.slosh_rate,f.slosh2,f.slosh2_rate=slosh,slosh_rate,slosh2,slosh2_rate
        f.was,f.was_rate,f.lift,f.steps=was,was_rate,lift,steps
    }
    // The volume of fluid goes on with the vessel that keeps moving as one; another lets go of its grid.
    if sloshing && d.motion==.Vof {
        f.vof=vof
    } else if vof>0 && int(vof)<=len(w.fluid_vofs) && w.fluid_vofs[vof-1].owner==u32(index)+1 {
        stamp(w,.Fluids,i32(vof-1))
        vof_clear(&w.fluid_vofs[vof-1])
    }
    // The spread of the modes: measured (milliseconds) when they change, kept while they do not, as while A
    // and lambda alone change (a storm rising).
    if s:=&f.waves.spectrum;f.waves.model==.Fourier {
        if prior.model==.Fourier && spectrum_modes_of(prior.spectrum)==spectrum_modes_of(s^) {
            s.spread=prior.spectrum.spread
        } else {
            s.spread,_=spectrum_spread_of(w,s^) // kept: fluid_spread_ready measured it
        }
        s.sigma=spectrum_gain(s)*s.spread
    }
    f.reach=waves_reach(&f.waves)
    stored:=&w.fluid_paths[index]
    switch d.shape {
    case .Plane:
        f.bounds={{-FLUID_FAR,-FLUID_FAR,-FLUID_FAR},{FLUID_FAR,f.position.y+f.reach,FLUID_FAR}}
    case .Prism:
        f.depth=d.depth
        f.path_count=u32(copy(stored[:],points))
        f.bounds={{max(f32),f.position.y-f.depth,max(f32)},{-max(f32),f.position.y+f.reach,-max(f32)}}
        for p in points {
            f.bounds.min.xz=linalg_min2(f.bounds.min.xz,p.position.xz)
            f.bounds.max.xz=linalg_max2(f.bounds.max.xz,p.position.xz)
        }
    case .Round:
        f.bounds=math.revolution_bounds(fluid_round(f))
        f.depth=min(d.depth,f.bounds.max.y-f.bounds.min.y)
        f.bounds.min.y=f.bounds.max.y-f.depth
    case .Path:
        f.path_count=u32(copy(stored[:],points))
        for k in 1..<f.path_count {stored[k].position.y=min(stored[k].position.y,stored[k-1].position.y)}
        f.bounds=path_aabb(stored[:f.path_count])
    case .Vessel:
        // Kept as a prism is: its position on the surface, over the axis, and the level as its depth.
        f.path_count=u32(copy(stored[:],points))
        profile:=stored[:f.path_count]
        f.capacity=vessel_capacity(profile,f.box,f.obstacle)
        f.depth=vessel_level(profile,d.volume,f.box,f.obstacle)
        f.position.y=d.position.y+f.depth
        widest,_:=vessel_radius(profile,f.depth)
        for p in profile {if p.position.y-profile[0].position.y<=f.depth {widest=max(widest,p.position.x)}}
        widest=max(widest,f.box)
        // The wave of its sloshing reaches at the wall down to its floor and up to its rim, past the level.
        if f.motion!=.Still {
            f.slosh_radius,f.slosh_depth=slosh_cylinder(profile,f.depth,min(f.volume,f.capacity))
            // Of a box, half its width along x, and the depth that holds the volume under its free surface.
            if f.box>0 && f.slosh_radius>0 {f.slosh_depth=min(f.volume,f.capacity)/(4*f.slosh_radius*f.box)}
            rim:=profile[len(profile)-1].position.y-profile[0].position.y
            f.slosh_reach=f.slosh_radius>0?max(min(f.depth,rim-f.depth),0):0
            slosh_hold(f)
            // A sheet rises up to the rim, poured into or piled against a wall: the bounds reach it.
            if f.motion==.Shallow || f.motion==.Vof {
                f.slosh_reach=max(rim-f.depth,0)
                for p in profile {widest=max(widest,p.position.x)}
                widest=max(widest,f.box)
            }
        }
        // A sheet of shallow water, filled again at rest when its profile or its volume changes; one whose
        // level is over its widest circle is left empty, and the vessel sloshes as Mechanical.
        if (f.motion==.Shallow || f.motion==.Vof) && int(index)<len(w.fluid_shallows) {
            g:=&w.fluid_shallows[index]
            volume:=f.volume
            cells:=d.cells
            shape:=[5]f32{f.box,f.obstacle[0],f.obstacle[1],f.obstacle[2],f.gate}
            key:=base.hash64(mem.ptr_to_bytes(&volume),base.hash64(mem.slice_to_bytes(profile),base.hash64(mem.ptr_to_bytes(&shape),u64(cells)|u64(d.form)<<32|u64(d.forces)<<40|u64(d.mode)<<48)))
            // A gate closed again fills the vessel again behind it; one lifted lets the liquid go where it is.
            closed:=f.gate!=0 && was_open && !d.gate_open
            if !sloshing || g.key!=key || f.motion==.Vof && f.vof==0 || closed {
                // Behind a closed gate the liquid stands to the height that holds its volume there.
                level:=f.depth
                if f.gate!=0 && !d.gate_open {level=vessel_dam_level(profile,f.volume,f.box,f.gate)}
                if shallow_fill(g,profile,level,f.box,f.obstacle,f.gate,d.gate_open) {g.key=key} else {g^={key=key}}
                // Its volume of fluid at rest from the sheet, up to the rim.
                if f.motion==.Vof && g.half>0 {
                    rim:=profile[len(profile)-1].position.y-profile[0].position.y
                    vof_fill(w,index,g,cells,d.form,d.forces,d.mode,d.passes,level,rim)
                } else if f.motion==.Vof {
                    // Over its widest circle it sloshes as Mechanical: its grid goes to another vessel.
                    vof_release(w,index)
                }
            } else if f.gate!=0 && d.gate_open && !was_open {
                vessel_gate_lift(w,index)
            }
            // How far Minimal relaxes its pressure changes as it goes, without filling the grid again.
            if vof:=fluid_vof(w,index);vof!=nil && vof.passes!=d.passes {
                vof_stamp(w,index)
                vof.passes=d.passes
            }
        }
        f.bounds={{d.position.x-widest,d.position.y,d.position.z-widest},{d.position.x+widest,f.position.y+f.slosh_reach,d.position.z+widest}}
    }
}

@(private) FLUID_FAR :: 1e30 // m: how far a plane reaches sideways and down

@(private) linalg_min2 :: #force_inline proc "contextless" (a,b:[2]f32) -> [2]f32 {return {min(a.x,b.x),min(a.y,b.y)}}
@(private) linalg_max2 :: #force_inline proc "contextless" (a,b:[2]f32) -> [2]f32 {return {max(a.x,b.x),max(a.y,b.y)}}

// Whether the column of a prism holds (x, z) of a point.
@(private)
prism_column :: #force_inline proc "contextless" (w:^World,index:i32,p:Vec3) -> bool {
    return math.loop_depth(fluid_points(w,index),p.x,p.z)>=0
}

// The solid of a round fluid.
@(private)
fluid_round :: #force_inline proc "contextless" (f:^Fluid) -> math.Revolution {
    return {center=f.position,axis=f.axis,radius=f.radius,half=f.half,caps=f.caps}
}

// What a fluid is over (x, z) of a point at the time of the world: whether its column holds the point, its
// free surface there (its waves over its still surface) with its normal, its bottom and its current; of a
// path, the segment it is nearest on, looked for from the segment `hint` (path_spot). The one place that
// knows its shape, which every reader follows.
@(private)
Fluid_Spot :: struct {
    top,bottom:f32,
    normal,current:Vec3,
    segment:i32,
    inside:bool,
}

@(private)
fluid_spot :: proc "contextless" (w:^World,index:i32,p:Vec3,hint:i32=-1) -> (spot:Fluid_Spot) #no_bounds_check {
    f:=&w.fluids[index]
    switch f.shape {
    case .Path:
        at:=path_spot(fluid_points(w,index),p.x,p.z,hint)
        y:=at.point.position.y
        spot={top=y,bottom=y-at.point.height,normal=path_normal(at.along),current=path_current(at,f.current),segment=at.segment,inside=at.inside}
        if f.waves.ripple_cell>0 && spot.inside {ripple_tilt(w,index,p,&spot)}
        return
    case .Vessel:
        // The stretch of liquid at the distance of the point from the axis: its surface the level, or under a
        // shoulder of the vessel the glass over it.
        floor:=f.position.y-f.depth
        dx,dz:=p.x-f.position.x,p.z-f.position.z
        // A box reaches a point by its distance along x, within its depth along z.
        away:=f.box>0?(abs(dz)<=f.box?abs(dx):max(f32)):cmath.sqrt(dx*dx+dz*dz)
        lo,hi,inside:=vessel_span(fluid_points(w,index),away,f.depth)
        // Out of its column, what asks (a body whose center is past the wall) sees the level and the floor.
        if !inside {lo,hi=0,f.depth}
        spot={top=floor+hi,bottom=floor+lo,normal=UP,current=f.current,inside=inside}
        // Its free surface: the sheet of shallow water over it, or where the wave of its sloshing raises and
        // tilts it.
        if sheet:=fluid_sheet(w,index);sheet!=nil {
            if height,slope,wet:=shallow_surface(sheet,dx,dz);wet {
                spot.top,spot.inside=floor+height,true
                spot.normal=normalize({-slope.x,1,-slope.y})
            }
        } else if (f.slosh!={} || f.slosh2!={}) && away<f.slosh_radius && hi>=f.depth {
            height,slope:=slosh_surface(f.slosh,f.slosh2,f.slosh_radius,dx,dz)
            if f.box>0 {height,slope=slosh_surface_box(f.slosh,f.slosh2,f.slosh_radius,f.box,dx,dz)}
            spot.top+=height
            spot.normal=normalize({-slope.x,1,-slope.y})
        }
        return
    case .Prism:
        spot.inside,spot.bottom=prism_column(w,index,p),f.position.y-f.depth
    case .Round:
        // The stretch of the column inside it, over the floor of its air.
        from,to:=math.revolution_interval(fluid_round(f),{p.x,f.position.y,p.z},UP)
        spot={top=f.position.y+to,bottom=max(f.position.y+from,f.bounds.min.y),normal=UP,current=f.current}
        spot.inside=from<=to && spot.top>=spot.bottom
        return
    case .Plane:
        spot.inside,spot.bottom=true,-FLUID_FAR
    }
    spot.top,spot.normal,spot.current=f.position.y,UP,f.current
    if f.waves.model==.Fourier && spot.inside {
        if int(index)<len(w.spectra) && w.spectra[index].key!=0 {
            // On the grids at the time of the world, whatever asked before.
            g:=&w.spectra[index]
            spectrum_grid_at(g,&f.waves.spectrum,w.time)
            height,normal:=spectrum_surface(g,&f.waves.spectrum,f64(p.x),f64(p.z))
            spot.top+=height
            spot.normal=normal
        }
    } else if f.waves.count>0 && spot.inside {
        origin:=wave_origin(p.x,p.z)
        terms,count:=wave_terms(&f.waves,w.time,origin)
        height,normal:=wave_surface(terms[:count],f32(f64(p.x)-origin.x),f32(f64(p.z)-origin.y))
        spot.top+=height
        spot.normal=normal
    }
    // The waves the bodies make on a plane or in a prism (fluid_ripples.odin), over those: their height, and
    // their slope tilts the normal.
    if f.waves.ripple_cell>0 && spot.inside {ripple_tilt(w,index,p,&spot)}
    return
}

// Adds to a spot the ripples over (x, z) of a point: their height, and their slope tilts the normal.
@(private)
ripple_tilt :: proc "contextless" (w:^World,index:i32,p:Vec3,spot:^Fluid_Spot) {
    height,slope:=fluid_ripple_at(w,index,p.x,p.z)
    spot.top+=height
    n:=spot.normal
    tilted:=Vec3{n.x-slope.x*n.y,n.y,n.z-slope.y*n.y}
    spot.normal=tilted/cmath.sqrt(tilted.x*tilted.x+tilted.y*tilted.y+tilted.z*tilted.z)
}

// The grid of the waves the bodies make on a fluid, and the metres of its cells; nil without one.
fluid_ripples_of :: proc "contextless" (w:^World,h:Fluid_Handle) -> (grid:^Ripple_Grid,cell:f32) {
    f,index:=fluid_read(w,h)
    if f==nil || !(f.waves.ripple_cell>0) || int(index)>=len(w.fluid_ripples) || !w.fluid_ripples[index].placed {return}
    return &w.fluid_ripples[index],f.waves.ripple_cell
}

// The surface of a fluid or the top of a dry box over (x, z) (fluid_spot); false for a handle that is gone.
fluid_surface :: proc(w:^World,h:Fluid_Handle,x,z:f32) -> (height:f32,normal:Vec3,ok:bool) {
    f,index:=fluid_read(w,h)
    if f==nil {return}
    spot:=fluid_spot(w,index,{x,0,z})
    return spot.top,spot.normal,true
}

// Whether a point is in the volume of a fluid or a dry box: in its column, between its bottom and its surface.
// Dry boxes do not take a fluid out here: fluid_sample does.
fluid_holds :: proc(w:^World,h:Fluid_Handle,p:Vec3) -> bool {
    f,index:=fluid_read(w,h)
    if f==nil {return false}
    spot:=fluid_spot(w,index,p)
    return spot.inside && p.y>=spot.bottom && p.y<=spot.top
}

@(private) PRISM_WALLS :: 4 // most walls of a prism that clip a body: those nearest to it

// The outward planes of the walls of a prism within reach of a point seen from above, the nearest first:
// the planes of its edges nearer than reach, but of two edges that meet where the loop turns in (a notch)
// only the nearer, so the water on both sides of that corner stays. Returns how many it wrote.
@(private)
prism_walls :: proc "contextless" (points:[]Path_Point,p:Vec3,reach:f32,out:^[PRISM_WALLS]Plane) -> int #no_bounds_check {
    n:=len(points)
    turn:=math.loop_area(points)>0?f32(1):-1
    away :: proc "contextless" (points:[]Path_Point,i:int,p:Vec3) -> f32 {
        a,b:=points[i].position,points[(i+1)%len(points)].position
        d:=b-a
        t:=clamp(((p.x-a.x)*d.x+(p.z-a.z)*d.z)/max(d.x*d.x+d.z*d.z,1e-30),0,1)
        return length(Vec3{p.x-a.x-d.x*t,0,p.z-a.z-d.z*t})
    }
    // Whether the loop turns in at the point between edge i and the next.
    notch :: proc "contextless" (points:[]Path_Point,i:int,turn:f32) -> bool {
        n:=len(points)
        a,b,c:=points[i].position,points[(i+1)%n].position,points[(i+2)%n].position
        return turn*((b.x-a.x)*(c.z-b.z)-(b.z-a.z)*(c.x-b.x))<0
    }
    nearest:[PRISM_WALLS]f32
    count:=0
    for i in 0..<n {
        far:=away(points,i,p)
        if !(far<reach) {continue}
        before,after:=(i+n-1)%n,(i+1)%n
        if notch(points,before,turn) && away(points,before,p)<far || notch(points,i,turn) && away(points,after,p)<far {continue}
        at:=count
        if count<PRISM_WALLS {count+=1} else if far>=nearest[PRISM_WALLS-1] {continue} else {at=PRISM_WALLS-1}
        for at>0 && nearest[at-1]>far {
            nearest[at],out[at]=nearest[at-1],out[at-1]
            at-=1
        }
        a,b:=points[i].position,points[after].position
        normal:=turn*normalize(Vec3{b.z-a.z,0,a.x-b.x})
        nearest[at],out[at]=far,Plane{normal,dot(normal,a)}
    }
    return count
}

// Of the fluids whose column holds the point (a pool can stand over the sea), of the slots of `among` or of
// all, the one that holds it, else the nearest under it, else the nearest over it; then the one of higher
// priority, then the first. -1 without one.
@(private)
fluid_find :: proc "contextless" (w:^World,p:Vec3,among:[]i32=nil) -> (found:i32,found_spot:Fluid_Spot) #no_bounds_check {
    found=-1
    found_rank:=3
    found_distance:f32
    for k in 0..<(among==nil?int(w.fluid_high):len(among)) {
        i:=among==nil?i32(k):among[k]
        f:=&w.fluids[i]
        if f.generation&1==0 || f.density<=0 {continue}
        spot:=fluid_spot(w,i,p)
        if !spot.inside {continue}
        rank,distance:=0,f32(0)
        if p.y>spot.top {
            rank,distance=1,p.y-spot.top
        } else if p.y<spot.bottom {rank,distance=2,spot.bottom-p.y}
        if rank>found_rank || rank==found_rank && (distance>found_distance || distance==found_distance && f.priority<=w.fluids[found].priority) {continue}
        found,found_rank,found_distance,found_spot=i,rank,distance,spot
    }
    return
}

@(private) Fluid_Interval :: struct {bottom,top:f32}

// The stretches of the column of a point that hold the fluid, at its spot there, bottom up: the fluid less
// the dry boxes over it in priority. Returns how many.
@(private)
fluid_column :: proc "contextless" (w:^World,fluid:i32,spot:Fluid_Spot,p:Vec3,out:^[FLUID_COLUMN_DRY+1]Fluid_Interval) -> int #no_bounds_check {
    f:=&w.fluids[fluid]
    top,bottom:=spot.top,spot.bottom
    if !(top>bottom) {return 0}
    holes:[FLUID_COLUMN_DRY]Fluid_Interval
    hole_count:=0
    for &d,i in w.fluids[:w.fluid_high] {
        if d.generation&1==0 || d.density>0 || d.priority<=f.priority {continue}
        air:=fluid_spot(w,i32(i),p)
        if !air.inside {continue}
        hole:=Fluid_Interval{air.bottom,air.top}
        if hole.top<=bottom || hole.bottom>=top || hole_count==FLUID_COLUMN_DRY {continue}
        at:=hole_count
        for at>0 && holes[at-1].bottom>hole.bottom {
            holes[at]=holes[at-1]
            at-=1
        }
        holes[at]=hole
        hole_count+=1
    }
    count:=0
    from:=bottom
    for hole in holes[:hole_count] {
        if hole.bottom>from {
            out[count]={from,hole.bottom}
            count+=1
        }
        from=max(from,hole.top)
    }
    if top>from {
        out[count]={from,top}
        count+=1
    }
    return count
}

// The fluid at a point, through the one contract its readers share (fluid_spot): the physics, and what
// draws, splashes or navigates it. False where no fluid's column holds the point, or where dry boxes take
// all of it.
fluid_sample :: proc(w:^World,p:Vec3) -> (sample:Fluid_Sample,ok:bool) #no_bounds_check {
    fluid,spot:=fluid_find(w,p)
    if fluid<0 {return}
    column:[FLUID_COLUMN_DRY+1]Fluid_Interval
    count:=fluid_column(w,fluid,spot,p,&column)
    if count==0 {return}
    f:=&w.fluids[fluid]
    sample={normal=spot.normal,current=spot.current,fluid=fluid_handle(w,fluid)}
    if p.y<column[0].bottom {
        sample.height,sample.normal=column[0].bottom,-UP
        return sample,true
    }
    sample.height=column[0].top
    for stretch in column[:count] {
        if p.y<stretch.bottom {break}
        sample.height=stretch.top
        if p.y<=stretch.top {sample.density=f.density}
    }
    return sample,true
}

// A fluid change reaches a box: it wakes the bodies there, and it is a change of the static world for
// whoever navigates through water (static_changes).
@(private)
fluid_changed :: proc(w:^World,box:Aabb) {
    static_log_push(w,box)
    for &body,i in w.bodies[:w.body_high] {
        if body.generation&1==0 || body.type!=.Dynamic || .Awake in body.flags {continue}
        for s:=body.shape_list;s>=0;s=w.shapes[s].next {
            if math.aabb_overlaps(w.shapes[s].aabb,box) {
                body_wake(w,i32(i))
                break
            }
        }
    }
}
