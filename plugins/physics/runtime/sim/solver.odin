package mirai_physics

import "core:mem"
import "base:intrinsics"
import cmath "core:math"
import "core:simd"
import "core:time"
import sysinfo "core:sys/info"
import "mirai:std/spatial"
import math "mirai:std/math"

// Response of a soft constraint over a substep: how much of the error it removes and how the accumulated
// impulse decays, from a frequency and a damping ratio.
@(private) Softness :: struct {bias_rate,mass_scale,impulse_scale:f32}

@(private)
soft_make :: proc "contextless" (hertz,zeta,h:f32) -> Softness {
    if hertz==0 {return {}}
    omega:=2*PI*hertz
    a1:=2*zeta+h*omega
    a2:=h*omega*a1
    a3:=1/(1+a2)
    return {omega/a1,a2*a3,a3}
}

// Velocity of an awake body and its motion since the start of the step.
// Two rows of eight floats, which the contact solver loads as lanes.
@(private) Solver_Body :: struct {v:Vec3,flags:Body_Flags,w:Vec3,_:u32,dp:Vec3,_:u32,dq:Quat}
#assert(size_of(Solver_Body)==64 && offset_of(Solver_Body,w)==16 && offset_of(Solver_Body,dp)==32 && offset_of(Solver_Body,dq)==48)
@(private) Solver_Params :: struct {
    q0:Quat,          // rotation at the start of the step
    v0:Vec3,          // linear velocity at the start of the step
    gyroscopic:b32,   // false when local inertia is isotropic or all angular axes are locked
    inertia:Solver_Mass, // local; without the mass
}
#assert(size_of(Solver_Params)==64 && offset_of(Solver_Params,inertia)==32)
// What a constraint reads of the mass of an awake body: a row of eight floats, which prepares lanes. The inverse
// inertia is in the world.
@(private) Solver_Mass :: struct {xx,yy,zz,xy,xz,yz,inv_mass:f32,_:u32}
@(private)
solver_mass :: #force_inline proc "contextless" (inv_mass:f32,i:Mat3) -> Solver_Mass {
    return {xx=i[0,0],yy=i[1,1],zz=i[2,2],xy=i[0,1],xz=i[0,2],yz=i[1,2],inv_mass=inv_mass}
}
// The world inverse inertia of an awake body.
@(private)
solver_inv_inertia :: #force_inline proc "contextless" (m:^Solver_Mass) -> Mat3 {return Mat3{m.xx,m.xy,m.xz, m.xy,m.yy,m.yz, m.xz,m.yz,m.zz}}

// What a substep does to the velocities of an awake body, as rows of Solver_Body: v*scale+add. Between the vectors of
// scale is what else its integration needs (Drive_Needs).
@(private) Solver_Drive :: struct {scale,add:Lane_Row}
@(private) Drive_Need :: enum u32 {Gyroscopic,Locks}
@(private) Drive_Needs :: bit_set[Drive_Need;u32]
@(private) SOLVER_BODY_REST :: Solver_Body{dq=QUAT_IDENTITY}
@(private) RESTITUTION_ITERATIONS :: 2
@(private) ISOTROPIC_INERTIA_EPS :: f32(1e-3) // relative principal-inertia deviation below which w x (I w) is negligible

// `bucket` orders the manifolds of a step: by color, then by number of points.
// a, b: the solver bodies of the contact.
@(private) Constraint_Ref :: struct {contact,manifold,bucket,a,b:i32}

@(private) OVERFLOW_COLOR :: GRAPH_COLORS
@(private) DYNAMIC_COLORS :: GRAPH_COLORS-4

@(private)
Step :: struct {
    dt,inv_dt,h,inv_h:f32,
    contact_softness,static_softness,joint_softness:Softness,
    use_bias:bool,
    moved_bodies:bool, // since the last pass over the constraints: in the first of the step and after each integration
    avx2:bool, // what the processor has
    awake:[]i32,
    awake_count:int,
    bodies:[]Solver_Body,
    params:[]Solver_Params,
    masses:[]Solver_Mass,
    drives:[]Solver_Drive,
    island_time:[]f32,   // per island: the least time its bodies have been still
    island_bodies:[]i32, // bodies of the island being split
    island_stack:[]i32,
    island_group:[]i32,
    island_local:[]i32,  // per body: its place in the island being split, else -1
    island_edges:[][2]i32, // bodies of the touching contacts of the step, when bodies may sleep
    island_edge_count:int,
    island_head:[]i32,
    groups:[]i32,        // per body: a body of its group in bodies_group, where grouped is grouping
    grouped:[]u32,
    grouping:u32,        // a new number for each bodies_group
    moved:[]i32,
    dyn_moved:[]i32,
    moved_boxes:[]Aabb,
    static_moved:[]i32,
    dyn_internals:[]i32,
    static_internals:[]i32,
    dyn_moved_bits:[]u64,
    static_moved_bits:[]u64,
    cross_seeds:[CROSS_SEED_CAPACITY]spatial.Tree_Node_Pair,
    cross_seed_count:int,
    tree_scratch:spatial.Tree_Rebuild_Scratch,
    pair_set:Pair_Set,
    // By shape slot, the fat box with which the pairs of the shape were last found: two shapes whose boxes met then
    // need no search. Empty for one that has to find them all again.
    paired:[]Aabb,
    woken:[]i32,
    woken_count:int,
    pairs:[]u64,
    pair_workers:[]Pair_Gather,
    pair_offsets:[]int, // subtree counts, then prefix offsets if a worker runs out of room
    pair_replay:bool,
    self_count:int,
    // The contacts with an awake body, a bit for each slot; stale after a copy of the state.
    awake_contacts:[]u64,
    awake_contacts_stale:bool,
    active:[]i32,   // the contacts the step updates
    active_count:int,
    narrowed:[]Narrow_Result, // of each of them, until the constraints are gathered
    visited:[]u64,  // which they are, a bit for each slot
    any_restitution:i32, // non-zero when any prepared contact has restitution > 0
    refs:[]Constraint_Ref,        // manifold of each lane of each block; contact -1 in an empty lane
    ref_scratch:[]Constraint_Ref, // manifolds of the step; once gathered, the first single_count found no color
    ref_count:int,
    pass:Solve_Pass,
    block_memory:Contact_Blocks(WIDE), // holds the blocks of the step, then the singles
    wide:Contact_Blocks(WIDE),         // by color, then a spare that continuous collision uses
    wide_start:[GRAPH_COLORS+1]int,
    singles:Contact_Blocks(1),
    single_count:int,
    joint_order:[]i32,      // joints solved one at a time, by color
    joint_slots:[]i32,
    joint_count:int,
    joint_color_start:[GRAPH_COLORS+2]int,
    joint_data:[]Joint_Solver,
    joint_blocks:[]Joint_Block(WIDE),
    joint_lanes:[]i32,      // joint of each lane of each block, -1 in an empty lane
    joint_block_start:[GRAPH_COLORS+1]int,
    joint_scratch:[]Joint_Lane,
    joint_singles:[]Joint_Block(1),
    joint_single_slots:[]i32,
    joint_single_count:int,
    joint_solved:[]i32,     // every joint of the step, for the ones that break
    joint_solved_count:int,
    color_bits:[]u64,
    color_words:int,
    characters:[]Character_Solver,
    character_count:int,
    tire_solvers:[]Tire_Solver,
    tire_count:int,
    wet:[]Wet,                // per awake body, while fluid_active; made with the first fluid
    clips:[]Clip_Scratch,     // per worker, made with the first fluid
    fluid_active:bool,        // the world has fluids in this step
    ccd:Continuous,
}

