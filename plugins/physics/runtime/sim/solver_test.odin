package mirai_physics

import "core:testing"
import "core:mem"
import cmath "core:math"
import math "mirai:std/math"

// More new pairs than the pair buffer holds: which ones become contacts must not depend on the workers.
@(test)
overflowing_pairs_do_not_depend_on_the_workers :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,8)
    defer test_pool_destroy(&pool)
    a,b:World
    testing.expect(t,test_world_threaded(&a,nil,256,1024,8))
    testing.expect(t,test_world_threaded(&b,&pool,256,1024,8))
    defer world_destroy(&a)
    defer world_destroy(&b)
    for w in ([2]^World{&a,&b}) {
        test_ground(w)
        // The clump alone has 1,225 pairs, plus loose spheres far apart.
        for i in 0..<50 {test_body(w,Sphere{0.5},{f32(i%4)*0.3,0.5+f32(i/16)*0.3,f32(i/4%4)*0.3})}
        for i in 0..<150 {test_body(w,Sphere{0.2},{f32(i%15)*2-14,0.5,f32(i/15)*2+4})}
    }
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,b.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    for step in 0..<20 {
        world_step(&a,1.0/60)
        {
            backing:=b.allocator
            b.allocator=mem.tracking_allocator(&tracker)
            context.allocator=b.allocator
            world_step(&b,1.0/60)
            b.allocator=backing
        }
        if step==0 {
            testing.expect(t,a.step.pair_replay && b.step.pair_replay)
            testing.expect_value(t,world_stats(&a).contacts,1024)
            for key,i in b.step.pairs {
                if i>0 && !testing.expect(t,key>b.step.pairs[i-1]) {return}
            }
        }
        if !test_same(t,&a,&b,"the pairs found by eight workers differ at step %v",step) {return}
    }
    testing.expect_value(t,tracker.total_allocation_count,0)
}

// A steel ball bearing of 1 mm: its inertia is about 1.3e-11 kg m2, and the determinant of the tensor 2e-33.
@(test)
a_tiny_ball_turns_under_torques_and_offset_impulses :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ball:=body_create(&w,{type=.Dynamic,position={0,5,0},rotation=QUAT_IDENTITY,gravity_scale=1,sleep_threshold=0.05})
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Sphere{0.001}
    shape.density=7850
    shape_create(&w,ball,shape)
    mass,_,inertia:=body_mass_properties(&w,ball)
    expect_near(t,inertia[0,0],0.4*mass*1e-6,1e-15)
    body_apply_angular_impulse(&w,ball,{1e-11,0,0})
    expect_near(t,body_angular_velocity(&w,ball).x,1e-11/inertia[0,0],1e-3)
    body_apply_impulse_at(&w,ball,{1e-8,0,0},body_center(&w,ball)+{0,0.001,0})
    expect_near(t,body_angular_velocity(&w,ball).z,-1e-11/inertia[0,0],1e-3)
    body_set_velocity(&w,ball,{},{})
    body_apply_torque(&w,ball,{0,1e-10,0})
    world_step(&w,1.0/60)
    expect_near(t,body_angular_velocity(&w,ball).y,1e-10/inertia[1,1]/60,1e-3)
}

// A steel block of 200 m hangs from a joint at one end: its inverse inertia is about 2e-12 and the determinant
// of the angular mass of the joint about 1e-33.
@(test)
a_fixed_joint_holds_a_huge_block :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    wall:=test_anchor(&w,{0,100,0})
    block:=body_create(&w,{type=.Dynamic,position={100,100,0},rotation=QUAT_IDENTITY,gravity_scale=1})
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=Box{{100,5,5}}
    shape.density=8000
    shape_create(&w,block,shape)
    joint_create(&w,test_joint(&w,.Fixed,wall,block,{0,100,0}))
    body_set_sleep_disabled(&w,block,true)
    test_steps(&w,120)
    testing.expectf(t,abs(body_rotation(&w,block).w)>0.9999,"the block turned to %v",body_rotation(&w,block))
}

