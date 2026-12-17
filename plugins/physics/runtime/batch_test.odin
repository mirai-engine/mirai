package physics

import "core:testing"
import "mirai:core"

@(test)
kinematic_requests_reach_new_platforms_on_their_first_step :: proc(t:^testing.T) {
    Case :: struct {floors:int,later,missing:bool}
    for c in ([?]Case{
        {0,false,false},
        {BODIES_PER_TICK,false,false},
        {2*BODIES_PER_TICK,true,false},
        {BODIES_PER_TICK,false,true},
    }) {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.settings.shapes=2*BODIES_PER_TICK+8
        for i in 0..<c.floors {physics_test_box(f,{f32(i)*3,-5,0},{1,0.1,1})}
        if c.later {physics_test_step(f)}
        e:core.Entity
        if c.missing {
            e=core.create(&f.entities)
            core.add(&f.transforms,e,core.Transform{rotation=1,scale={1,1,1}})
        } else {
            e=physics_test_box(f,{},{0.5,0.5,0.5},RIGID_BODY_KINEMATIC)
            if c.floors==0 {
                physics_test_settle(f)
                physics_test_place(f,e,{-1,0,0})
            }
        }
        move_kinematic(&f.requests,e,{0.25,0,0})
        physics_test_step(f)
        testing.expect_value(t,len(f.requests.queue.items),0)
        if c.missing {
            testing.expect_value(t,f.problems.count,1)
            testing.expect(t,core.problem_find(&f.problems,e,"physics.request_body")!=nil)
        } else {
            testing.expect_value(t,f.problems.count,0)
            testing.expectf(t,abs(physics_test_pose(f,e).position.x-0.25)<1e-5,
                "new kinematic body missed its first move in %v",c)
            if c.floors>0 {
                testing.expect_value(t,int(f.state.stats.shapes_created),c.floors)
                testing.expect(t,f.state.pending_links)
                physics_test_step(f)
                testing.expect(t,!f.state.pending_links)
                testing.expect_value(t,int(f.state.stats.shapes_created),c.floors+1)
            }
        }
    }
}

// A section that brings more colliders than a tick makes, and takes them away
// in one settle: they come over the next ticks, what does not move first,
// and leave over ticks too. The static ones are shapes of the static body of
// the world, not bodies.
@(test)
bodies_come_and_go_a_part_of_each_tick :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    COUNT :: BODIES_PER_TICK*2+10
    f.settings.bodies,f.settings.shapes=COUNT+8,COUNT+8
    floors:[COUNT]core.Entity
    for &e,i in floors {e=physics_test_box(f,{f32(i)*3,0,0},{1,0.1,1})}
    box:=physics_test_box(f,{0,1,0},{0.5,0.5,0.5},RIGID_BODY_DYNAMIC)
    made :: proc(f:^Physics_Test,entities:[]core.Entity) -> (count:int) {
        for e in entities {
            if l:=link_find(&f.state,e);l!=nil && l.kind!=.None {count+=1}
        }
        return
    }
    walker:=core.create(&f.entities)
    core.add(&f.transforms,walker,core.Transform{{6,1,0},1,{1,1,1}})
    core.add(&f.characters,walker,character_default())
    core.add(&f.colliders,walker,collider_character())
    set_velocity(&f.requests,box,{1,0,0})
    apply_impulse(&f.requests,box,{2,0,0})
    set_velocity(&f.requests,walker,{1,0,0})
    physics_test_step(f)
    testing.expect_value(t,made(f,floors[:]),BODIES_PER_TICK)
    testing.expect_value(t,made(f,{box,walker}),0)
    physics_test_step(f)
    testing.expect_value(t,made(f,floors[:]),BODIES_PER_TICK*2)
    testing.expect_value(t,made(f,{box,walker}),0)
    physics_test_step(f)
    testing.expect_value(t,made(f,floors[:]),COUNT)
    testing.expect_value(t,made(f,{box,walker}),2)
    testing.expect_value(t,int(f.state.stats.bodies_created),1)

    for e in floors {core.disable(&f.colliders,e)}
    // Removals take two whole batches before the new body has a slot.
    platform:=physics_test_box(f,{0,5,0},{1,0.1,1},RIGID_BODY_KINEMATIC)
    move_kinematic(&f.requests,platform,{0,5.25,0})
    physics_test_step(f)
    testing.expect_value(t,made(f,floors[:]),COUNT-BODIES_PER_TICK)
    testing.expect_value(t,len(f.requests.queue.items),0)
    testing.expect_value(t,len(f.state.deferred),1)
    move_kinematic(&f.requests,platform,{0,5.5,0})
    physics_test_step(f)
    testing.expect_value(t,len(f.state.deferred),1)
    physics_test_step(f)
    testing.expect_value(t,len(f.state.deferred),0)
    testing.expect_value(t,f.problems.count,0)
    testing.expect(t,abs(physics_test_pose(f,platform).position.y-5.5)<1e-5)
    testing.expect_value(t,made(f,floors[:]),0)
    testing.expect_value(t,made(f,{box}),1)
}