@(private)
step_init :: proc(st:^Step,d:World_Desc,a:mem.Allocator) -> bool {
    ok:=true
    when ODIN_ARCH==.amd64 {st.avx2=.avx2 in sysinfo.cpu_features()}
    alloc :: proc($T:typeid,count:int,a:mem.Allocator,ok:^bool) -> []T {
        if count<=0 {return nil}
        slice,error:=make([]T,count,a)
        if error!=nil {ok^=false}
        return slice
    }
    manifolds:=d.contact_capacity+EXTRA_MANIFOLDS*(d.contact_capacity/4)
    st.awake=alloc(i32,d.body_capacity,a,&ok)
    st.bodies=alloc(Solver_Body,d.body_capacity,a,&ok)
    st.params=alloc(Solver_Params,d.body_capacity,a,&ok)
    st.masses=alloc(Solver_Mass,d.body_capacity,a,&ok)
    st.drives=alloc(Solver_Drive,d.body_capacity,a,&ok)
    st.island_bodies=alloc(i32,d.body_capacity,a,&ok)
    st.island_stack=alloc(i32,d.body_capacity,a,&ok)
    st.island_group=alloc(i32,d.body_capacity,a,&ok)
    st.island_local=alloc(i32,d.body_capacity,a,&ok)
    for &slot in st.island_local {slot=-1}
    st.island_edges=alloc([2]i32,d.contact_capacity,a,&ok)
    st.island_time=alloc(f32,d.body_capacity,a,&ok)
    st.island_head=alloc(i32,d.body_capacity,a,&ok)
    st.groups=alloc(i32,d.body_capacity,a,&ok)
    st.grouped=alloc(u32,d.body_capacity,a,&ok)
    st.moved=alloc(i32,d.shape_capacity,a,&ok)
    st.dyn_moved=alloc(i32,d.shape_capacity,a,&ok)
    st.moved_boxes=alloc(Aabb,d.shape_capacity,a,&ok)
    st.static_moved=alloc(i32,d.shape_capacity,a,&ok)
    st.dyn_internals=alloc(i32,d.shape_capacity,a,&ok)
    st.static_internals=alloc(i32,d.shape_capacity,a,&ok)
    moved_words:=spatial.dynamic_tree_moved_words(d.shape_capacity)
    st.dyn_moved_bits=alloc(u64,moved_words,a,&ok)
    st.static_moved_bits=alloc(u64,moved_words,a,&ok)
    if !spatial.tree_rebuild_scratch_init(&st.tree_scratch,d.shape_capacity,a) {ok=false}
    if !pair_set_init(&st.pair_set,d.contact_capacity,a) {ok=false}
    st.paired=alloc(Aabb,d.shape_capacity,a,&ok)
    for &box in st.paired {box=math.AABB_EMPTY}
    st.woken=alloc(i32,d.body_capacity,a,&ok)
    st.pairs=alloc(u64,d.contact_capacity,a,&ok)
    st.pair_workers=alloc(Pair_Gather,d.worker_count,a,&ok)
    st.pair_offsets=alloc(int,d.shape_capacity+CROSS_SEED_CAPACITY+1,a,&ok)
    st.active=alloc(i32,d.contact_capacity,a,&ok)
    st.narrowed=alloc(Narrow_Result,d.contact_capacity,a,&ok)
    st.awake_contacts=alloc(u64,(d.contact_capacity+63)/64,a,&ok)
    st.visited=alloc(u64,(d.contact_capacity+63)/64,a,&ok)
    blocks:=(manifolds+WIDE-1)/WIDE+GRAPH_COLORS+2
    st.refs=alloc(Constraint_Ref,blocks*WIDE,a,&ok)
    st.ref_scratch=alloc(Constraint_Ref,manifolds,a,&ok)
    // Wide blocks take at most the bytes of a single per manifold, and the singles share the room.
    room :: proc($T:typeid,$S:typeid,manifolds:int) -> int {return (manifolds*size_of(S)+(GRAPH_COLORS+2)*size_of(T))/size_of(T)+1}
    st.block_memory={
        alloc(Contact_Block(WIDE),room(Contact_Block(WIDE),Contact_Block(1),manifolds),a,&ok),
        alloc(Contact_Warm(WIDE),room(Contact_Warm(WIDE),Contact_Warm(1),manifolds),a,&ok),
        alloc(Contact_Rare(WIDE),room(Contact_Rare(WIDE),Contact_Rare(1),manifolds),a,&ok),
    }
    st.joint_order=alloc(i32,d.joint_capacity,a,&ok)
    st.joint_slots=alloc(i32,d.joint_capacity,a,&ok)
    st.joint_data=alloc(Joint_Solver,d.joint_capacity,a,&ok)
    joint_blocks:=d.joint_capacity>0?d.joint_capacity/WIDE+GRAPH_COLORS*LANE_JOINT_KERNELS:0
    st.joint_blocks=alloc(Joint_Block(WIDE),joint_blocks,a,&ok)
    st.joint_lanes=alloc(i32,joint_blocks*WIDE,a,&ok)
    st.joint_scratch=alloc(Joint_Lane,d.joint_capacity,a,&ok)
    st.joint_singles=alloc(Joint_Block(1),d.joint_capacity,a,&ok)
    st.joint_single_slots=alloc(i32,d.joint_capacity,a,&ok)
    st.joint_solved=alloc(i32,d.joint_capacity,a,&ok)
    st.color_words=(d.body_capacity+63)/64
    st.color_bits=alloc(u64,st.color_words*GRAPH_COLORS,a,&ok)
    st.characters=alloc(Character_Solver,d.character_capacity,a,&ok)
    st.tire_solvers=alloc(Tire_Solver,d.tire_joint_capacity,a,&ok)
    if !continuous_init(&st.ccd,d,a) {ok=false}
    return ok
}