// The ball joins the island of the stack while it touches it; once it rolls away the island splits and the
// stack falls asleep alone.
@(test)
a_ball_that_rolls_away_lets_the_stack_it_touched_fall_asleep :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    test_ground(&w)
    boxes:[3]Body_Handle
    for &box,i in boxes {box=test_body(&w,Box{{0.5,0.5,0.5}},{0,0.5+f32(i),0})}
    ball:=test_body(&w,Sphere{0.5},{1.0,0.5,0})
    body_set_sleep_disabled(&w,ball,true)
    test_steps(&w,30)
    testing.expect_value(t,world_stats(&w).islands,1)
    body_set_velocity(&w,ball,{4,0,0},{0,0,-8})
    test_steps(&w,90)
    testing.expect(t,body_is_awake(&w,ball))
    for box in boxes {testing.expect(t,!body_is_awake(&w,box))}
    // Touching the stack again wakes it and joins the islands.
    body_set_transform(&w,ball,{1.0,0.5,0},QUAT_IDENTITY)
    body_set_velocity(&w,ball,{-1,0,0},{})
    test_steps(&w,2)
    for box in boxes {testing.expect(t,body_is_awake(&w,box))}
    testing.expect_value(t,world_stats(&w).islands,1)
}

// Two boxes that touched share an island; after one is moved away, putting the other to sleep leaves it awake.
@(test)
putting_a_body_to_sleep_takes_only_what_still_touches_it :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    test_ground(&w)
    a:=test_body(&w,Box{{0.5,0.5,0.5}},{0,0.5,0})
    b:=test_body(&w,Box{{0.5,0.5,0.5}},{0,1.5,0})
    c:=test_body(&w,Box{{0.5,0.5,0.5}},{0,2.5,0})
    test_steps(&w,10)
    testing.expect_value(t,world_stats(&w).islands,1)
    body_set_transform(&w,c,{5,0.5,0},QUAT_IDENTITY)
    test_steps(&w,2)
    body_set_awake(&w,a,false)
    testing.expect(t,!body_is_awake(&w,a) && !body_is_awake(&w,b))
    testing.expect(t,body_is_awake(&w,c))
    // A push wakes the island of the body and nothing else.
    body_apply_impulse(&w,b,{0,1,0})
    testing.expect(t,body_is_awake(&w,a) && body_is_awake(&w,b))
    test_steps(&w,1)
    testing.expect_value(t,world_stats(&w).islands,2)
}

// A body asleep on another and under a third changes type: it leaves its island with its contacts, and wakes
// as what it becomes with what rested on it.
@(test)
a_body_asleep_between_others_changes_type :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    test_ground(&w)
    a:=test_body(&w,Box{{0.5,0.5,0.5}},{0,0.5,0})
    b:=test_body(&w,Box{{0.5,0.5,0.5}},{0,1.5,0})
    for type in ([3]Body_Type{.Kinematic,.Dynamic,.Static}) {
        test_steps(&w,10)
        body_set_awake(&w,a,false)
        testing.expect(t,!body_is_awake(&w,a))
        body_set_type(&w,a,type)
        testing.expect_value(t,body_type(&w,a),type)
        testing.expect(t,body_is_awake(&w,a)==(type!=.Static) && body_is_awake(&w,b))
    }
}

// Sixty boxes on a plank: the plank cannot take a color for each of its manifolds, and the rest run in order
// on single lanes. They hold the boxes as firmly, and the same with any number of workers.
@(test)
manifolds_without_color_hold_a_load_the_same_with_any_workers :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    a,b:World
    testing.expect(t,test_world_threaded(&a,nil,256,2048,8))
    testing.expect(t,test_world_threaded(&b,&pool,256,2048,8))
    defer world_destroy(&a)
    defer world_destroy(&b)
    for w in ([2]^World{&a,&b}) {
        w.desc.sleep_disabled=true
        test_ground(w)
        test_body(w,Box{{4,0.1,1}},{0,0.1,0})
        for i in 0..<60 {test_body(w,Box{{0.15,0.15,0.15}},{(f32(i%20)-9.5)*0.38,0.36,(f32(i/20)-1)*0.6})}
    }
    for step in 0..<120 {
        world_step(&a,1.0/60)
        world_step(&b,1.0/60)
        if world_hash(&a)!=world_hash(&b) {
            testing.expectf(t,false,"four workers changed the result at step %v",step)
            return
        }
    }
    testing.expectf(t,world_stats(&a).overflow_constraints>=40,"%v manifolds without color",world_stats(&a).overflow_constraints)
    for i in 0..<60 {
        box:=body_handle(&a,i32(2+i))
        expect_near3(t,body_position(&a,box),{(f32(i%20)-9.5)*0.38,0.35,(f32(i/20)-1)*0.6},0.01)
    }
}

