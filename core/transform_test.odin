package core

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:std/jobs"
import mm "mirai:std/math"

@(test)
a_jump_carries_where_an_entity_and_what_hangs_from_it_were :: proc(t:^testing.T) {
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    body,hand,bystander:=create(&f.entities),create(&f.entities),create(&f.entities)
    held:=TRANSFORM_IDENTITY
    held.position={0,1,0}
    add(&f.locals,body,TRANSFORM_IDENTITY)
    add(&f.locals,hand,held)
    add(&f.parents,hand,Parent{entity=body})
    add(&f.locals,bystander,TRANSFORM_IDENTITY)
    test_world_settle(&f)
    near :: proc(a,b:[3]f32) -> bool {return linalg.length(a-b)<1e-4}

    fixture_propagate(&f,.Fixed)
    edit(&f.locals,body).position={1,0,0}
    edit(&f.locals,bystander).position={0,0,3}
    fixture_propagate(&f,.Fixed)
    carried,_:=get(&f.worlds,hand)
    testing.expect(t,near(carried.previous.position,{0,1,0}) && near(carried.position,{1,1,0}))

    // The body is put a quarter turn away and ten metres off: its hand was, for whoever draws between the ticks, where that takes where it was.
    by:=mm.Transform{{10,0,0},mm.quat_axis_angle({0,1,0},math.PI/2),{1,1,1}}
    there:=mm.transform_compose(by,mm.Transform{{1,0,0},1,{1,1,1}})
    placed:=edit(&f.locals,body)
    placed.position,placed.rotation=there.position,there.rotation
    jump(&f.jumps,body,by)
    fixture_propagate(&f,.Fixed)
    carried,_=get(&f.worlds,hand)
    testing.expect(t,near(carried.position,mm.transform_point(by,{1,1,0})))
    testing.expect(t,near(carried.previous.position,carried.position),"the hand was drawn between the two places")
    moved,_:=get(&f.worlds,body)
    testing.expect(t,near(moved.previous.position,moved.position))
    // Nothing else jumps, and a jump lasts its tick.
    other,_:=get(&f.worlds,bystander)
    testing.expect(t,near(other.previous.position,{0,0,3}) && near(other.position,{0,0,3}))
    testing.expect_value(t,len(f.jumps.queue.items),0)
    edit(&f.locals,body).position+={0,0,1}
    fixture_propagate(&f,.Fixed)
    moved,_=get(&f.worlds,body)
    testing.expect(t,near(moved.position-moved.previous.position,{0,0,1}))
}

@(private)
@(test_world)
Hierarchy_Fixture :: struct {
    using world:Test_World,
    disabled:Table(Disabled),
    locals:Table(Transform),
    parents:Table(Parent),
    worlds:Table(World_Transform),
    hierarchy:Hierarchy,
    propagation:Propagation,
    jumps:Jumps,
}

@(private)
fixture_propagate :: proc(f:^Hierarchy_Fixture,phase:Phase) {
    transforms_propagate(read(&f.locals),ref(&f.hierarchy),&f.worlds,&f.propagation,&f.jumps,Frame_Time{phase=phase})
    test_world_settle(f)
}

@(test)
react_reads_simulated_subtrees_and_end_keeps_the_tick_start :: proc(t:^testing.T) {
    allocation:=Copy_Allocation{owner=context.allocator,remaining=max(int)}
    context.allocator={copy_allocator,&allocation}
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    body,hand,still:=create(&f.entities),create(&f.entities),create(&f.entities)
    for e in ([]Entity{body,hand,still}) {add(&f.locals,e,TRANSFORM_IDENTITY)}
    add(&f.parents,hand,Parent{entity=body})
    test_world_settle(&f)
    fixture_propagate(&f,.Late)
    unchanged:=stamp(&f.worlds,row_of(&f.worlds,still))
    for tick in 0..<8 {
        before:=allocation.requests
        edit(&f.locals,body).position.x+=1
        test_world_settle(&f)
        transforms_after_simulate(read(&f.locals),ref(&f.hierarchy),&f.worlds,&f.propagation)
        test_world_settle(&f)
        carried,found:=get(&f.worlds,hand)
        testing.expect(t,found && carried.position==[3]f32{f32(tick+1),f32(tick),0})
        testing.expect_value(t,carried.previous.position,[3]f32{f32(tick),f32(tick),0})

        edit(&f.locals,hand).position.y+=1
        test_world_settle(&f)
        fixture_propagate(&f,.Fixed)
        final,_:=get(&f.worlds,hand)
        testing.expect_value(t,final.position,carried.position+[3]f32{0,1,0})
        testing.expect_value(t,final.previous,carried.previous)
        testing.expect_value(t,stamp(&f.worlds,row_of(&f.worlds,still)),unchanged)
        if tick>=2 {testing.expect_value(t,allocation.requests,before)}
    }
}

