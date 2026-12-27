package ragdoll

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import phys "plugins:physics/runtime"

@(private)
LIMBS :: [?]string{
    "chest","head","arm_l","forearm_l","arm_r","forearm_r",
    "thigh_l","shin_l","foot_l","thigh_r","shin_r","foot_r",
}

// Interleave the rows of the rigs. Each body sets a distinct world pose in a flat skeleton.
@(private)
rigs_init :: proc(t:^testing.T,f:^Ragdoll_Fixture,count:int) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.playback.frame=1
    for i in 0..<count {
        rig:=core.create(&f.entities)
        core.add(&f.transforms,rig,core.from_math(mm.TRANSFORM_IDENTITY))
        core.add(&f.configs,rig,RAGDOLL_DEFAULT)
        state:=anim.Playing{entity=rig,bound=u64(i+1),seen=1,finished=1,pose_ready=true}
        n:=len(LIMBS)+1
        state.parents=make([]i32,n)
        state.parents[0]=-1
        state.targets=make([]u64,n)
        state.targets[0]=base.name_hash("actor")
        for name,j in LIMBS {state.targets[j+1]=base.name_hash(name)}
        state.rest=make([]mm.Transform,n)
        for &bone in state.rest {bone=mm.TRANSFORM_IDENTITY}
        if !anim.playing_pose_resize(&state,n) {anim.playing_free(&state);return false}
        copy(anim.playing_pose(&state,.Local),state.rest)
        copy(anim.playing_pose(&state,.Sampled),state.rest)
        append(&f.playback.states,state)
        resize(&f.playback.rows,core.entity_index(rig)+1)
        f.playback.rows[core.entity_index(rig)]=i32(i+1)
    }
    for name,j in LIMBS {
        bone:=RAGDOLL_BONE_DEFAULT
        bone.bone=anim.bone_ref(name)
        for &state,i in f.playback.states {
            entity:=core.create(&f.entities)
            bone.rig=state.entity
            core.add(&f.bones,entity,bone)
            core.add(&f.rigids,entity,phys.RIGID_BODY_DYNAMIC)
            core.add(&f.transforms,entity,{{f32(i+1),f32(j+1),0},1,{1,1,1}})
        }
    }
    ragdoll_fixture_settle(f)
    if !anim.rig_poses_layout(&f.poses,&f.playback) {return false}
    for &pose in f.poses.rigs {pose.parent,pose.posed,pose.tick=mm.TRANSFORM_IDENTITY,true,1}
    return true
}

@(private)
rigs_expect :: proc(t:^testing.T,f:^Ragdoll_Fixture) {
    testing.expect_value(t,f.problems.count,0)
    testing.expect_value(t,core.count(&f.states),len(f.playback.states)*len(LIMBS))
    for &state,i in f.playback.states {
        for _,j in LIMBS {
            want:=mm.Transform{{f32(i+1),f32(j+1),0},1,{1,1,1}}
            testing.expect_value(t,state.world[j+1],want)
        }
    }
}

// Time the two fixed steps and the settle between them with stationary simulated bodies.
// mirai test --no-gpu plugins/ragdoll/runtime bench_ragdoll_rigs -define:MIRAI_BENCH=true
@(test)
bench_ragdoll_rigs :: proc(t:^testing.T) {
    if !#config(MIRAI_BENCH,false) {return}
    for count in ([?]int{10,100,500}) {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !testing.expect(t,rigs_init(t,f,count)) {return}
        defer ragdoll_fixture_free(f)
        for _ in 0..<4 {ragdoll_fixture_prepare(f);ragdoll_fixture_pose(f)}
        rigs_expect(t,f)
        samples:[31]time.Duration
        for &sample in samples {
            start:=time.tick_now()
            ragdoll_fixture_prepare(f)
            ragdoll_fixture_pose(f)
            sample=time.tick_since(start)
        }
        slice.sort(samples[:])
        fmt.printfln("BENCH ragdoll %d rigs, %d bodies/rig, median %.3f us/tick",
            count,len(LIMBS),time.duration_microseconds(samples[len(samples)/2]))
        rigs_expect(t,f)
    }
}

