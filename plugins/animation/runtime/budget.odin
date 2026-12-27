package anim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import "mirai:core"
import "mirai:std/base"
import lib "mirai:std/anim"
import "mirai:std/jobs"
import mm "mirai:std/math"

// period: the fewest render frames between palette updates; 0: automatic, as often as its size on
// screen needs (budget_interval).
@(component,description="Controls skeletal presentation frequency and priority: automatically, as often as the size of the mesh on screen needs, or every period frames. Clocks, events and root motion still run every fixed tick; how often the pose is evaluated in a tick goes by the distance to the simulation sources (Animation_Budget_Config).")
Animation_Budget :: struct {period:u16 `mirai:"max=120"`,significance:f32 `mirai:"min=0,max=1000"`}
ANIMATION_BUDGET_DEFAULT :: Animation_Budget{significance=1}
// An automatic palette waits while its pose moves less on screen than the eye tells from a
// continuous motion: BUDGET_STEP pixels, for limbs that cross BUDGET_SPEED times the height of
// the mesh a second, as in a run. A mesh of a few pixels waits at most BUDGET_LONGEST seconds.
BUDGET_STEP :: 1
BUDGET_SPEED :: 2
BUDGET_LONGEST :: .25
// The level of detail of the rigs in the fixed tick goes by their distance to the simulation
// sources (Rig_Lod); 0 in cadence_near and cosmetic_distance evaluates every rig in full. Past
// crowd_phases rigs that loop one clip alone, they share the poses of its phases (Pose_Crowd).
@(storage,life="setting")
Animation_Budget_Config :: struct {
    max_palette_updates:u32 `mirai:"advanced"`,
    job_grain:u16 `mirai:"advanced"`, // rigs a job poses at a time; fewer rigs than that take no job. 0: automatic, by their bones and the workers
    cosmetic_distance:f32 `mirai:"min=0,unit=m"`, // past it from every source, a rig leaves out its grounding, bone dynamics and twists
    cadence_near:f32 `mirai:"min=0,unit=m"`,      // per this from a source, a tick less often a rig is posed and searches its matching
    cadence_slowest:f32 `mirai:"min=0,unit=s"`,   // between two poses of a rig at most
    crowd_phases:u16 `mirai:"max=128"`,           // poses a clip is shared in by more rigs than that; 0: none
}
ANIMATION_BUDGET_CONFIG_DEFAULT :: Animation_Budget_Config{cosmetic_distance=25,cadence_near=20,cadence_slowest=.25,crowd_phases=32}
JOB_BONES :: 192  // bones to pose that pay for handing a range to another worker
JOB_RANGES :: 4   // ranges per worker, at most, so uneven rigs still share out

// How many of count rigs, of bones in all, a job takes: those asked for or, at 0, enough bones to pay
// for the job and no more ranges than the workers share out. The poses never depend on it.
job_grain :: proc "contextless" (asked,count,bones,workers:int) -> int {
    if asked>0 {return asked}
    if bones<=0 {return max(count,1)}
    return max((JOB_BONES*count+bones-1)/bones,(count+JOB_RANGES*max(workers,1)-1)/(JOB_RANGES*max(workers,1)),1)
}

Budget_State :: struct {entity:core.Entity,last_update:u64,last_clock:f64}
// pixels: the height its bounds cover on screen (budget_pixels), which sets an automatic period.
Budget_Candidate :: struct {entity:core.Entity,slot:u32,policy:Animation_Budget,pixels:f32,force:bool}
@(storage)
Budget_Runtime :: struct {
    states:[dynamic]Budget_State,
    selected:[dynamic]bool,
    keys,scratch:[dynamic]base.Sort_Key64,
    frame:u64,
    clock:f64, // seconds of the frames it chose for, since the start
    evaluated,throttled:u64, // palettes made and left for a later frame, since the start
}
budget_runtime_free :: proc(runtime:^Budget_Runtime) {if runtime!=nil {delete(runtime.states);delete(runtime.selected);delete(runtime.keys);delete(runtime.scratch);runtime^={}}}