// The first pass with more rows than any before makes room for them: what moved the tick before
// still stops. What the list held before it grew is overwritten, as whoever takes it next does.
@(test)
what_moved_stops_in_the_tick_whose_rows_need_more_room :: proc(t:^testing.T) {
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    defer f.propagation.moving,f.propagation.spare=nil,nil
    scribble:=runtime.Allocator{proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        if mode==.Free {return nil,nil}
        if mode!=.Resize && mode!=.Resize_Non_Zeroed {return mem.alloc_bytes(size,alignment,context.temp_allocator,loc)}
        grown,error:=mem.alloc_bytes(size,alignment,context.temp_allocator,loc)
        if error!=nil {return nil,error}
        old:=([^]byte)(old_memory)[:old_size]
        copy(grown,old)
        slice.fill(old,0xff)
        return grown,nil
    },nil}
    f.propagation.moving,f.propagation.spare=make([dynamic]Entity,scribble),make([dynamic]Entity,scribble)
    body:=create(&f.entities)
    add(&f.locals,body,TRANSFORM_IDENTITY)
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    edit(&f.locals,body).position={1,0,0}
    fixture_propagate(&f,.Fixed)
    moving,_:=get(&f.worlds,body)
    testing.expect(t,moving.previous.position=={} && moving.position==[3]f32{1,0,0})
    for _ in 0..<64 {add(&f.locals,create(&f.entities),TRANSFORM_IDENTITY)}
    test_world_settle(&f)
    room:=cap(f.propagation.moving)
    fixture_propagate(&f,.Fixed)
    stopped,_:=get(&f.worlds,body)
    testing.expect(t,room<65 && stopped.previous==stopped.transform)
}

@(test)
propagating_writes_only_the_world_transforms_that_change :: proc(t:^testing.T) {
    for initial in ([]struct{body_x,hand_y,other_x:f32}{{0,0,0},{1,1,5}}) {
        f:Hierarchy_Fixture
        if !test_world_init(t,&f) {return}
        defer test_world_destroy(&f)
        body,hand,bystander:=create(&f.entities),create(&f.entities),create(&f.entities)
        add(&f.locals,body,Transform{{initial.body_x,0,0},1,{1,1,1}})
        add(&f.locals,hand,Transform{{0,initial.hand_y,0},1,{1,1,1}})
        add(&f.locals,bystander,Transform{{initial.other_x,0,0},1,{1,1,1}})
        add(&f.parents,hand,Parent{entity=body})
        test_world_settle(&f)
        before,found:=world_of(&f.locals,&f.parents,hand)
        testing.expect(t,found && before==mm.Transform{{initial.body_x,initial.hand_y,0},1,{1,1,1}})
        fixture_propagate(&f,.Fixed)
        child,_:=get(&f.worlds,hand)
        testing.expect_value(t,child.position,before.position)
        seen:=version(&f.worlds)
        fixture_propagate(&f,.Fixed)
        testing.expect_value(t,version(&f.worlds),seen)

        // An unchanged edit leaves the whole branch untouched.
        _=edit(&f.locals,body)
        fixture_propagate(&f,.Fixed)
        fixture_propagate(&f,.Late)
        testing.expect_value(t,version(&f.worlds),seen)
        edit(&f.locals,body).position.x+=1
        fixture_propagate(&f,.Late)
        for e in ([]Entity{body,hand}) {testing.expect(t,stamp(&f.worlds,row_of(&f.worlds,e))>seen)}
        testing.expect(t,stamp(&f.worlds,row_of(&f.worlds,bystander))<=seen)
        child,_=get(&f.worlds,hand)
        testing.expect_value(t,child.previous.position,before.position)
        testing.expect_value(t,child.position,before.position+[3]f32{1,0,0})

        copied:Hierarchy_Fixture
        if !test_world_init(t,&copied) {return}
        defer test_world_destroy(&copied)
        if !testing.expect(t,test_world_copy(&copied,&f)) {return}
        testing.expect(t,len(f.propagation.worlds)>0 && len(copied.propagation.worlds)==0)
        fixture_propagate(&copied,.Late)
        world,ok:=view(&copied.worlds,hand)
        testing.expect(t,ok && world.transform.position==child.position)

        // The next tick stops what moved. Reparenting recomputes the new branch.
        fixture_propagate(&f,.Fixed)
        for c in ([]struct{entity:Entity,at:[3]f32}{
            {hand,child.position},{body,{initial.body_x+1,0,0}},
        }) {
            stopped,ok:=get(&f.worlds,c.entity)
            testing.expect(t,ok && stopped.position==c.at && stopped.previous.position==c.at)
        }
        seen=version(&f.worlds)
        fixture_propagate(&f,.Fixed)
        testing.expect_value(t,version(&f.worlds),seen)
        add(&f.parents,bystander,Parent{hand,0})
        test_world_settle(&f)
        fixture_propagate(&f,.Fixed)
        other,_:=get(&f.worlds,bystander)
        testing.expect_value(t,other.position,child.position+[3]f32{initial.other_x,0,0})
    }
}