@(test)
interleaved_ragdolls_set_exact_poses_without_allocating_on_stable_ticks :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    context.allocator=mem.tracking_allocator(&track)
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !testing.expect(t,rigs_init(t,f,10)) {return}
    defer ragdoll_fixture_free(f)
    context.temp_allocator=context.allocator
    for _ in 0..<4 {ragdoll_fixture_prepare(f);ragdoll_fixture_pose(f)}
    before:=track.total_allocation_count
    for _ in 0..<16 {ragdoll_fixture_prepare(f);ragdoll_fixture_pose(f)}
    testing.expect_value(t,track.total_allocation_count,before)
    rigs_expect(t,f)
}

// Compare the actual commands with the config-major, bone-minor order of the tables.
@(test)
body_requests_keep_table_order_after_rebinding_removing_and_adding_rows :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !testing.expect(t,rigs_init(t,f,3)) {return}
    defer ragdoll_fixture_free(f)
    for row in 0..<3 {core.edit_at(&f.configs,row).mode=.Animated}
    a,b:=core.entity_at(&f.configs,0),core.entity_at(&f.configs,1)
    body,bone:=core.entity_at(&f.bones,1),core.at(&f.bones,1)
    core.add(&f.reads,a,anim.Pose_Read{})
    for step in 0..<5 {
        switch step {
        case 1: core.edit_at(&f.bones,2).rig=b
        case 2: core.remove(&f.configs,a);core.remove(&f.bones,body)
        case 3: core.add(&f.configs,a,Ragdoll{mode=.Animated});core.add(&f.bones,body,bone)
        case 4: core.edit(&f.configs,b).mode=.Disabled
        }
        ragdoll_fixture_settle(f)
        ragdoll_fixture_prepare(f)
        requests:=core.take(&f.requests.queue)
        at:=0
        for root in 0..<core.count(&f.configs) {
            if core.at(&f.configs,root).mode==.Disabled {continue}
            rig:=core.entity_at(&f.configs,root)
            for row in 0..<core.count(&f.bones) {
                if core.at(&f.bones,row).rig!=rig {continue}
                for at<len(requests) && requests[at].kind==.Release_Manipulation {at+=1}
                if !testing.expect(t,at<len(requests)) {return}
                entity:=core.entity_at(&f.bones,row)
                want:=phys.Body_Request{entity=entity,kind=.Manipulate,rotation=1,override=true}
                testing.expect_value(t,requests[at],want)
                at+=1
            }
        }
        for request in requests[at:] {testing.expect(t,request.kind==.Release_Manipulation)}
        testing.expect(t,core.has(&f.reads,a))
        testing.expect_value(t,core.has(&f.reads,b),step!=4)
        testing.expect_value(t,f.problems.count,0)
    }
}

@(test)
the_last_body_for_a_bone_wins_even_when_rows_move_between_steps :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !testing.expect(t,rigs_init(t,f,2)) {return}
    defer ragdoll_fixture_free(f)
    extra:=core.create(&f.entities)
    core.add(&f.bones,extra,core.at(&f.bones,0))
    core.add(&f.rigids,extra,phys.RIGID_BODY_DYNAMIC)
    core.add(&f.transforms,extra,{{42,0,0},1,{1,1,1}})
    ragdoll_fixture_settle(f)
    ragdoll_fixture_prepare(f)
    ragdoll_fixture_pose(f)
    testing.expect_value(t,f.playback.states[0].world[1].position.x,f32(42))
    ragdoll_fixture_prepare(f)
    core.remove(&f.bones,core.entity_at(&f.bones,1))
    ragdoll_fixture_settle(f)
    testing.expect_value(t,core.row_of(&f.bones,extra),1)
    ragdoll_fixture_pose(f)
    testing.expect_value(t,f.playback.states[0].world[1].position.x,f32(42))
    testing.expect_value(t,f.problems.count,0)
}