@(private)
step_destroy :: proc(st:^Step,a:mem.Allocator) {
    delete(st.awake,a);delete(st.bodies,a);delete(st.params,a);delete(st.masses,a);delete(st.drives,a);delete(st.island_bodies,a);delete(st.island_stack,a);delete(st.island_group,a);delete(st.island_local,a);delete(st.island_edges,a)
    delete(st.island_time,a);delete(st.island_head,a);delete(st.groups,a);delete(st.grouped,a);delete(st.moved,a);delete(st.woken,a)
    delete(st.dyn_moved,a);delete(st.moved_boxes,a);delete(st.static_moved,a);delete(st.dyn_internals,a);delete(st.static_internals,a)
    delete(st.dyn_moved_bits,a);delete(st.static_moved_bits,a)
    spatial.tree_rebuild_scratch_destroy(&st.tree_scratch,a)
    pair_set_destroy(&st.pair_set,a)
    delete(st.paired,a)
    delete(st.pair_workers,a);delete(st.pair_offsets,a)
    delete(st.pairs,a);delete(st.active,a);delete(st.narrowed,a);delete(st.awake_contacts,a);delete(st.visited,a);delete(st.refs,a);delete(st.ref_scratch,a);delete(st.block_memory.blocks,a);delete(st.block_memory.warm,a);delete(st.block_memory.rare,a)
    delete(st.joint_order,a);delete(st.joint_slots,a);delete(st.joint_data,a);delete(st.color_bits,a)
    delete(st.joint_blocks,a);delete(st.joint_lanes,a);delete(st.joint_scratch,a);delete(st.joint_singles,a)
    delete(st.joint_single_slots,a);delete(st.joint_solved,a)
    delete(st.characters,a);delete(st.tire_solvers,a);delete(st.wet,a);delete(st.clips,a)
    continuous_destroy(&st.ccd,a)
    st^={}
}

// Advances the world by dt seconds. Equal state and equal calls give equal results on the same binary,
// whatever the number of workers.
world_step :: proc(w:^World,dt:f32) {
    w.events.counts={}
    if !(dt>0) || w.kept {return}
    st:=&w.step
    w.source=0
    st.dt,st.inv_dt=dt,1/dt
    st.h=dt/f32(w.desc.substeps)
    st.inv_h=1/st.h
    contact_hertz:=min(w.desc.contact_hertz,0.25*st.inv_h)
    st.contact_softness=soft_make(contact_hertz,w.desc.contact_damping_ratio,st.h)
    st.static_softness=soft_make(2*contact_hertz,w.desc.contact_damping_ratio,st.h)
    st.joint_softness=soft_make(min(w.desc.joint_hertz,0.25*st.inv_h),w.desc.joint_damping_ratio,st.h)

    mark:=time.tick_now()
    characters_update(w)
    twins_refresh(w)
    pairs_update(w)
    profile_lap(&w.profile.pairs,&mark)
    contacts_update(w)
    profile_lap(&w.profile.narrow_phase,&mark)
    solver_bodies_gather(w)
    characters_prepare(w)
    tire_joints_prepare(w)
    fluids_prepare(w)
    constraints_gather(w)
    world_parallel(w,st.joint_count,16,w,joints_prepare_task)
    world_parallel(w,st.joint_block_start[GRAPH_COLORS],8,w,st.avx2?joint_blocks_prepare_avx2_task:joint_blocks_prepare_task)
    world_parallel(w,st.joint_single_count,16,w,joint_singles_prepare_task)
    st.any_restitution=0
    world_parallel(w,st.wide_start[GRAPH_COLORS],8,w,st.avx2?contacts_prepare_avx2_task:contacts_prepare_task)
    world_parallel(w,st.single_count,32,w,contacts_singles_prepare_task)
    profile_lap(&w.profile.prepare,&mark)
    st.moved_bodies=true
    for _ in 0..<w.desc.substeps {
        world_parallel(w,st.awake_count,64,w,st.avx2?integrate_velocities_avx2_task:integrate_velocities_task)
        solve_stage(w,.Warm_Start)
        st.moved_bodies=false
        tire_joints_warm_start(w)
        st.use_bias=true
        characters_solve(w)
        solve_stage(w,.Solve)
        tire_joints_solve(w,true)
        world_parallel(w,st.awake_count,64,w,st.avx2?integrate_positions_avx2_task:integrate_positions_task)
        st.use_bias=false
        st.moved_bodies=true
        characters_solve(w)
        solve_stage(w,.Solve)
        st.moved_bodies=false
        tire_joints_solve(w,false)
    }
    if st.any_restitution!=0 {
        for _ in 0..<RESTITUTION_ITERATIONS {solve_stage(w,.Restitution)}
    }
    tire_joints_store(w)
    world_parallel(w,st.wide_start[GRAPH_COLORS],16,w,st.avx2?contacts_store_avx2_task:contacts_store_task)
    world_parallel(w,st.single_count,64,w,contacts_singles_store_task)
    world_parallel(w,st.joint_block_start[GRAPH_COLORS],16,w,joint_blocks_store_task)
    world_parallel(w,st.joint_single_count,32,w,joint_singles_store_task)
    profile_lap(&w.profile.solve,&mark)
    world_parallel(w,st.awake_count,32,w,finalize_task)
    continuous_update(w)
    proxies_update(w)
    twins_refresh(w)
    characters_ground(w)
    profile_lap(&w.profile.finalize,&mark)
    step_events(w)
    joints_break(w)
    islands_sleep(w)
    step_hits(w)
    w.stats.awake_bodies=st.awake_count
    w.stats.active_contacts=st.active_count
    w.stats.constraints=st.ref_count
    w.tick+=1
    w.time+=f64(dt)
    fluid_ripples_step(w,dt)
    fluid_spectra_refresh(w,allocate=false)
    profile_lap(&w.profile.sleep,&mark)
    breakables_update(w)
    profile_lap(&w.profile.breaking,&mark)
}

@(private)
profile_lap :: #force_inline proc(slot:^f32,mark:^time.Tick) {
    now:=time.tick_now()
    slot^=f32(time.duration_milliseconds(time.tick_diff(mark^,now)))
    mark^=now
}

@(private) Solve_Pass :: enum u8 {Warm_Start,Solve,Restitution}

@(private)
Solve_Color :: struct {
    w:^World,
    scalar:[]i32,
    joints:[]Joint_Block(WIDE),
    contacts:Contact_Blocks(WIDE),
}

// The three ranges share a color, so no two entries write the same dynamic body.
@(private)
solve_color_task :: #force_inline proc(data:rawptr,first,last,worker:int) {
    c:=(^Solve_Color)(data)
    a,b:=len(c.scalar),len(c.scalar)+len(c.joints)
    if first<a {joints_scalar(&c.w.step,c.scalar[first:min(last,a)])}
    if first<b && last>a {joint_blocks(&c.w.step,c.joints[max(first-a,0):min(last,b)-a])}
    if last>b {contacts_pass(c.w,contact_blocks_range(c.contacts,max(first-b,0),last-b))}
}