// A rollback brings back the World_Transform of the tick it goes to: what last
// moved in that tick stops in the tick that runs again, as it did the first
// time, though the propagation saw a later tick.
@(test)
a_restored_world_stops_what_last_moved_in_its_tick :: proc(t:^testing.T) {
    worlds:[3]Hierarchy_Fixture
    f,kept,stage:=&worlds[0],&worlds[1],&worlds[2]
    info:=test_worlds(t,[]^Hierarchy_Fixture{f,kept,stage})
    if info==nil {return}
    mover,parent,child:=create(&f.entities),create(&f.entities),create(&f.entities)
    for e in ([]Entity{mover,parent,child}) {add(&f.locals,e,TRANSFORM_IDENTITY)}
    add(&f.parents,child,Parent{entity=parent})
    test_world_settle(f)
    fixture_propagate(f,.Fixed)
    fixture_propagate(f,.Fixed)
    marks:=make([]Copy_Mark,copy_marks_count(info),context.temp_allocator)
    testing.expect(t,world_copy_changed(info,kept,f,marks))
    // The tick the rollback goes back to: they move, and what hangs from parent with it.
    edit(&f.locals,mover).position={1,0,0}
    edit(&f.locals,parent).position={0,2,0}
    fixture_propagate(f,.Fixed)
    fixture_propagate(f,.Late)
    for e in ([]Entity{mover,child}) {
        moved,_:=get(&f.worlds,e)
        testing.expect(t,moved.previous!=moved.transform)
    }
    testing.expect(t,world_copy_changed(info,kept,f,marks))
    fixture_propagate(f,.Fixed)
    restored,mixed:=world_restore(info,f,kept,stage,marks)
    testing.expect(t,restored)
    if mixed {test_world_clear(stage)}
    test_world_settle(f)
    for phase in ([]Phase{.Late,.Fixed,.Late,.Fixed}) {fixture_propagate(f,phase)}
    for e in ([]Entity{mover,child}) {
        again,_:=get(&f.worlds,e)
        testing.expect_value(t,again.previous,again.transform)
    }
}