// A hub hangs 30 balls on distance joints and chains of every joint type that lanes solve: the hub cannot
// take a color for each of its joints, and the rest run in order on single lanes. The same with any workers.
@(test)
joints_without_color_hold_the_same_with_any_workers :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    a,b:World
    testing.expect(t,test_world_threaded(&a,nil,256,2048,64))
    testing.expect(t,test_world_threaded(&b,&pool,256,2048,64))
    defer world_destroy(&a)
    defer world_destroy(&b)
    for w in ([2]^World{&a,&b}) {
        w.desc.sleep_disabled=true
        anchor:=test_anchor(w,{0,10,0})
        hub:=test_body(w,Box{{0.5,0.5,0.5}},{0,8,0})
        joint_create(w,test_joint(w,.Fixed,anchor,hub,{0,9,0}))
        for i in 0..<30 {
            angle:=f32(i)*2*PI/30
            ball:=test_body(w,Sphere{0.1},{2*cmath.cos(angle),8,2*cmath.sin(angle)})
            joint_create(w,test_distance(hub,ball,2,2))
        }
        types:=[4]Test_Joint{.Spherical,.Revolute,.Prismatic,.Fixed}
        for type,k in types {
            previous:=anchor
            for link in 0..<5 {
                position:=Vec3{f32(k)*2-3,6-f32(link)*0.6,4}
                body:=test_body(w,Box{{0.1,0.2,0.1}},position)
                desc:=test_joint(w,type,previous,body,position+{0,0.3,0},{0,0,1})
                if type==.Prismatic {desc.linear[0]={motion=.Limited,lower=-0.05,upper=0.05}}
                joint_create(w,desc)
                previous=body
            }
        }
    }
    for step in 0..<120 {
        world_step(&a,1.0/60)
        world_step(&b,1.0/60)
        if world_hash(&a)!=world_hash(&b) {
            testing.expectf(t,false,"four workers changed the result at step %v",step)
            return
        }
    }
    testing.expectf(t,a.step.joint_single_count>=10,"%v joints without color",a.step.joint_single_count)
    hub:=body_handle(&a,1)
    expect_near3(t,body_position(&a,hub),{0,8,0},0.02)
    for i in 0..<30 {
        ball:=body_handle(&a,i32(2+i))
        expect_near(t,length(body_position(&a,ball)-body_center(&a,hub)),2,0.02)
    }
}

// Far more new pairs than contacts fit: the pair buffer fills, and only real pairs of the clump become contacts.
@(test)
a_full_pair_buffer_makes_contacts_only_of_real_pairs :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    a,b:World
    testing.expect(t,test_world_threaded(&a,nil,256,100,8))
    testing.expect(t,test_world_threaded(&b,&pool,256,100,8))
    defer world_destroy(&a)
    defer world_destroy(&b)
    for w in ([2]^World{&a,&b}) {
        test_ground(w)
        for i in 0..<70 {test_body(w,Sphere{0.5},{f32(i%4)*0.3,0.5+f32(i/16)*0.3,f32(i/4%4)*0.3})}
        for i in 0..<70 {test_body(w,Sphere{0.2},{f32(i%10)*2-9,0.5,f32(i/10)*2+4})}
    }
    for step in 0..<10 {
        world_step(&a,1.0/60)
        world_step(&b,1.0/60)
        for &contact in a.contacts[:a.contact_high] {
            if contact.shape_b<0 {continue}
            testing.expect(t,contact.shape_a!=contact.shape_b && contact.body_a!=contact.body_b)
        }
        if world_hash(&a)!=world_hash(&b) {
            testing.expectf(t,false,"four workers changed the result at step %v",step)
            return
        }
    }
    testing.expect(t,world_stats(&a).contact_capacity_exhausted>0)
}