@(private)
solve_stage :: proc(w:^World,pass:Solve_Pass) {
    st:=&w.step
    st.pass=pass
    // Constraints without a color may share bodies. Solve them serially in order.
    if pass!=.Restitution {
        joints_scalar(st,st.joint_order[st.joint_color_start[OVERFLOW_COLOR]:st.joint_count])
        joint_blocks(st,st.joint_singles[:st.joint_single_count])
    }
    contacts_pass(w,st.singles)
    c:=Solve_Color{w=w}
    for color in 0..<GRAPH_COLORS {
        if pass!=.Restitution {
            c.scalar=st.joint_order[st.joint_color_start[color]:st.joint_color_start[color+1]]
            c.joints=st.joint_blocks[st.joint_block_start[color]:st.joint_block_start[color+1]]
        }
        c.contacts=contact_blocks_range(st.wide,st.wide_start[color],st.wide_start[color+1])
        world_parallel(w,len(c.scalar)+len(c.joints)+len(c.contacts.blocks),8,&c,st.avx2?solve_color_avx2_task:solve_color_task)
    }
}

// Awake bodies in the order of their list, with their velocities and the constants of the step.
@(private)
solver_bodies_gather :: proc(w:^World) {
    st:=&w.step
    st.awake_count=bodies_awake(w,st.awake)
    world_parallel(w,st.awake_count,64,w,st.avx2?solver_bodies_avx2_task:solver_bodies_task)
}

@(private)
solver_bodies_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    for start:=first;start<last;start+=WIDE {solver_bodies_group(w,start,min(start+WIDE,last)-start)}
}