// Moves every block it resizes and writes over what it lets go, for a slice of a freed block to show.
@(private="file")
scribbling_allocator :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    owner:=(^runtime.Allocator)(data)
    #partial switch mode {
    case .Resize,.Resize_Non_Zeroed:
        if old_memory==nil || size==0 {break}
        made,error:=owner.procedure(owner.data,.Alloc,size,alignment,nil,0,loc)
        if error!=nil {return nil,error}
        copy(made,mem.byte_slice(old_memory,old_size))
        mem.set(old_memory,0xdd,old_size)
        _,error=owner.procedure(owner.data,.Free,0,0,old_memory,old_size,loc)
        return made,error
    }
    return owner.procedure(owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// A body stops in the tick in which more entities join than the lists of the propagation have room for.
@(test)
what_stops_in_a_tick_that_grows_the_world_is_drawn_where_it_is :: proc(t:^testing.T) {
    owner:=context.allocator
    context.allocator={scribbling_allocator,&owner}
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    body:=create(&f.entities)
    add(&f.locals,body,TRANSFORM_IDENTITY)
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    edit(&f.locals,body).position.x=1
    fixture_propagate(&f,.Fixed)
    moving,_:=get(&f.worlds,body)
    testing.expect(t,moving.position.x==1 && moving.previous.position.x==0)
    for _ in 0..<1000 {add(&f.locals,create(&f.entities),TRANSFORM_IDENTITY)}
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    still,_:=get(&f.worlds,body)
    testing.expect_value(t,still.previous,still.transform)
}

@(test)
a_chain_of_parents_that_goes_round_ends_and_a_deep_one_composes_whole :: proc(t:^testing.T) {
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    // a and b are each other's parent, c hangs from a, and the tree under root goes 200 deep.
    a,b,c,root,other:=create(&f.entities),create(&f.entities),create(&f.entities),create(&f.entities),create(&f.entities)
    step:=TRANSFORM_IDENTITY
    step.position={1,0,0}
    for e in ([]Entity{a,b,c,root,other}) {add(&f.locals,e,step)}
    add(&f.parents,a,Parent{entity=b});add(&f.parents,b,Parent{entity=a});add(&f.parents,c,Parent{entity=a})
    deepest:=root
    middle:Entity
    for depth in 1..=200 {
        child:=create(&f.entities)
        add(&f.locals,child,step)
        add(&f.parents,child,Parent{entity=deepest})
        if depth==149 {middle=child}
        deepest=child
    }
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    edit(&f.locals,a).position={2,0,0}
    fixture_propagate(&f,.Late)

    for c in ([]struct{entity:Entity,depth:int}{{middle,149},{deepest,200}}) {
        world,placed:=world_of(&f.locals,&f.parents,c.entity)
        testing.expect(t,placed && abs(world.position.x-f32(c.depth+1))<1e-3)
        testing.expect_value(t,depth_of(&f.parents,c.entity),c.depth)
        propagated,_:=get(&f.worlds,c.entity)
        testing.expect(t,abs(propagated.position.x-f32(c.depth+1))<1e-3)
    }
    _,placed:=world_of(&f.locals,&f.parents,c)
    testing.expect(t,placed)

    // The Parent of b closed the cycle, so b is the root of the tree above a.
    destroy(&f.entities,a)
    test_world_settle(&f)
    testing.expect(t,!alive(&f.entities,a) && !alive(&f.entities,c) && alive(&f.entities,b))
    testing.expect(t,alive(&f.entities,root) && alive(&f.entities,other))
    destroy(&f.entities,root)
    test_world_settle(&f)
    testing.expect(t,!alive(&f.entities,deepest) && alive(&f.entities,other))
}

// On random hierarchies, a pass that computes only what changed leaves every
// world as a pass that computes all of them: after entities move, gain and
// lose a Transform, change parent, are made and destroyed, in ticks and in
// frames. A reader that fell behind the links that moved reads the tree whole.
@(test)
propagating_what_changed_equals_propagating_all_on_random_hierarchies :: proc(t:^testing.T) {
    pass :: proc(w:^Hierarchy_Fixture,tick,whole:bool) {
        test_world_settle(w)
        // The pass of the other World has seen nothing: it computes every row.
        if whole {w.propagation.seen_locals.gone=max(u64)}
        fixture_propagate(w,tick?.Fixed:.Late)
    }
    for seed in u64(1)..=6 {
        a,b:Hierarchy_Fixture
        if !test_world_init(t,&a) {return}
        defer test_world_destroy(&a)
        if !test_world_init(t,&b) {return}
        defer test_world_destroy(&b)
        rng:=mm.rng_make(seed,1)
        live:[dynamic]Entity;defer delete(live)
        for step in 0..<400 {
            // The same change in both Worlds: their entities are made alike, so they are the same handles.
            pick:=int(mm.rng_u32(&rng)%10)
            e:=len(live)>0?live[int(mm.rng_u32(&rng))%len(live)]:NONE
            local:=Transform{{(f32(mm.rng_u32(&rng)%1024)/1024)*4-2,(f32(mm.rng_u32(&rng)%1024)/1024)*4-2,(f32(mm.rng_u32(&rng)%1024)/1024)},mm.quat_axis_angle({0,1,0},(f32(mm.rng_u32(&rng)%1024)/1024)*6),{1,1,1}}
            for w in ([2]^Hierarchy_Fixture{&a,&b}) {
                switch {
                case pick<3 || e==NONE:
                    made:=create(&w.entities)
                    if w==&a {append(&live,made)}
                    if pick!=1 {add(&w.locals,made,local)}
                    if e!=NONE {add(&w.parents,made,Parent{e,i32(step)})}
                case pick<6:
                    if row:=edit(&w.locals,e);row!=nil {row^=local}
                case pick==6:
                    other:=live[(int(entity_index(e))*7+step)%len(live)]
                    add(&w.parents,e,Parent{other,i32(step%3)}) // also under itself or its own child: left a root
                case pick==7:
                    if has(&w.locals,e) {remove(&w.locals,e)} else {add(&w.locals,e,local)}
                case pick==8:
                    remove(&w.parents,e)
                case:
                    destroy(&w.entities,e)
                }
            }
            if pick==9 && e!=NONE {
                for at,k in live {if at==e {unordered_remove(&live,k);break}}
            }
            if step%3!=0 {continue}
            tick:=step%2==0
            pass(&a,tick,false);pass(&b,tick,true)
            if !testing.expect_value(t,count(&a.worlds),count(&b.worlds)) {return}
            for row in 0..<count(&a.worlds) {
                entity:=entity_at(&a.worlds,row)
                other,found:=get(&b.worlds,entity)
                if !testing.expectf(t,found && other==at(&a.worlds,row),"seed %d step %d: entity %v is %v, and all of them computed leaves it %v",seed,step,entity,at(&a.worlds,row),other) {return}
            }
        }
        // A reader that reads after every settle is told each link, however many moved before;
        // one that read none of more than the log holds is told to read the tree whole.
        seen,behind:u64
        _,_=log_since(a.hierarchy.moved,&seen)
        _,_=log_since(a.hierarchy.moved,&behind)
        homes:=[2]Entity{create(&a.entities),create(&a.entities)}
        child:=create(&a.entities)
        for k in 0..<3*HIERARCHY_MOVED {
            add(&a.parents,child,Parent{homes[k%2],0})
            table_settle(&a.parents,&a.entities)
            hierarchy_settle(&a.hierarchy,&a.parents,&a.entities)
            moved,whole:=log_since(a.hierarchy.moved,&seen)
            if !testing.expect(t,!whole && len(moved)==1 && moved[0]==child) {break}
        }
        _,whole:=log_since(a.hierarchy.moved,&behind)
        testing.expect(t,whole)
    }
}

// A sparse pass sees attachments in creation order. Restoring a structural
// tick can make the next pass walk the whole hierarchy instead.
@(test)
a_replayed_tick_adds_world_transforms_in_the_same_order :: proc(t:^testing.T) {
    f,stage:Hierarchy_Fixture
    info:=test_worlds(t,[]^Hierarchy_Fixture{&f,&stage})
    if info==nil {return}
    a,b:=create(&f.entities),create(&f.entities)
    for e in ([]Entity{a,b}) {add(&f.locals,e,TRANSFORM_IDENTITY)}
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    fixture_propagate(&f,.Late)
    ref:=test_world_ref(&f)
    history:Prediction_History
    if !testing.expect(t,prediction_init(&history,info,1)) {return}
    defer prediction_destroy(&history)
    if !testing.expect(t,prediction_save(&history,0,ref)) {return}
    trace:=make([]u64,copy_marks_count(info)+1)
    defer delete(trace)
    for replay in ([2]bool{false,true}) {
        if replay && !testing.expect(t,prediction_restore(&history,0,ref,&stage)) {return}
        revisions_moved(f.storage_revisions[:])
        for parent in ([]Entity{b,a,b,b,a}) {
            child:=create(&f.entities)
            add(&f.locals,child,TRANSFORM_IDENTITY)
            add(&f.parents,child,Parent{entity=parent})
        }
        test_world_settle(&f)
        fixture_propagate(&f,.Fixed)
        _,first:=world_state_hash_trace(&f,info,trace)
        if replay {testing.expect_value(t,first,"")}
    }
}

@(test)
a_jump_that_only_changes_the_previous_pose_lasts_one_tick :: proc(t:^testing.T) {
    f:Hierarchy_Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    e:=create(&f.entities)
    add(&f.locals,e,TRANSFORM_IDENTITY)
    test_world_settle(&f)
    fixture_propagate(&f,.Fixed)
    fixture_propagate(&f,.Fixed)
    jump(&f.jumps,e,{{1,0,0},1,{1,1,1}})
    fixture_propagate(&f,.Fixed)
    testing.expect_value(t,at(&f.worlds,0).previous.position.x,f32(1))
    fixture_propagate(&f,.Fixed)
    testing.expect_value(t,at(&f.worlds,0).previous,at(&f.worlds,0).transform)
}

@(test)
parallel_transform_levels_match_serial_and_replay_bit_for_bit :: proc(t:^testing.T) {
    serial,parallel:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&serial,{})) {return}
    defer jobs.system_destroy(&serial)
    if !testing.expect(t,jobs.system_init(&parallel,{threads=3})) {return}
    defer jobs.system_destroy(&parallel)
    allocation:=Copy_Allocation{owner=context.allocator,remaining=max(int)}
    context.allocator={copy_allocator,&allocation}
    a,b,stage:Hierarchy_Fixture
    info:=test_worlds(t,[]^Hierarchy_Fixture{&b,&a,&stage})
    if info==nil {return}
    systems:=[2]^jobs.Job_System{&serial,&parallel}
    pair:=[2]^Hierarchy_Fixture{&a,&b}
    for w in pair {
        root:=create(&w.entities)
        add(&w.locals,root,TRANSFORM_IDENTITY)
        for i in 0..<2048 {
            parent:=root
            for k in 0..<3 {
                e:=create(&w.entities)
                pose:=Transform{{f32(i),f32(k),-0.5},mm.quat_axis_angle({0,1,0},0.31),{1,2,0.8}}
                add(&w.locals,e,pose)
                add(&w.parents,e,Parent{parent,i32(i)})
                parent=e
            }
        }
        test_world_settle(w)
    }
    history:Prediction_History
    if !testing.expect(t,prediction_init(&history,info,1)) {return}
    defer prediction_destroy(&history)
    tick :: proc(w:^Hierarchy_Fixture,js:^jobs.Job_System) {
        edit_dirty_at(&w.locals,0).position.z+=0.25
        for i:=3;i<count(&w.locals);i+=3 {edit_dirty_at(&w.locals,i).position.x+=0.5}
        transforms_after_simulate(read(&w.locals),ref(&w.hierarchy),&w.worlds,&w.propagation,js)
        test_world_settle(w)
        transforms_propagate(read(&w.locals),ref(&w.hierarchy),&w.worlds,
                             &w.propagation,&w.jumps,{phase=.Fixed},js)
        test_world_settle(w)
    }
    compare :: proc(t:^testing.T,a,b:^Hierarchy_Fixture,stamps:bool) -> bool {
        testing.expect_value(t,count(&a.worlds),6145) or_return
        testing.expect_value(t,count(&a.worlds),count(&b.worlds)) or_return
        for row in 0..<count(&a.worlds) {
            x,y:=at(&a.worlds,row),at(&b.worlds,row)
            e:=entity_at(&a.worlds,row)
            expected,found:=world_of(&a.locals,&a.parents,e)
            if !found || e!=entity_at(&b.worlds,row) ||
               (stamps && stamp(&a.worlds,row)!=stamp(&b.worlds,row)) ||
               transmute([20]u32)x!=transmute([20]u32)y ||
               transmute([16]u32)mm.transform_matrix(expected)!=
               transmute([16]u32)mm.transform_matrix(y.transform) {
                return testing.expectf(t,false,"world row %d differs",row)
            }
        }
        return true
    }
    for pass in 0..<6 {
        if pass==5 && !testing.expect(t,prediction_save(&history,0,test_world_ref(&b))) {return}
        before:=allocation.requests
        for w,i in pair {tick(w,systems[i])}
        if pass>=3 {testing.expect_value(t,allocation.requests,before)}
        if !compare(t,&a,&b,true) {return}
    }
    testing.expect(t,jobs.system_stats(&parallel).executed>0)
    if !testing.expect(t,prediction_restore(&history,0,test_world_ref(&b),&stage)) {return}
    test_world_settle(&b)
    tick(&b,&parallel)
    compare(t,&a,&b,false)
}

@(test)
parking_keeps_transform_change_cursors_with_their_timeline :: proc(t:^testing.T) {
    live,replay:Hierarchy_Fixture
    info:=test_worlds(t,[]^Hierarchy_Fixture{&live,&replay})
    if info==nil {return}
    for w,i in ([]^Hierarchy_Fixture{&live,&replay}) {
        e:=create(&w.entities)
        add(&w.locals,e,TRANSFORM_IDENTITY)
        test_world_settle(w)
        fixture_propagate(w,.Fixed)
        fixture_propagate(w,.Fixed)
        edit(&w.locals,e).position.x=f32(i+1)
        test_world_settle(w)
    }
    // The same version in the two worlds describes different edits.
    for x in ([]f32{2,1}) {
        prediction_park(info,&live,&replay)
        testing.expect(t,live.propagation.seen_locals.version<version(&live.locals))
        fixture_propagate(&live,.Fixed)
        testing.expect_value(t,at(&live.worlds,0).position.x,x)
    }
}
