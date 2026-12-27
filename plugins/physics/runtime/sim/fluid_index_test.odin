package mirai_physics

import "core:mem"
import "core:testing"
import cmath "core:math"
import "mirai:std/base"
import math "mirai:std/math"

// A number from `low` to `high`, the next of a sequence that is the same everywhere.
@(private="file")
draw :: proc(state:^u64,low,high:f32) -> f32 {
    state^+=1
    return low+(high-low)*f32(base.hash_u64(state^)>>40)/f32(1<<24)
}

// The seas, lakes, tanks, rivers and dry volumes of a crowded place: more than the first eight that a body or a
// column keeps meet in the middle of it.
@(private="file")
fluid_any :: proc(state:^u64,origin:Vec3,points:^[4]Path_Point) -> (desc:Fluid_Desc,loop:[]Path_Point) {
    waves:Fluid_Waves
    waves.waves[0]={direction={0.8,0.6},length=14,amplitude=0.3,speed=4.6,phase=0.4}
    waves.waves[1]={direction={-0.3,1},length=4,amplitude=0.08,speed=2.5,phase=2}
    waves.count,waves.steepness=2,0.7
    kind:=int(draw(state,0,16))
    at:=origin+{draw(state,-10,10),draw(state,-3,3),draw(state,-10,10)}
    half:=Vec3{draw(state,1,7),draw(state,1,4),draw(state,1,7)}
    desc={position=at,density=draw(state,500,1500),priority=i32(draw(state,0,4)),current={draw(state,-1,1),0,draw(state,-1,1)}}
    switch kind {
    case 0:
        desc.shape,desc.waves=.Plane,waves
    case 1..=8:
        desc.shape,desc.depth=.Prism,2*half.y
        if kind>3 {desc.density=0} else if kind>1 {desc.waves=waves}
        points^=box_loop(at,half,draw(state,0,3))
        loop=points[:]
    case 9..=13:
        desc.shape,desc.radius,desc.half,desc.depth=.Round,half.x,half.y,20
        desc.axis=normalize(Vec3{draw(state,-1,1),1,draw(state,-1,1)})
        desc.caps=kind&1==0
        if kind>10 {desc.density=0}
    case:
        desc.shape,desc.current.z=.Path,0
        for &p,i in points {
            p={position=at+{f32(i)*6-9,-0.3*f32(i),draw(state,-3,3)},width=draw(state,2,6),height=draw(state,1,3),speed=1}
        }
        loop=points[:]
    }
    return
}

// What a pass over every slot, in order, finds: the rules of fluid_find, fluid_column and wet_find.
@(private="file")
find_by_pass :: proc(w:^World,p:Vec3,among:[]i32) -> (found:i32,found_spot:Fluid_Spot) {
    found=-1
    found_rank:=3
    found_distance:f32
    for i in among {
        f:=&w.fluids[i]
        if f.generation&1==0 || f.density<=0 {continue}
        spot:=fluid_spot(w,i,p)
        if !spot.inside {continue}
        rank,distance:=0,f32(0)
        if p.y>spot.top {rank,distance=1,p.y-spot.top} else if p.y<spot.bottom {rank,distance=2,spot.bottom-p.y}
        if rank>found_rank || rank==found_rank && (distance>found_distance || distance==found_distance && f.priority<=w.fluids[found].priority) {continue}
        found,found_rank,found_distance,found_spot=i,rank,distance,spot
    }
    return
}

@(private="file")
column_by_pass :: proc(w:^World,fluid:i32,spot:Fluid_Spot,p:Vec3) -> (out:[FLUID_COLUMN_DRY+1]Fluid_Interval,count,met:int) {
    holes:[FLUID_COLUMN_DRY]Fluid_Interval
    held:=0
    for &d,i in w.fluids[:w.fluid_high] {
        if d.generation&1==0 || d.density>0 || d.priority<=w.fluids[fluid].priority {continue}
        air:=fluid_spot(w,i32(i),p)
        if !air.inside || air.top<=spot.bottom || air.bottom>=spot.top {continue}
        met+=1
        if held==FLUID_COLUMN_DRY {continue}
        at:=held
        for ;at>0 && holes[at-1].bottom>air.bottom;at-=1 {holes[at]=holes[at-1]}
        holes[at]={air.bottom,air.top}
        held+=1
    }
    if !(spot.top>spot.bottom) {return}
    from:=spot.bottom
    for hole in holes[:held] {
        if hole.bottom>from {out[count]={from,hole.bottom};count+=1}
        from=max(from,hole.top)
    }
    if spot.top>from {out[count]={from,spot.top};count+=1}
    return
}