@(test)
pending_requests_are_bounded_and_follow_the_entity_generation :: proc(t:^testing.T) {
    Outcome :: enum {Ready,Ready_Late,Destroyed,Expired,Full}
    for outcome in Outcome {
        f:=new(Physics_Test)
        defer free(f)
        if !physics_test_init(t,f) {return}
        defer physics_test_destroy(f)
        f.settings.shapes=2*BODIES_PER_TICK+8
        for i in 0..<2*BODIES_PER_TICK {physics_test_box(f,{f32(i)*3,-5,0},{1,0.1,1})}
        body:=RIGID_BODY_DYNAMIC
        body.mass=2
        e:=physics_test_box(f,{},{0.5,0.5,0.5},body)
        set_velocity(&f.requests,e,{1,0,0})
        apply_impulse(&f.requests,e,{4,0,0})
        for _ in 0..<2 {
            apply_force(&f.requests,e,{120,0,0})
            apply_torque(&f.requests,e,{0,10,0})
            physics_test_step(f)
            testing.expect_value(t,len(f.requests.queue.items),0)
            testing.expect_value(t,len(f.state.deferred),2)
        }
        switch outcome {
        case .Ready,.Ready_Late:
            saved:=new(Physics_State)
            defer free(saved)
            defer physics_state_free(saved)
            if !testing.expect(t,physics_state_copy_kept(saved,&f.state)) {return}
            clear(&f.state.deferred)
            if !testing.expect(t,physics_state_copy(&f.state,saved)) {return}
            if outcome==.Ready_Late {f.state.pass=f.state.deferred[0].pass+REQUEST_WAIT_TICKS}
            apply_impulse(&f.requests,e,{2,0,0})
            physics_test_step(f)
            motion,_:=core.get(&f.bodies,e)
            testing.expectf(t,abs(motion.linear.x-4)<0.01 && motion.angular=={},"motion %v",motion)
        case .Destroyed:
            core.destroy(&f.entities,e)
            physics_test_step(f)
        case .Expired:
            sync:=Sync{state=&f.state,problems=&f.problems}
            f.state.pass=f.state.deferred[0].pass+REQUEST_WAIT_TICKS
            requests_resume(&sync)
            testing.expect_value(t,len(f.state.deferred),2)
            f.state.pass+=1
            requests_resume(&sync)
            problem:=core.problem_find(&f.problems,e,"physics.deferred_expired")
            testing.expect(t,problem!=nil && problem.count==2)
        case .Full:
            sync:=Sync{state=&f.state,problems=&f.problems}
            for _ in 0..<BODIES_PER_TICK {
                request_defer(&sync,{entity=e,kind=.Impulse})
            }
            testing.expect_value(t,len(f.state.deferred),BODIES_PER_TICK)
            problem:=core.problem_find(&f.problems,e,"physics.deferred_capacity")
            testing.expect(t,problem!=nil && problem.count==2)
            physics_state_reset(&f.state)
        }
        testing.expect_value(t,len(f.state.deferred),0)
        if outcome!=.Full && outcome!=.Expired {testing.expect_value(t,f.problems.count,0)}
    }
}

@(test)
pending_velocity_sets_keep_only_the_latest_in_order_with_impulses :: proc(t:^testing.T) {
    f:=new(Physics_Test)
    defer free(f)
    if !physics_test_init(t,f) {return}
    defer physics_test_destroy(f)
    COUNT :: BODIES_PER_TICK/REQUEST_WAIT_TICKS+1
    f.settings.shapes=BODIES_PER_TICK+COUNT+1
    for i in 0..<BODIES_PER_TICK {physics_test_box(f,{f32(i)*3,-5,0},{1,0.1,1})}
    boxes:[COUNT]core.Entity
    body:=RIGID_BODY_DYNAMIC
    body.mass=2
    for &e,i in boxes {e=physics_test_box(f,{f32(i)*3,0,0},{0.5,0.5,0.5},body)}
    physics_test_step(f)
    sync:=Sync{state=&f.state,problems=&f.problems}
    for tick in 0..<REQUEST_WAIT_TICKS {
        f.state.pass+=1
        for e,i in boxes {
            requests_apply(&sync,{{entity=e,kind=.Velocity,linear={f32(tick+i),0,0}}})
        }
        if tick==0 {requests_apply(&sync,{{entity=boxes[0],kind=.Impulse,linear={4,0,0}}})}
    }
    requests_apply(&sync,{{entity=boxes[0],kind=.Impulse,linear={2,0,0}}})
    testing.expect_value(t,len(f.state.deferred),COUNT+2)
    testing.expect_value(t,f.problems.count,0)
    physics_test_step(f)
    testing.expect_value(t,len(f.state.deferred),0)
    for e,i in boxes {
        motion,_:=core.get(&f.bodies,e)
        want:=f32(REQUEST_WAIT_TICKS-1+i)+(i==0?f32(1):0)
        testing.expectf(t,abs(motion.linear.x-want)<0.01,
            "box %d got %v, want %v",i,motion.linear.x,want)
    }
}