// Makes ready the solver bodies [start,start+count) from the rows of eight floats in which Body has its values.
@(private)
solver_bodies_group :: #force_inline proc "contextless" (w:^World,start,count:int) #no_bounds_check {
    F :: Wide
    ROWS :: 7
    OFFSETS :: [ROWS]uintptr{0,32,76,108,140,172,204}
    #assert(offset_of(Body,linear_velocity)==76 && offset_of(Body,force)==100 && offset_of(Body,inertia)==124)
    #assert(offset_of(Body,inv_inertia)==160 && offset_of(Body,inv_mass)==200 && offset_of(Body,gravity_scale)==212)
    st:=&w.step
    empty:=(^Lane_Row)(&LANE_EMPTY)
    sources:[ROWS][WIDE]^Lane_Row=---
    speeds,motions,masses,scales,adds,poses,inertias:[WIDE]^Lane_Row
    #unroll for lane in 0..<WIDE {#unroll for k in 0..<ROWS {sources[k][lane]=empty}}
    gravity:=wide3_of(w.gravity)
    kinds:[WIDE]u32
    locked:=false
    offsets:=OFFSETS
    for lane in 0..<count {
        i:=start+lane
        body:=&w.bodies[st.awake[i]]
        body.solver_index=i32(i)
        #unroll for k in 0..<ROWS {sources[k][lane]=(^Lane_Row)(uintptr(body)+offsets[k])}
        speeds[lane],motions[lane]=(^Lane_Row)(&st.bodies[i].v),(^Lane_Row)(&st.bodies[i].dp)
        masses[lane]=(^Lane_Row)(&st.masses[i])
        scales[lane],adds[lane]=&st.drives[i].scale,&st.drives[i].add
        poses[lane],inertias[lane]=(^Lane_Row)(&st.params[i].q0),(^Lane_Row)(&st.params[i].inertia)
        if body.type==.Dynamic {kinds[lane]=~u32(0)}
        if .Own_Gravity in body.flags {lane_set3(&gravity,lane,body.gravity)}
        if body.flags&BODY_LOCKS!={} {locked=true}
    }
    zero,one,h:F=0,1,st.h
    pose,place,motion:=rows_load(sources[0]),rows_load(sources[1]),rows_load(sources[2])
    a,b,c,d:=rows_load(sources[3]),rows_load(sources[4]),rows_load(sources[5]),rows_load(sources[6])
    dynamic_lanes:=intrinsics.unaligned_load((^#simd[WIDE]u32)(&kinds))
    keep :: #force_inline proc "contextless" (on:#simd[WIDE]u32,v:F) -> F {return simd.select(on,v,F(0))}
    q:=[4]F{pose[3],pose[4],pose[5],pose[6]}
    v,om:=[3]F{motion[0],motion[1],motion[2]},[3]F{motion[3],motion[4],motion[5]}
    force,torque:=[3]F{motion[6],motion[7],a[0]},[3]F{a[1],a[2],a[3]}
    local:=Sym3(WIDE){a[4],b[0],b[4],a[7],b[2],b[3]}
    inverse:=Sym3(WIDE){b[5],c[1],c[5],c[0],c[3],c[4]}
    inv_mass:=keep(dynamic_lanes,c[7])
    // R I^-1 R^T, by the columns of R.
    r0,r1,r2:=quat_axis4(q,0),quat_axis4(q,1),quat_axis4(q,2)
    m0:=inverse.xx*r0+inverse.xy*r1+inverse.xz*r2
    m1:=inverse.xy*r0+inverse.yy*r1+inverse.yz*r2
    m2:=inverse.xz*r0+inverse.yz*r1+inverse.zz*r2
    i:=Sym3(WIDE){
        keep(dynamic_lanes,m0.x*r0.x+m1.x*r1.x+m2.x*r2.x),keep(dynamic_lanes,m0.y*r0.y+m1.y*r1.y+m2.y*r2.y),
        keep(dynamic_lanes,m0.z*r0.z+m1.z*r1.z+m2.z*r2.z),keep(dynamic_lanes,m0.x*r0.y+m1.x*r1.y+m2.x*r2.y),
        keep(dynamic_lanes,m0.x*r0.z+m1.x*r1.z+m2.x*r2.z),keep(dynamic_lanes,m0.y*r0.z+m1.y*r1.z+m2.y*r2.z),
    }
    needs:[WIDE]Drive_Needs
    if locked {
        for lane in 0..<count {
            body:=&w.bodies[st.awake[start+lane]]
            if body.type!=.Dynamic || body.flags&BODY_LOCKS=={} {continue}
            needs[lane]+={.Locks}
            lane_set_sym(&i,lane,body_inv_inertia_world(body))
        }
    }
    // Whether the local inertia is far enough from a multiple of the identity for the gyroscopic torque w x (I w)
    // to count.
    mean:=(local.xx+local.yy+local.zz)*F(1.0/3)
    dx,dy,dz:=local.xx-mean,local.yy-mean,local.zz-mean
    off:=local.xy*local.xy+local.xz*local.xz+local.yz*local.yz
    deviation:=dx*dx+dy*dy+dz*dz+2*off
    turns:=transmute(u8)simd.extract_msbs(dynamic_lanes&simd.lanes_gt(2*deviation,3*(ISOTROPIC_INERTIA_EPS*ISOTROPIC_INERTIA_EPS)*mean*mean))
    gyroscopic:[WIDE]u32
    for bits:=turns;bits!=0;bits&=bits-1 {
        lane:=intrinsics.count_trailing_zeros(bits)
        angular_locks::Body_Flags{.Lock_Angular_X,.Lock_Angular_Y,.Lock_Angular_Z}
        if angular_locks<=w.bodies[st.awake[start+int(lane)]].flags {continue}
        needs[lane]+={.Gyroscopic}
        gyroscopic[lane]=1
    }
    linear:=simd.select(dynamic_lanes,one/(one+h*d[0]),one)
    angular:=simd.select(dynamic_lanes,one/(one+h*d[1]),one)
    push:=inv_mass*force+(keep(dynamic_lanes,d[2]))*gravity
    dv,dw:=(h*linear)*push,(h*angular)*sym_mul4(i,torque)
    need:=transmute(F)intrinsics.unaligned_load((^#simd[WIDE]u32)(&needs))
    rows_store(speeds,{v.x,v.y,v.z,place[3],om.x,om.y,om.z,zero})
    rows_store(motions,{zero,zero,zero,zero,zero,zero,zero,one})
    rows_store(masses,{i.xx,i.yy,i.zz,i.xy,i.xz,i.yz,inv_mass,zero})
    rows_store(scales,{linear,linear,linear,need,angular,angular,angular,zero})
    rows_store(adds,{dv.x,dv.y,dv.z,zero,dw.x,dw.y,dw.z,zero})
    rows_store(poses,{q[0],q[1],q[2],q[3],v.x,v.y,v.z,transmute(F)intrinsics.unaligned_load((^#simd[WIDE]u32)(&gyroscopic))})
    rows_store(inertias,{local.xx,local.yy,local.zz,local.xy,local.xz,local.yz,zero,zero})
}

// The root of the set of index, in a forest where parents[i]==i is a root. Halves the paths it walks.
union_find :: proc "contextless" (parents:[]i32,index:i32) -> i32 #no_bounds_check {
    i:=index
    for parents[i]!=i {
        parents[i]=parents[parents[i]]
        i=parents[i]
    }
    return i
}

// Joins the sets of a and b under the lower root.
union_join :: #force_inline proc "contextless" (parents:[]i32,a,b:i32) {
    ra,rb:=union_find(parents,a),union_find(parents,b)
    if ra<rb {parents[rb]=ra} else if rb<ra {parents[ra]=rb}
}

// Assigns a color where the constraint shares no dynamic body with another of the same color. Constraints
// against static or kinematic bodies take the last colors, solved last, which keeps stacks firm.
@(private)
color_assign :: proc "contextless" (st:^Step,a,b:i32) -> int #no_bounds_check {
    dynamic_a:=a>=0 && st.masses[a].inv_mass>0
    dynamic_b:=b>=0 && st.masses[b].inv_mass>0
    words:=st.color_words
    if dynamic_a && dynamic_b {
        wa,ma:=int(a>>6),u64(1)<<u64(a&63)
        wb,mb:=int(b>>6),u64(1)<<u64(b&63)
        for color in 0..<DYNAMIC_COLORS {
            bits:=st.color_bits[color*words:]
            if bits[wa]&ma!=0 || bits[wb]&mb!=0 {continue}
            bits[wa]|=ma
            bits[wb]|=mb
            return color
        }
    } else if dynamic_a || dynamic_b {
        body:=dynamic_a?a:b
        word,mask:=int(body>>6),u64(1)<<u64(body&63)
        for color:=GRAPH_COLORS-1;color>=1;color-=1 {
            bits:=st.color_bits[color*words:]
            if bits[word]&mask!=0 {continue}
            bits[word]|=mask
            return color
        }
    }
    return OVERFLOW_COLOR
}

// Lists the joints and manifolds to solve, grouped by color, and joins the islands they connect.
@(private)
constraints_gather :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    for &cs in st.characters[:st.character_count] {
        if cs.standing && cs.ground>=0 {island_constraint(w,cs.body,cs.ground)}
    }
    used_words:=(st.awake_count+63)/64
    for color in 0..<GRAPH_COLORS {mem.zero_slice(st.color_bits[color*st.color_words:][:used_words])}
    counts:[GRAPH_COLORS+1]int

    st.joint_count=0
    st.joint_single_count=0
    // The joints of the awake bodies in their order; one of two awake bodies comes from the lower slot.
    st.joint_solved_count=0
    for index in st.awake[:st.awake_count] {
        for key:=w.bodies[index].joint_list;key>=0; {
            joint:=&w.joints[key>>1]
            other:=key&1==0?joint.body_b:joint.body_a
            if w.bodies[other].solver_index<0 || other>index {
                st.joint_solved[st.joint_solved_count]=key>>1
                st.joint_solved_count+=1
            }
            key=joint.edges[key&1].next
        }
    }
    JOINT_BUCKETS :: GRAPH_COLORS*LANE_JOINT_KERNELS
    lane_buckets:[JOINT_BUCKETS]int
    lanes:=0
    for i in st.joint_solved[:st.joint_solved_count] {
        joint:=&w.joints[i]
        a,b:=w.bodies[joint.body_a].solver_index,w.bodies[joint.body_b].solver_index
        island_constraint(w,joint.body_a,joint.body_b)
        color:=color_assign(st,a,b)
        // The solver writes the impulses of every joint it lists, and of its axes.
        stamp(w,.Joints,i)
        if joint.kernel==.General {
            st.joint_slots[st.joint_count]=i32(color)
            st.joint_data[st.joint_count].joint=i
            st.joint_count+=1
            counts[color]+=1
            continue
        }
        if color==OVERFLOW_COLOR {
            st.joint_single_slots[st.joint_single_count]=i
            st.joint_single_count+=1
            continue
        }
        bucket:=color*LANE_JOINT_KERNELS+int(joint.kernel)
        st.joint_scratch[lanes]={i,i32(bucket)}
        lanes+=1
        lane_buckets[bucket]+=1
    }
    start:=0
    for color in 0..=GRAPH_COLORS {
        st.joint_color_start[color]=start
        start+=counts[color]
    }
    st.joint_color_start[GRAPH_COLORS+1]=start
    cursor:=st.joint_color_start
    for i in 0..<st.joint_count {
        color:=st.joint_slots[i]
        st.joint_order[cursor[color]]=i32(i)
        cursor[color]+=1
    }
    // A block holds joints of one kernel: each kernel of each color starts a block.
    lane_slots:[JOINT_BUCKETS]int
    joint_blocks:=0
    for color in 0..<GRAPH_COLORS {
        st.joint_block_start[color]=joint_blocks
        for kernel in 0..<LANE_JOINT_KERNELS {
            bucket:=color*LANE_JOINT_KERNELS+kernel
            lane_slots[bucket]=joint_blocks*WIDE
            joint_blocks+=(lane_buckets[bucket]+WIDE-1)/WIDE
        }
    }
    st.joint_block_start[GRAPH_COLORS]=joint_blocks
    for &slot in st.joint_lanes[:joint_blocks*WIDE] {slot=-1}
    for lane in st.joint_scratch[:lanes] {
        st.joint_lanes[lane_slots[lane.bucket]]=lane.joint
        lane_slots[lane.bucket]+=1
    }

    BUCKETS :: (GRAPH_COLORS+1)*MANIFOLD_MAX_POINTS
    buckets:[BUCKETS]int
    count:=0
    edges:=!w.desc.sleep_disabled
    st.island_edge_count=0
    for i,k in st.active[:st.active_count] {
        result:=st.narrowed[k]
        if result.flags&{.Touching,.Overlap}!={.Touching} {continue}
        island_constraint(w,result.body_a,result.body_b)
        if edges {
            st.island_edges[st.island_edge_count]={result.body_a,result.body_b}
            st.island_edge_count+=1
        }
        a,b:=w.bodies[result.body_a].solver_index,w.bodies[result.body_b].solver_index
        // A body seen through a twin turns: the contact is solved as a single.
        turned:=false
        if .Special in result.flags {
            _,side:=contact_turn(w,&w.contacts[i])
            turned=side==1 && a>=0 || side==2 && b>=0
        }
        for manifold in 0..<i32(result.manifolds) {
            points:=manifold==0?i32(result.points):w.blocks[w.contacts[i].extra].manifolds[manifold-1].count
            if points==0 {continue}
            // A block runs every lane for the points of its fullest one: equal counts go together.
            bucket:=(turned?OVERFLOW_COLOR:color_assign(st,a,b))*MANIFOLD_MAX_POINTS+int(MANIFOLD_MAX_POINTS-points)
            st.ref_scratch[count]={i,manifold,i32(bucket),a,b}
            count+=1
            buckets[bucket]+=1
        }
    }
    st.ref_count=count
    slots:[BUCKETS]int
    blocks,colors:=0,0
    for color in 0..<GRAPH_COLORS {
        st.wide_start[color]=blocks
        slot:=blocks*WIDE
        for k in color*MANIFOLD_MAX_POINTS..<(color+1)*MANIFOLD_MAX_POINTS {
            slots[k]=slot
            slot+=buckets[k]
        }
        if slot>blocks*WIDE {colors+=1}
        blocks=(slot+WIDE-1)/WIDE
    }
    st.wide_start[GRAPH_COLORS]=blocks
    w.stats.colors=colors
    for &ref in st.refs[:(blocks+1)*WIDE] {ref.contact=-1}
    // The manifolds without color move to the front of the scratch, in order: each gets a single.
    singles:=0
    for ref in st.ref_scratch[:count] {
        if int(ref.bucket)>=OVERFLOW_COLOR*MANIFOLD_MAX_POINTS {
            st.ref_scratch[singles]=ref
            singles+=1
            continue
        }
        st.refs[slots[ref.bucket]]=ref
        slots[ref.bucket]+=1
    }
    st.single_count=singles
    w.stats.overflow_constraints=singles
    memory:=st.block_memory
    st.wide=contact_blocks_range(memory,0,blocks+1)
    st.singles={
        ([^]Contact_Block(1))(raw_data(memory.blocks[blocks+1:]))[:singles],
        ([^]Contact_Warm(1))(raw_data(memory.warm[blocks+1:]))[:singles],
        ([^]Contact_Rare(1))(raw_data(memory.rare[blocks+1:]))[:singles],
    }
}

@(private)
integrate_velocities_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    st:=&w.step
    if st.fluid_active {
        for i in first..<last {integrate_wet_velocity(w,i,worker)}
        return
    }
    for start:=first;start<last;start+=WIDE {
        gyroscopic:u8
        for i in start..<min(start+WIDE,last) {
            body,drive:=&st.bodies[i],&st.drives[i]
            row:=intrinsics.unaligned_load((^Wide)(&body.v))
            driven:=row*intrinsics.unaligned_load((^Wide)(&drive.scale))+intrinsics.unaligned_load((^Wide)(&drive.add))
            intrinsics.unaligned_store((^Wide)(&body.v),simd.shuffle(driven,row,0,1,2,11,4,5,6,15))
            needs:=transmute(Drive_Needs)drive.scale[3]
            if needs=={} {continue}
            if .Gyroscopic in needs && body.w!={} {gyroscopic|=1<<uint(i-start)}
        }
        if gyroscopic!=0 {gyroscopic_group(st,start,gyroscopic)}
        for i in start..<min(start+WIDE,last) {
            if .Locks not_in transmute(Drive_Needs)st.drives[i].scale[3] {continue}
            body:=&st.bodies[i]
            body.v,body.w=locks_apply(body.flags,body.v,body.w)
        }
    }
}

// Gyroscopic torque, implicit: one Newton step of I(om2-om1)+h om2×Iom2=0 in body axes, for the bodies of a group
// whose spin and inertia make it count: isotropic bodies and those without spin have om x (I om) == 0.
@(private)
gyroscopic_group :: #force_inline proc "contextless" (st:^Step,start:int,lanes:u8) #no_bounds_check {
    F :: Wide
    empty:=(^Lane_Row)(&LANE_EMPTY)
    speeds,motions,poses,inertias,out:[WIDE]^Lane_Row
    #unroll for lane in 0..<WIDE {
        on:=lanes&(1<<uint(lane))!=0
        body,params:=&st.bodies[on?start+lane:start],&st.params[on?start+lane:start]
        speeds[lane]=on?(^Lane_Row)(&body.v):empty
        motions[lane]=on?(^Lane_Row)(&body.dp):empty
        poses[lane]=on?(^Lane_Row)(&params.q0):empty
        inertias[lane]=on?(^Lane_Row)(&params.inertia):empty
        if on {out[lane]=(^Lane_Row)(&body.v)}
    }
    speed,motion,pose,sym:=rows_load(speeds),rows_load(motions),rows_load(poses),rows_load(inertias)
    q:=quat_mul4([4]F{motion[4],motion[5],motion[6],motion[7]},[4]F{pose[0],pose[1],pose[2],pose[3]})
    i:=Sym3(WIDE){sym[0],sym[1],sym[2],sym[3],sym[4],sym[5]}
    om:=rotate_inverse4(q,[3]F{speed[4],speed[5],speed[6]})
    momentum:=sym_mul4(i,om)
    h:F=st.h
    residual:=h*cross4(om,momentum)
    // The columns of I + h ([om]x I - [I om]x).
    c0:=[3]F{i.xx,i.xy,i.xz}
    c1:=[3]F{i.xy,i.yy,i.yz}
    c2:=[3]F{i.xz,i.yz,i.zz}
    zero:F=0
    c0+=h*(cross4(om,c0)-[3]F{zero,momentum.z,-momentum.y})
    c1+=h*(cross4(om,c1)-[3]F{-momentum.z,zero,momentum.x})
    c2+=h*(cross4(om,c2)-[3]F{momentum.y,-momentum.x,zero})
    // To a largest diagonal of one, so that tensors of any size solve.
    scale:=1/simd.max(simd.max(i.xx,simd.max(i.yy,i.zz)),F(1e-30))
    c0*=scale
    c1*=scale
    c2*=scale
    residual*=scale
    c12:=cross4(c1,c2)
    det:=dot4(c0,c12)
    inv:=simd.select(simd.lanes_gt(simd.abs(det),F(MAT3_SINGULAR)),1/det,zero)
    step:=[3]F{inv*dot4(residual,c12),inv*dot4(residual,cross4(c2,c0)),inv*dot4(residual,cross4(c0,c1))}
    turned:=rotate4(q,om-step)
    rows_store(out,{speed[0],speed[1],speed[2],speed[3],turned.x,turned.y,turned.z,speed[7]})
}