@(private="file")
wet_by_pass :: proc(w:^World,body:^Body,reach:Vec3) -> (wet:Wet,met:int) {
    wet.character=-1
    shapes:=w.shapes[body.shape_list].aabb
    box:=math.aabb_merge(shapes,{shapes.min+reach,shapes.max+reach})
    near:[WET_NEAR]i32
    count:=0
    for &f,i in w.fluids[:w.fluid_high] {
        if f.generation&1==0 || f.density<=0 || !math.aabb_overlaps(f.bounds,box) {continue}
        met+=1
        if count<WET_NEAR {near[count]=i32(i);count+=1}
    }
    c,lo,hi:=body.center,shapes.min,shapes.max
    for probe in ([6]Vec3{c,{c.x,lo.y,c.z},lo,{hi.x,lo.y,lo.z},{lo.x,lo.y,hi.z},{hi.x,lo.y,hi.z}}) {
        fluid,_:=find_by_pass(w,probe,near[:count])
        if fluid<0 || wet.water_count>0 && wet.waters[0].fluid==fluid || int(wet.water_count)==len(wet.waters) {continue}
        spot:=fluid_spot(w,fluid,c)
        over:=w.fluids[fluid].shape==.Round?w.fluids[fluid].bounds.max.y:spot.top
        wet.waters[wet.water_count]={fluid=fluid,segment=spot.segment,surface={spot.normal,dot(spot.normal,Vec3{c.x,over,c.z})},height=spot.top,current=spot.current,density=w.fluids[fluid].density}
        wet.water_count+=1
    }
    if wet.water_count==0 {return}
    wet.current=wet.waters[0].current
    priority:=max(i32)
    for water in wet.waters[:wet.water_count] {priority=min(priority,w.fluids[water.fluid].priority)}
    for &d,i in w.fluids[:w.fluid_high] {
        if d.generation&1==0 || d.density>0 || d.priority<=priority || wet.dry_count==WET_DRY || !math.aabb_overlaps(d.bounds,box) {continue}
        wet.dry[wet.dry_count]=i32(i)
        wet.dry_count+=1
    }
    return
}

// Whatever order the fluids were made, moved and removed in, and in a world put back from a copy, near the
// centre of the world and far from it, what the index gives of a place and of a body is bit for bit what a pass
// over every slot gives, with the terms of the waves shared by the queries or not.
@(test)
the_index_of_the_fluids_finds_what_a_pass_over_all_of_them_finds :: proc(t:^testing.T) {
    FLUIDS :: 160
    most_column,most_near,found_count,wet_count:=0,0,0,0
    for origin,round in ([3]Vec3{{},{-130,0,120},{6000,0,-9000}}) {
        w,other,kept:World
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.fluid_capacity=16,16,64,FLUIDS
        if !testing.expect(t,world_init(&w,desc) && world_init(&other,desc)) {return}
        defer world_destroy(&w)
        defer world_destroy(&other)
        defer world_destroy(&kept)
        state:=u64(1000*round)
        handles:[FLUIDS]Fluid_Handle
        points:[4]Path_Point
        // The other world has fluids of its own, which the copy has to take out of its index.
        for _ in 0..<40 {
            d,loop:=fluid_any(&state,origin,&points)
            fluid_create(&other,d,loop)
        }
        body:=body_read_test(&w,solid(&w,Box{{0.6,0.5,0.7}},origin,500))
        for pass in 0..<6 {
            for &h in handles {
                roll:=draw(&state,0,1)
                d,loop:=fluid_any(&state,origin,&points)
                switch {
                case h=={}: if roll<0.6 {h=fluid_create(&w,d,loop);testing.expectf(t,h!={},"not made: %v %v",d.shape,loop)}
                case roll<0.3: fluid_destroy(&w,h);h={}
                case roll<0.6: testing.expect(t,fluid_set(&w,h,d,loop))
                }
            }
            w.time=f64(pass)*3.7
            testing.expect(t,test_keep(&kept,&w) && test_restore(&other,&kept))
            for world in ([3]^World{&w,&other,&kept}) {
                all:[FLUIDS]i32
                for &slot,i in all {slot=i32(i)}
                memo:Wave_Memo
                for i in 0..<200 {
                    p:=origin+{draw(&state,-20,20),draw(&state,-5,5),draw(&state,-20,20)}
                    want,want_spot:=find_by_pass(world,p,all[:world.fluid_high])
                    for shared in ([2]^Wave_Memo{nil,&memo}) {
                        got,got_spot:=fluid_find(world,p,memo=shared)
                        if !testing.expectf(t,got==want && got_spot==want_spot,"at %v: fluid %v %v, a pass finds %v %v",p,got,got_spot,want,want_spot) {return}
                    }
                    if want<0 {continue}
                    found_count+=1
                    column:[FLUID_COLUMN_DRY+1]Fluid_Interval
                    count:=fluid_column(world,want,want_spot,p,&column)
                    want_column,want_count,met:=column_by_pass(world,want,want_spot,p)
                    most_column=max(most_column,met)
                    if !testing.expectf(t,count==want_count && column==want_column,"the column at %v: %v, a pass gives %v",p,column[:count],want_column[:want_count]) {return}
                }
                if world!=&w {continue}
                for i in 0..<60 {
                    place:=origin+{draw(&state,-18,18),draw(&state,-4,4),draw(&state,-18,18)}
                    body.center,body.position=place,place
                    w.shapes[body.shape_list].aabb={place-{0.6,0.5,0.7},place+{0.6,0.5,0.7}}
                    reach:=Vec3{draw(&state,-1,1),draw(&state,-1,1),0}
                    got:Wet
                    wet_find(&w,body,reach,&got,&memo)
                    want,met:=wet_by_pass(&w,body,reach)
                    most_near=max(most_near,met)
                    wet_count+=int(want.water_count)
                    if !testing.expectf(t,got==want,"the waters of a body at %v: %v, a pass gives %v",place,got,want) {return}
                }
            }
        }
    }
    // The cases reach past what is kept of a column and of a body, and find something.
    testing.expectf(t,most_column>FLUID_COLUMN_DRY && most_near>WET_NEAR,"%d dry volumes in a column and %d fluids at a body at most",most_column,most_near)
    testing.expectf(t,found_count>1000 && wet_count>500,"%d places and %d waters found",found_count,wet_count)
}