// The step walks the lists of the awake bodies and of the moved shapes instead of every slot: with thousands
// asleep it integrates only the awake ones, and the lists hold exactly the bodies that are awake and the
// shapes that need pairs through sleep, waking, a change of type, a removal and a restore.
@(test)
the_step_visits_only_the_awake_bodies :: proc(t:^testing.T) {
    lists_hold :: proc(t:^testing.T,w:^World) {
        listed,previous:=0,i32(-1)
        for i:=w.awake_head;i>=0;i=w.bodies[i].awake_next {
            testing.expect(t,w.bodies[i].generation&1!=0 && .Awake in w.bodies[i].flags && w.bodies[i].awake_prev==previous)
            listed,previous=listed+1,i
        }
        moved,previous_shape:=0,i32(-1)
        for i:=w.moved_head;i>=0;i=w.shapes[i].moved_next {
            testing.expect(t,w.shapes[i].generation&1!=0 && .Moved in w.shapes[i].flags && w.shapes[i].moved_prev==previous_shape)
            moved,previous_shape=moved+1,i
        }
        awake,flagged:=0,0
        for &body in w.bodies[:w.body_high] {if body.generation&1!=0 && .Awake in body.flags {awake+=1}}
        for &shape in w.shapes[:w.shape_high] {if shape.generation&1!=0 && .Moved in shape.flags {flagged+=1}}
        testing.expect_value(t,listed,awake)
        testing.expect_value(t,moved,flagged)
    }
    w:=new(World)
    defer free(w)
    testing.expect(t,test_world_threaded(w,nil,4096,16384,8))
    defer world_destroy(w)
    test_ground(w,{60,1,60})
    for i in 0..<3000 {
        desc:=BODY_DESC_DEFAULT
        desc.position,desc.asleep={(f32(i%55)-27)*1.1,0.25,(f32(i/55)-27)*1.1},true
        shape:=SHAPE_DESC_DEFAULT
        shape.geometry=Box{{0.25,0.25,0.25}}
        shape_create(w,body_create(w,desc),shape)
    }
    falling:=[3]Body_Handle{test_body(w,Sphere{0.2},{0,3,80}),test_body(w,Sphere{0.2},{3,3,80}),test_body(w,Sphere{0.2},{6,3,80})}
    lists_hold(t,w)
    for _ in 0..<5 {world_step(w,1.0/60)}
    integrated,_:=world_stepped(w)
    testing.expect_value(t,len(integrated),3)
    testing.expect_value(t,w.moved_head,i32(-1))
    lists_hold(t,w)
    asleep:=Body_Handle(body_handle(w,500))
    body_set_awake(w,asleep,true)
    body_set_type(w,falling[0],.Static)
    body_destroy(w,falling[1])
    lists_hold(t,w)
    kept:World
    defer world_destroy(&kept)
    testing.expect(t,test_keep(&kept,w))
    world_step(w,1.0/60)
    integrated,_=world_stepped(w)
    testing.expect_value(t,len(integrated),2)
    body_set_type(w,falling[0],.Dynamic)
    lists_hold(t,w)
    testing.expect(t,test_restore(w,&kept))
    lists_hold(t,w)
    for _ in 0..<60 {world_step(w,1.0/60)}
    lists_hold(t,w)
    testing.expect(t,world_stats(w).awake_bodies<=2)
}