budget_prepare :: proc(runtime:^Budget_Runtime,count:int,problems:^core.Problems) -> bool {
    if runtime==nil || count<0 || count>int(max(u32)) {return false}
    if len(runtime.states)>=count && len(runtime.selected)>=count && len(runtime.keys)>=count && len(runtime.scratch)>=count {return true}
    if resize(&runtime.states,count)!=nil || resize(&runtime.selected,count)!=nil || resize(&runtime.keys,count)!=nil || resize(&runtime.scratch,count)!=nil {
        memory_problem(problems,core.NONE,"the animation budget, so every skinned mesh is posed in this frame")
        return false
    }
    return true
}

// Chooses the palettes made in this frame, which lasts dt seconds. False, with every one made, for
// a candidate whose policy is out of range or that comes twice.
budget_select :: proc(runtime:^Budget_Runtime,candidates:[]Budget_Candidate,frame:u64,dt:f32,config:Animation_Budget_Config,problems:^core.Problems) -> bool {
    if runtime==nil || len(candidates)>len(runtime.selected) || len(candidates)>len(runtime.keys) || len(candidates)>len(runtime.scratch) {return false}
    for candidate in candidates {
        if candidate.entity==core.NONE || int(candidate.slot)>=len(runtime.states) || int(candidate.slot)>=len(runtime.keys) {budget_inconsistent(problems);return false}
        if candidate.policy.period>120 || !finite(candidate.policy.significance) || candidate.policy.significance<0 || candidate.policy.significance>1000 {
            core.report(problems,candidate.entity,"animation.budget_policy","Animation_Budget of this rig has period %d and significance %f; period goes from 0 (automatic) to 120 and significance from 0 to 1000; until it is fixed the budget is off and every skinned mesh is posed each frame",candidate.policy.period,candidate.policy.significance)
            return false
        }
    }
    for candidate in candidates {runtime.keys[candidate.slot].key=0}
    for candidate in candidates {
        if runtime.keys[candidate.slot].key!=0 {budget_inconsistent(problems);return false}
        runtime.keys[candidate.slot].key=1
    }
    if frame<runtime.frame {for &state in runtime.states {state.last_update,state.last_clock=0,0}}
    runtime.frame=frame
    step:=f64(dt) if finite(dt) && dt>0 else 0
    runtime.clock+=step
    eligible,forced:=0,0
    for candidate,i in candidates {
        runtime.selected[i]=false
        state:=&runtime.states[candidate.slot]
        if state.entity!=candidate.entity {state^={entity=candidate.entity}}
        if candidate.force {runtime.selected[i]=true;forced+=1;continue}
        if !budget_due(state^,candidate,frame,runtime.clock,step) {continue}
        runtime.selected[i]=true
        eligible+=1
    }
    limit:=eligible
    if config.max_palette_updates>0 {limit=min(eligible,max(int(config.max_palette_updates)-forced,0))}
    if limit<eligible {
        count:=0
        for candidate,i in candidates {
            if candidate.force || !runtime.selected[i] {continue}
            runtime.selected[i]=false
            if limit==0 {continue}
            state:=&runtime.states[candidate.slot]
            score:=f32(budget_waited(state^,candidate,frame,runtime.clock)*(1+f64(candidate.policy.significance)))
            runtime.keys[count]={key=u64(~base.sort_key_f32(score))<<32|u64(core.entity_index(candidate.entity)),index=u32(i)}
            count+=1
        }
        if limit>0 {
            base.radix_sort64(runtime.keys[:count],runtime.scratch[:count])
            for item in runtime.keys[:limit] {runtime.selected[item.index]=true}
        }
    }
    for candidate,i in candidates {if runtime.selected[i] {state:=&runtime.states[candidate.slot];state.last_update,state.last_clock=frame,runtime.clock}}
    runtime.evaluated+=u64(forced+limit);runtime.throttled+=u64(len(candidates)-forced-limit)
    return true
}