// The velocity of a body over a substep, in a world with fluids.
@(private)
integrate_wet_velocity :: proc(w:^World,i,worker:int) #no_bounds_check {
    st:=&w.step
    h:=st.h
    mass:=&st.masses[i]
    if mass.inv_mass==0 {return}
    body,at:=&st.bodies[i],&w.bodies[st.awake[i]]
    inv_inertia:=solver_inv_inertia(mass)
    linear_acceleration,angular_acceleration:=at.inv_mass*at.force+at.gravity_scale*body_gravity_of(w,at),inv_inertia*at.torque
    v,om:Vec3
    if st.wet[i].water_count>0 {
        // The fluid, with its drags implicit: v-u shrinks by 1+h k |v-u|, w by 1+h k_a |w| I^-1, each speed
        // the one at the start of the substep.
        linear,angular,k,angular_k:=fluid_forces(w,i,worker)
        current:=st.wet[i].current
        v=body.v+h*(linear_acceleration+linear)
        if k>0 {v=current+(v-current)*(1/(1+h*k*length(body.v-current)))}
        v*=1/(1+h*at.linear_damping)
        om=body.w+h*(angular_acceleration+angular)
        if angular_k>0 {om=mat3_solve(mat3_diagonal({1,1,1})+(h*angular_k*length(body.w))*inv_inertia,om)}
        om*=1/(1+h*at.angular_damping)
    } else {
        v=(body.v+h*linear_acceleration)*(1/(1+h*at.linear_damping))
        om=(body.w+h*angular_acceleration)*(1/(1+h*at.angular_damping))
    }
    body.v,body.w=v,om
    if st.params[i].gyroscopic && om!={} {gyroscopic_group(st,i,1)}
    if body.flags&BODY_LOCKS!={} {body.v,body.w=locks_apply(body.flags,body.v,body.w)}
}