// The pair hash set stays consistent with every contact list, and every pair whose boxes meet has its contact, through
// churn, filters that change and a restore.
@(test)
every_pair_that_meets_has_one_contact_through_churn_and_restore :: proc(t:^testing.T) {
    verify_pairs :: proc(t:^testing.T,w:^World) {
        live:=0
        for &c,i in w.contacts[:w.contact_high] {
            if c.shape_b<0 {continue}
            live+=1
            testing.expect_value(t,contact_find(w,c.shape_a,c.shape_b),i32(i))
            testing.expect_value(t,contact_find(w,c.shape_b,c.shape_a),i32(i))
        }
        testing.expect_value(t,live,int(w.contact_count))
        // What moved in the last step looks for its pairs in the next one.
        for &a,i in w.shapes[:w.shape_high] {
            if a.generation&1==0 || .Moved in a.flags {continue}
            for &b,j in w.shapes[:i] {
                if b.generation&1==0 || .Moved in b.flags || a.body==b.body || !math.aabb_overlaps(a.fat,b.fat) || !shapes_should_collide(w,&a,&b) {continue}
                testing.expectf(t,contact_find(w,i32(i),i32(j))>=0,"shapes %v and %v meet without a contact",j,i)
            }
        }
    }
    w,kept:World
    testing.expect(t,test_world(&w,256,2048))
    defer world_destroy(&w)
    defer world_destroy(&kept)
    test_ground(&w)
    bodies:[40]Body_Handle
    for &b,i in bodies {b=test_body(&w,Sphere{0.4},{f32(i%5)*0.55,0.4+f32(i/5)*0.55,0})}
    for step in 0..<25 {
        world_step(&w,1.0/60)
        verify_pairs(t,&w)
        body,_:=body_read(&w,bodies[20])
        shape:=shape_handle(&w,body.shape_list)
        if step==5 {shape_set_filter(&w,shape,{})}
        if step==8 {shape_set_filter(&w,shape,FILTER_DEFAULT)}
        if step==10 {testing.expect(t,test_keep(&kept,&w))}
        if step==15 {
            for i in 0..<15 {body_destroy(&w,bodies[i])}
            verify_pairs(t,&w)
        }
    }
    testing.expect(t,test_restore(&w,&kept))
    verify_pairs(t,&w)
    body_destroy(&w,bodies[0])
    verify_pairs(t,&w)
    world_step(&w,1.0/60)
    verify_pairs(t,&w)
}

// Two shapes that part while the pairs of a step do not fit find each other again when they come back.
@(test)
a_pair_that_parts_in_a_full_step_is_found_again :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w,64,4))
    defer world_destroy(&w)
    world_set_gravity(&w,{})
    a,b:=test_body(&w,Sphere{0.5},{0,0,0}),test_body(&w,Sphere{0.5},{1.1,0,0})
    body_a,_:=body_read(&w,a)
    body_b,_:=body_read(&w,b)
    world_step(&w,1.0/60)
    testing.expect(t,contact_find(&w,body_a.shape_list,body_b.shape_list)>=0)
    crowd:[8]Body_Handle
    for &body,i in crowd {body=test_body(&w,Sphere{0.5},{20+f32(i)*0.05,0,0})}
    for _ in 0..<4 {
        body_set_velocity(&w,a,{-12,0,0},{})
        world_step(&w,1.0/60)
    }
    testing.expect(t,contact_find(&w,body_a.shape_list,body_b.shape_list)<0)
    for _ in 0..<4 {
        body_set_velocity(&w,a,{12,0,0},{})
        world_step(&w,1.0/60)
    }
    body_set_velocity(&w,a,{},{})
    for body in crowd {body_destroy(&w,body)}
    world_step(&w,1.0/60)
    testing.expect(t,math.aabb_overlaps(w.shapes[body_a.shape_list].fat,w.shapes[body_b.shape_list].fat))
    testing.expect(t,contact_find(&w,body_a.shape_list,body_b.shape_list)>=0)
}