// Seconds an automatic palette may wait for a mesh whose bounds cover pixels of the screen
// height: until its pose moves BUDGET_STEP pixels.
budget_interval :: proc "contextless" (pixels:f32) -> f32 {
    if !(pixels>0) {return BUDGET_LONGEST}
    return min(BUDGET_STEP/(BUDGET_SPEED*pixels),BUDGET_LONGEST)
}

// Whether a candidate waited enough: its period in frames or, automatic, a frame and as long as the
// next frame, step seconds later, would pass budget_interval: fewer frames a second never make it
// wait longer than that.
@(private)
budget_due :: proc "contextless" (state:Budget_State,candidate:Budget_Candidate,frame:u64,clock,step:f64) -> bool {
    age:=frame-state.last_update if frame>=state.last_update else 0
    if candidate.policy.period>0 {return age>=u64(candidate.policy.period)}
    return age>=1 && clock-state.last_clock+step>f64(budget_interval(candidate.pixels))
}

// How many of its waits a candidate has waited.
@(private)
budget_waited :: proc "contextless" (state:Budget_State,candidate:Budget_Candidate,frame:u64,clock:f64) -> f64 {
    if candidate.policy.period>0 {return f64(frame-state.last_update if frame>=state.last_update else 0)/f64(candidate.policy.period)}
    return (clock-state.last_clock)/f64(max(budget_interval(candidate.pixels),1e-3))
}

// The height in pixels of the view that a sphere covers; without a size, as large as it gets.
budget_pixels :: proc "contextless" (view:core.View,center:mm.Vec3,radius:f32) -> f32 {
    if !(view.size.y>0) {return math.INF_F32}
    distance:=max(linalg.length(center-view.position),1e-3)
    switch view.projection {
    case .Orthographic: if view.height>0 {return 2*radius/view.height*view.size.y}
    case .Custom: return abs(view.custom[1,1])*radius/distance*view.size.y
    case .Perspective:
    }
    return radius/(distance*math.tan(.5*(view.fov if view.fov>0 else core.VIEW_DEFAULT.fov)))*view.size.y
}

@(private)
budget_inconsistent :: proc(problems:^core.Problems) {
    core.report(problems,core.NONE,"animation.budget_state","the animation budget got a skinned mesh twice or out of its slots, a bug of the engine; every skinned mesh is posed in this frame; report the scene")
}

Pose_Palette_Work :: struct {
    parents:[]i32,
    previous,current:[]mm.Transform,
    world:[]mm.Transform,
    joints:[]asset.Rig_Joint,
    palette:[]mm.Mat4,
    basis,anchor:mm.Transform,
    part:i32,
    collapsed:mm.Vec3,
    inverse:mm.Mat4,
    alpha:f32,
    bone_offset:u32, // 1: index 0 is the entity of the pose, at basis, its own place there unread
    group:u32, // index of the presentation candidate shared by the rig
    posed:[2]u64, // Playing.posed: works of equal identities have equal poses; 0: only by their memory
    next:u32, // 1 + next mesh using this FK, within the same job
    enabled,ok:bool,
}
Palette_Range :: struct {start,end:uintptr,writes:bool}
Palette_Workspace :: struct {ranges:[]Palette_Range,keys,scratch:[]base.Sort_Key64,allocator:mem.Allocator,checked_count:int}
palette_workspace_free :: proc(workspace:^Palette_Workspace) {
    if workspace==nil {return}
    delete(workspace.ranges,workspace.allocator);delete(workspace.keys,workspace.allocator);delete(workspace.scratch,workspace.allocator);workspace^={}
}
palette_workspace_prepare :: proc(workspace:^Palette_Workspace,count:int,allocator:=context.allocator) -> bool {
    if workspace==nil || count<0 || count>int(max(u32))/6 {return false}
    count:=count*6
    if len(workspace.ranges)>=count && len(workspace.keys)>=count && len(workspace.scratch)>=count {return true}
    ranges,e1:=make([]Palette_Range,count,allocator);keys,e2:=make([]base.Sort_Key64,count,allocator);scratch,e3:=make([]base.Sort_Key64,count,allocator)
    if e1!=nil || e2!=nil || e3!=nil {delete(ranges,allocator);delete(keys,allocator);delete(scratch,allocator);return false}
    palette_workspace_free(workspace);workspace^={ranges=ranges,keys=keys,scratch=scratch,allocator=allocator,checked_count=-1};return true
}