@(private)
locks_apply :: proc "contextless" (flags:Body_Flags,v,om:Vec3) -> (Vec3,Vec3) {
    v,om:=v,om
    if .Lock_Linear_X in flags {v.x=0}
    if .Lock_Linear_Y in flags {v.y=0}
    if .Lock_Linear_Z in flags {v.z=0}
    if .Lock_Angular_X in flags {om.x=0}
    if .Lock_Angular_Y in flags {om.y=0}
    if .Lock_Angular_Z in flags {om.z=0}
    return v,om
}

@(private)
integrate_positions_task :: #force_inline proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    F :: Wide
    w:=(^World)(data)
    st:=&w.step
    h:F=st.h
    one,half,least:F=1,0.5,1e-30
    max_linear,max_angular:F=w.desc.max_linear_speed,MAX_ROTATION*st.inv_dt
    empty:=(^Lane_Row)(&LANE_EMPTY)
    for start:=first;start<last;start+=WIDE {
        speeds,motions,moved:[WIDE]^Lane_Row
        #unroll for lane in 0..<WIDE {speeds[lane],motions[lane]=empty,empty}
        for i in start..<min(start+WIDE,last) {
            body:=&st.bodies[i]
            if .Locks in transmute(Drive_Needs)st.drives[i].scale[3] {body.v,body.w=locks_apply(body.flags,body.v,body.w)}
            lane:=i-start
            speeds[lane],motions[lane]=(^Lane_Row)(&body.v),(^Lane_Row)(&body.dp)
            moved[lane]=motions[lane]
        }
        speed,motion:=rows_load(speeds),rows_load(motions)
        v,om:=[3]F{speed[0],speed[1],speed[2]},[3]F{speed[4],speed[5],speed[6]}
        v2,om2:=dot4(v,v),dot4(om,om)
        fast,spins:=simd.lanes_gt(v2,max_linear*max_linear),simd.lanes_gt(om2,max_angular*max_angular)
        if simd.reduce_or(fast|spins)!=0 {
            v*=simd.select(fast,max_linear/simd.sqrt(simd.max(v2,least)),one)
            om*=simd.select(spins,max_angular/simd.sqrt(simd.max(om2,least)),one)
            for i in start..<min(start+WIDE,last) {
                st.bodies[i].v,st.bodies[i].w=lane_get3(&v,i-start),lane_get3(&om,i-start)
            }
        }
        dq:=[4]F{motion[4],motion[5],motion[6],motion[7]}
        turn:=(half*h)*om
        // dq advanced by the rotation vector h om, first order, as q_integrate.
        q:=dq+quat_mul4([4]F{turn.x,turn.y,turn.z,F(0)},dq)
        q*=one/simd.sqrt(simd.max(q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3],least))
        rows_store(moved,{motion[0]+h*v.x,motion[1]+h*v.y,motion[2]+h*v.z,motion[3],q[0],q[1],q[2],q[3]})
    }
}