// Isotropic bodies (spheres, cubes) skip the gyroscopic Newton solve while anisotropic bodies still tumble.
@(test)
isotropic_bodies_skip_gyroscopic_solve_while_anisotropic_bodies_tumble :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    world_set_gravity(&w,{})
    sphere:=test_body(&w,Sphere{0.5},{0,0,0})
    cube:=test_body(&w,Box{{0.5,0.5,0.5}},{3,0,0})
    plank:=test_body(&w,Box{{1.0,0.5,0.1}},{6,0,0})
    locked:=test_body(&w,Box{{1.0,0.5,0.1}},{9,0,0})
    body_set_locks(&w,locked,{.Lock_Angular_X,.Lock_Angular_Y,.Lock_Angular_Z})
    for b in ([4]Body_Handle{sphere,cube,plank,locked}) {
        body_set_sleep_disabled(&w,b,true)
        body_set_damping(&w,b,0,0)
        body_set_velocity(&w,b,{},{0.5,15,0.5})
    }
    world_step(&w,1.0/60)
    gyro_of :: proc(w:^World,h:Body_Handle) -> bool {
        slot:=body_slot(h)
        for s,i in w.step.awake[:w.step.awake_count] {
            if s==slot {return .Gyroscopic in transmute(Drive_Needs)w.step.drives[i].scale[3]}
        }
        return false
    }
    testing.expect(t,!gyro_of(&w,sphere))
    testing.expect(t,!gyro_of(&w,cube))
    testing.expect(t,gyro_of(&w,plank))
    testing.expect(t,!gyro_of(&w,locked))
    // Spinning near the intermediate principal axis (Y) causes an asymmetric plank to flip (tumble),
    // while isotropic bodies preserve their angular velocity vector exactly.
    sphere_w0:=body_angular_velocity(&w,sphere)
    cube_w0:=body_angular_velocity(&w,cube)
    min_local_wy:=q_inv_rotate(body_rotation(&w,plank),body_angular_velocity(&w,plank)).y
    for _ in 0..<180 {
        world_step(&w,1.0/60)
        local_w:=q_inv_rotate(body_rotation(&w,plank),body_angular_velocity(&w,plank))
        min_local_wy=min(min_local_wy,local_w.y)
    }
    expect_near3(t,body_angular_velocity(&w,sphere),sphere_w0,1e-4)
    expect_near3(t,body_angular_velocity(&w,cube),cube_w0,1e-4)
    testing.expectf(t,min_local_wy<0,"anisotropic plank did not flip about intermediate axis: min local wy=%v",min_local_wy)
}

// Restitution is skipped when all contacts are inelastic, and 2-iteration energy-bounded restitution
// prevents energy gain in an elastic stack while preserving worker-count determinism.
@(test)
restitution_skips_inelastic_scenes_and_bounds_energy_in_elastic_stacks :: proc(t:^testing.T) {
    // 1. Inelastic scene skips restitution pass completely.
    inelastic:World
    testing.expect(t,test_world(&inelastic))
    defer world_destroy(&inelastic)
    test_ground(&inelastic)
    test_body(&inelastic,Box{{0.5,0.5,0.5}},{0,0.5,0})
    world_step(&inelastic,1.0/60)
    testing.expect_value(t,inelastic.step.any_restitution,i32(0))

    // 2. Elastic stack: total mechanical energy must not grow above initial energy across bounces,
    //    and 1 worker vs 4 workers must match bit-for-bit.
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    a,b:World
    testing.expect(t,test_world_threaded(&a,nil,64,512,8))
    testing.expect(t,test_world_threaded(&b,&pool,64,512,8))
    defer world_destroy(&a)
    defer world_destroy(&b)
    COUNT :: 4
    balls:[2][COUNT]Body_Handle
    for w,k in ([2]^World{&a,&b}) {
        w.desc.sleep_disabled=true
        test_body(w,Box{{20,1,20}},{0,-1,0},.Static,0,1)
        for i in 0..<COUNT {
            balls[k][i]=test_body(w,Sphere{0.5},{0,3.5+f32(i)*1.05,0},.Dynamic,0,1)
        }
    }
    energy :: proc(w:^World,hs:[]Body_Handle) -> f64 {
        total:f64
        for h in hs {
            m:=f64(body_mass(w,h))
            v:=body_linear_velocity(w,h)
            y:=f64(body_position(w,h).y)
            total+=0.5*m*f64(dot(v,v))+m*9.81*y
        }
        return total
    }
    e0:=energy(&a,balls[0][:])
    saw_bounce:=false
    for step in 0..<180 {
        world_step(&a,1.0/60)
        world_step(&b,1.0/60)
        if a.step.any_restitution!=0 {saw_bounce=true}
        if world_hash(&a)!=world_hash(&b) {
            testing.expectf(t,false,"elastic stack diverged across workers at step %v",step)
            return
        }
        e:=energy(&a,balls[0][:])
        testing.expectf(t,e<=e0*1.01,"step %v gained energy: %v > %v",step,e,e0)
    }
    testing.expect(t,saw_bounce)
}