@(private)
palette_range_add :: proc(workspace:^Palette_Workspace,count:^int,changed:^bool,values:[]$T,writes:bool) -> bool {
    if len(values)==0 {return true}
    if count^>=len(workspace.ranges) || len(values)>int(max(uintptr)/uintptr(size_of(T))) || raw_data(values)==nil {return false}
    start:=uintptr(raw_data(values));size:=uintptr(len(values))*size_of(T)
    if start>max(uintptr)-size {return false}
    range:=Palette_Range{start,start+size,writes}
    changed^ ||= workspace.ranges[count^]!=range
    workspace.ranges[count^]=range;count^+=1
    return true
}

@(private)
palette_work_validate :: proc(works:[]Pose_Palette_Work,workspace:^Palette_Workspace) -> (active:int,ok:bool) {
    for &work in works {work.ok=false}
    if workspace==nil {return 0,false}
    previous_count:=workspace.checked_count;workspace.checked_count=-1
    if len(works)>len(workspace.ranges)/6 || len(workspace.keys)<len(workspace.ranges) || len(workspace.scratch)<len(workspace.ranges) {return 0,false}
    count:=0;changed:=false
    for &work in works {
        if !work.enabled {continue}
        if len(work.current)==0 || len(work.parents)!=len(work.current) || len(work.previous)!=len(work.current) || len(work.world)!=len(work.current) || len(work.palette)!=len(work.joints) || !finite(work.alpha) || work.alpha<0 || work.alpha>1 {return 0,false}
        for joint in work.joints {if u64(joint.node)+u64(work.bone_offset)>=u64(len(work.world)) {return 0,false}}
        if !palette_range_add(workspace,&count,&changed,work.parents,false) || !palette_range_add(workspace,&count,&changed,work.previous,false) || !palette_range_add(workspace,&count,&changed,work.current,false) || !palette_range_add(workspace,&count,&changed,work.joints,false) || !palette_range_add(workspace,&count,&changed,work.world,true) || !palette_range_add(workspace,&count,&changed,work.palette,true) {return 0,false}
        active+=1
    }
    if active==0 {workspace.checked_count=previous_count;return 0,true}
    if changed || count!=previous_count {
        for range,i in workspace.ranges[:count] {workspace.keys[i]={key=u64(range.start),index=u32(i)}}
        base.radix_sort64(workspace.keys[:count],workspace.scratch[:count])
        read_end,write_end:=uintptr(0),uintptr(0)
        for key in workspace.keys[:count] {
            range:=workspace.ranges[key.index]
            if range.start<write_end || range.writes && range.start<read_end {return 0,false}
            if range.writes {write_end=max(write_end,range.end)} else {read_end=max(read_end,range.end)}
        }
    }
    workspace.checked_count=count
    return active,true
}

@(private)
palette_work_evaluate :: proc(work:^Pose_Palette_Work,works:[]Pose_Palette_Work=nil) {
    if !work.enabled {work.ok=true;return}
    if !lib.pose_world(work.parents,work.current,work.world,work.basis,
        work.previous,work.alpha,work.bone_offset>0) {return}
    palette_mesh_evaluate(work)
    // Anchor the first mesh last so each sibling reads unanchored FK.
    for next:=work.next;next!=0 && len(works)>0; {
        mesh:=&works[next-1]
        copy(mesh.world,work.world)
        if work.ok && raw_data(mesh.joints)==raw_data(work.joints) && len(mesh.joints)==len(work.joints) && mesh.part==work.part && mesh.inverse==work.inverse {
            copy(mesh.palette,work.palette)
            mesh.collapsed,mesh.ok=work.collapsed,true
        } else {palette_mesh_evaluate(mesh)}
        palette_mesh_anchor(mesh)
        next=mesh.next
    }
    palette_mesh_anchor(work)
}