// Writes the result of the step to the bodies and refreshes the boxes of their shapes.
@(private)
finalize_task :: proc(data:rawptr,first,last,worker:int) #no_bounds_check {
    w:=(^World)(data)
    st:=&w.step
    sleep_allowed:=!w.desc.sleep_disabled
    for i in first..<last {
        index:=st.awake[i]
        body:=&w.bodies[index]
        stamp(w,body)
        solved:=&st.bodies[i]
        // The passes after the last move of the substeps leave velocity along locked axes that never moves the body.
        if body.flags&BODY_LOCKS!={} && st.masses[i].inv_mass>0 {solved.v,solved.w=locks_apply(body.flags,solved.v,solved.w)}
        body.linear_velocity,body.angular_velocity=solved.v,solved.w
        body.center+=solved.dp
        body.rotation=q_normalize(solved.dq*body.rotation)
        body.position=body.center-q_rotate(body.rotation,body.local_center)
        body.force,body.torque={},{}
        // The relaxation takes the speed of a push out of an overlap away but not the move: half of it counts,
        // so that a body still being pushed out does not fall asleep inside the other.
        turn:=2*length(Vec3{solved.dq.x,solved.dq.y,solved.dq.z})*body.max_extent
        speed:=max(length(solved.v),length(solved.w)*body.max_extent,0.5*st.inv_dt*(length(solved.dp)+turn))
        if !sleep_allowed || .Sleep_Disabled in body.flags || speed>body.sleep_threshold || st.fluid_active && st.wet[i].restless {
            body.sleep_time=0
        } else {
            body.sleep_time+=st.dt
        }
        xf:=Transform{body.position,body.rotation}
        body.flags-={.Enlarged}
        body_set_toi(body,false)
        for s:=body.shape_list;s>=0;s=w.shapes[s].next {
            shape:=&w.shapes[s]
            stamp(w,shape)
            shape.aabb=shape_aabb(w,shape,xf)
            reach:=shape.aabb
            if .Character in body.flags {reach=spatial.aabb_translate_extend(reach,solved.v*st.dt)}
            if !math.aabb_contains(shape.fat,reach) {
                shape.fat=shape_fat(reach)
                body.flags+={.Enlarged}
            }
        }
    }
}

// Moves in the tree the proxies whose fat box changed, which then need new pairs. Serial: the tree and the list
// of the moved shapes are shared.
@(private)
proxies_update :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    tree:=&w.trees[DYNAMIC_TREE]
    count:=0
    for index in st.awake[:st.awake_count] {
        body:=&w.bodies[index]
        if .Enlarged not_in body.flags {continue}
        for s:=body.shape_list;s>=0;s=w.shapes[s].next {
            shape:=&w.shapes[s]
            if spatial.dynamic_tree_aabb(tree,shape.proxy)==shape.fat {continue}
            st.dyn_moved[count],st.moved_boxes[count]=shape.proxy,shape.fat
            count+=1
            shape_grown(w,s)
        }
    }
    if count==0 {return}
    if parts:=spatial.dynamic_tree_move_all(tree,st.dyn_moved[:count],st.moved_boxes[:count],st.dyn_moved_bits,st.dyn_internals,&st.tree_scratch);parts>0 {
        world_parallel(w,parts,1,w,tree_parts_task)
        spatial.dynamic_tree_rebuild_end(tree,&st.tree_scratch)
    }
}

@(private)
tree_parts_task :: proc(data:rawptr,first,last,worker:int) {
    w:=(^World)(data)
    for part in first..<last {spatial.dynamic_tree_rebuild_part(&w.trees[DYNAMIC_TREE],&w.step.tree_scratch,part)}
}

// The surface of shape A a manifold of a contact is on.
@(private)
manifold_surface :: proc "contextless" (w:^World,contact:^Contact,index:u32) -> Surface {
    a:=&w.shapes[contact.shape_a]
    return a.type==.Heightfield?heightfield_surface(&w.heightfields[a.resource].field,index):{}
}

// Contact events with the impulse of the step, in contact order.
@(private)
step_events :: proc(w:^World) #no_bounds_check {
    st:=&w.step
    for i,k in st.active[:st.active_count] {
        // What the narrow phase left, but for the contacts that continuous collision answered.
        if !st.ccd.answered && .Started not_in st.narrowed[k].flags {continue}
        contact:=&w.contacts[i]
        if contact.flags&{.Started,.Overlap,.Touching}!={.Started,.Touching} {continue}
        if .Debris in (w.bodies[contact.body_a].flags+w.bodies[contact.body_b].flags) {continue}
        manifold:=&w.manifolds[i]
        shape_a,shape_b,body_a,body_b:=contact_handles(w,contact)
        event:=Contact_Begin_Event{shape_a=shape_a,shape_b=shape_b,body_a=body_a,body_b=body_b,normal=manifold.normal,surface=manifold_surface(w,contact,manifold.surface)}
        event.users,_=event_users(w,contact.shape_a,contact.shape_b)
        for point,k in manifold.points[:manifold.count] {
            event.point+=point.point/f32(manifold.count)
            event.impulse+=manifold.impulses[k]
        }
        // In the world, where the copy of a twin touched.
        if through:=contact_through(w,contact);through!=TRANSFORM_IDENTITY {
            event.point,event.normal=xf_point(through,event.point),q_rotate(through.q,event.normal)
        }
        event_push(w,w.events.contact_begin,0,event)
    }
}

// Hits of the contacts of shapes that raise them: the points that approached faster than hit_speed.
@(private)
step_hits :: proc(w:^World) {
    if w.hit_shapes==0 {return}
    st:=&w.step
    for i in st.active[:st.active_count] {
        contact:=&w.contacts[i]
        if contact.shape_b<0 || contact.flags&{.Touching,.Overlap}!={.Touching} {continue}
        if .Hits not_in (w.shapes[contact.shape_a].flags+w.shapes[contact.shape_b].flags) {continue}
        if .Debris in (w.bodies[contact.body_a].flags+w.bodies[contact.body_b].flags) {continue}
        impulse,approach:f32
        point:Vec3
        points:=0
        for m in 0..<contact.manifold_count {
            manifold:=m==0?&w.manifolds[i]:&w.extra_manifolds[contact.extra][m-1]
            for p,k in manifold.points[:manifold.count] {
                if manifold.approaches[k]<w.desc.hit_speed {continue}
                impulse+=manifold.impulses[k]
                approach=max(approach,manifold.approaches[k])
                point+=p.point
                points+=1
            }
        }
        if points==0 || impulse<=0 {continue}
        shape_a,shape_b,_,_:=contact_handles(w,contact)
        through:=contact_through(w,contact)
        event_push(w,w.events.hit,7,Contact_Hit_Event{shape_a=shape_a,shape_b=shape_b,point=xf_point(through,point/f32(points)),normal=q_rotate(through.q,w.manifolds[i].normal),impulse=impulse,approach=approach,surface=manifold_surface(w,contact,w.manifolds[i].surface)})
    }
}