@(private="file")
body_read_test :: proc(w:^World,h:Body_Handle) -> ^Body {
    body,_:=body_get(w,h)
    return body
}

// Bodies and swimmers across a sea, pools and dry rooms, some of which move, step the same with any number of
// workers and from a copy put back in a world that had other fluids; a step allocates nothing.
@(test)
a_crowd_of_fluids_repeats_with_any_workers_and_from_a_copy_without_allocating :: proc(t:^testing.T) {
    ROOMS :: 60
    scene :: proc(w:^World,pool:^Test_Pool) -> bool {
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.fluid_capacity,desc.character_capacity=256,256,2048,ROOMS+1,4
        if pool!=nil {desc.worker_count,desc.parallel_for,desc.parallel_user=pool.workers,test_pool_parallel_for,pool}
        return world_init(w,desc)
    }
    fill :: proc(w:^World) -> (rooms:[ROOMS]Fluid_Handle) {
        waves:Fluid_Waves
        waves.waves[0]={direction={1,0.3},length=20,amplitude=0.4,speed=5.6}
        waves.waves[1]={direction={-0.5,1},length=6,amplitude=0.1,speed=3}
        waves.count,waves.steepness=2,0.6
        fluid_create(w,{shape=.Plane,density=1025,waves=waves})
        // About x = 128 m, where the origin the waves are measured from changes.
        for &room,i in rooms {
            room=box_prism(w,{128+f32(i%8)*5-18,0,f32(i/8)*5-18},{2,3,2},i&1==1?0:1000,0.2*f32(i),i&1==1?2:1)
        }
        for i in 0..<200 {solid(w,Box{{0.4,0.3,0.5}},{128+f32(i%20)*2-20,0.4+f32(i%3),f32(i/20)*4-20},300+f32(i%5)*150)}
        for i in 0..<3 {
            ch:=character_create(w,CHARACTER_DESC_DEFAULT,{122+6*f32(i),-0.5,0.5})
            move:=character_move(w,ch)
            move.flags={.Airborne,.Float}
            move.float_height,move.air=0.25,{{0.5,0,0.3},800}
            character_set_move(w,ch,move)
        }
        return
    }
    run :: proc(w:^World,rooms:[ROOMS]Fluid_Handle,steps:int) {
        for step in 0..<steps {
            if step%7==0 {
                room:=rooms[(step*5)%ROOMS]
                desc,_:=fluid_desc(w,room)
                loop:[FLUID_PATH_POINTS]Path_Point
                count:=fluid_path(w,room,&loop)
                for &p in loop[:count] {p.position.x+=0.8}
                fluid_set(w,room,desc,loop[:count])
            }
            world_step(w,1.0/60)
        }
    }
    a,b,kept:World
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    if !testing.expect(t,scene(&a,nil) && scene(&b,&pool)) {return}
    defer world_destroy(&a)
    defer world_destroy(&b)
    defer world_destroy(&kept)
    rooms:=fill(&a)
    fill(&b)
    run(&a,rooms,60)
    run(&b,rooms,60)
    if !test_same(t,&a,&b,"4 workers and 1") {return}
    testing.expect(t,test_keep(&kept,&a))
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,a.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        backing:=a.allocator
        a.allocator=mem.tracking_allocator(&tracker)
        context.allocator=a.allocator
        run(&a,rooms,120)
        a.allocator=backing
    }
    testing.expect_value(t,tracker.total_allocation_count,0)
    first:=world_hash(&a)
    // b goes on, its rooms elsewhere, and comes back.
    run(&b,rooms,33)
    for w in ([2]^World{&a,&b}) {
        testing.expect(t,test_restore(w,&kept))
        run(w,rooms,120)
        testing.expect_value(t,world_hash(w),first)
    }
    swimmers:=0
    for &wet in a.step.wet[:a.step.awake_count] {if wet.character>=0 {swimmers+=1}}
    testing.expectf(t,swimmers>0,"no character is in a fluid")
    testing.expect(t,cmath.abs(world_time(&a)-3)<1e-3)
}