// Takes the bones of a mesh from its rigid space to where it is drawn.
@(private)
palette_mesh_anchor :: proc(work:^Pose_Palette_Work) {
    if !work.ok || work.anchor.rotation==0 || work.anchor==mm.TRANSFORM_IDENTITY {return}
    for &bone in work.world {bone=mm.transform_compose(work.anchor,bone)}
}

@(private)
palette_mesh_evaluate :: proc(work:^Pose_Palette_Work) {
    for joint,i in work.joints {
        value:=lib.skin_matrix(work.inverse*mm.transform_matrix(work.world[u64(joint.node)+u64(work.bone_offset)]),joint.inverse_bind)
        for row in 0..<4 {for column in 0..<4 {if !finite(value[row,column]) {return}}}
        work.palette[i]=value
    }
    if work.part>0 && int(work.part)<=len(work.world) {
        p:=work.world[work.part-1].position
        work.collapsed=(work.inverse*mm.Vec4{p.x,p.y,p.z,1}).xyz
    }
    work.ok=true
}
@(private)
Palette_Batch :: struct {works:[]Pose_Palette_Work,indices:[]base.Sort_Key64}
@(private)
palette_range_evaluate :: proc(batch:^Palette_Batch,first,last,worker:int) {
    for index in batch.indices[first:last] {
        head:=&batch.works[index.index]
        palette_work_evaluate(head,batch.works)
    }
}

@(private)
palette_posed :: #force_inline proc "contextless" (work:^Pose_Palette_Work) -> bool {return work.posed[0]!=0 && work.posed[1]!=0}

// Budget groups can also contain attached or synced rigs. Only identical FK inputs share: those of
// one rig, and those of the rigs of a crowd in one phase.
@(private)
palette_same_pose :: proc "contextless" (a,b:^Pose_Palette_Work) -> bool {
    same:=raw_data(a.current)==raw_data(b.current) && raw_data(a.previous)==raw_data(b.previous) ||
        palette_posed(a) && a.posed==b.posed
    return same && len(a.current)==len(b.current) && raw_data(a.parents)==raw_data(b.parents) &&
        a.alpha==b.alpha && a.bone_offset==b.bone_offset && a.basis==b.basis
}

// grain: as job_grain asks for it, 0 automatic.
pose_palette_batch :: proc(system:^jobs.Job_System,works:[]Pose_Palette_Work,workspace:^Palette_Workspace,grain:int=0) -> bool {
    if grain<0 {for &work in works {work.ok=false};if workspace!=nil {workspace.checked_count=-1};return false}
    active,ready:=palette_work_validate(works,workspace)
    if !ready {return false}
    if active==0 {for &work in works {work.ok=true};return true}
    // The sort scratch is free after validating every read and write range.
    heads:=workspace.scratch[:2*active]
    for &head in heads {head.index=0}
    count,bones:=0,0
    for &work,i in works {
        work.next=0
        if !work.enabled {work.ok=true;continue}
        key:=work.posed[0] if palette_posed(&work) else u64(uintptr(raw_data(work.current)))
        slot:=int(base.hash_u64(key)%u64(len(heads)))
        for heads[slot].index!=0 && !palette_same_pose(&works[heads[slot].index-1],&work) {
            slot=(slot+1)%len(heads)
        }
        if heads[slot].index!=0 {
            leader:=&works[heads[slot].index-1]
            work.next,leader.next=leader.next,u32(i+1)
            continue
        }
        heads[slot].index=u32(i+1)
        workspace.keys[count].index=u32(i)
        count+=1
        bones+=len(work.current)
    }
    batch:=Palette_Batch{works,workspace.keys[:count]}
    workers:=jobs.worker_count(system) if system!=nil else 1
    grain:=job_grain(grain,count,bones,workers)
    if count>grain && workers>1 {
        jobs.parallel_for(system,jobs.OWNER,count,grain,palette_range_evaluate,&batch)
    } else {palette_range_evaluate(&batch,0,count,jobs.OWNER)}
    for work in works {if !work.ok {workspace.checked_count=-1;return false}}
    return true
}
