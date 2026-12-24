package scene

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"

@(private)
@(test_world,shared="Interaction_Host")
Interaction_World :: struct {
    using world:Test_World,
    targets:core.Table(Interactable),
    actors:core.Table(Interactor),
    states:core.Table(Interaction_State),
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    queries:core.World_Queries,
    ground:core.Ground_Queries,
    seats:core.Table(input.Seat),
    seat_state:input.Seats,
    runtime:input.Seat_States,
    events:Interaction_Events,
    remotes:core.Table(core.Remote),
}

@(private)
Interaction_Host :: struct {first:Test_Spatial,second:Test_Other_Spatial}

@(storage,life="host",shared)
Test_Spatial :: struct {provider:Interaction_Provider}
TEST_SPATIAL_DEFAULT :: Test_Spatial{provider={query=proc(w:core.World_Read,_:core.Entity,_:[3]f32,
    visit:proc(user:rawptr,candidate:Interaction_Candidate),user:rawptr) {
    if items:=(^Interaction_Test)(w.data).candidates;len(items)>0 {visit(user,items[0])}
}}}

@(storage,life="host",shared)
Test_Other_Spatial :: struct {provider:Interaction_Provider}
TEST_OTHER_SPATIAL_DEFAULT :: Test_Other_Spatial{provider={query=proc(w:core.World_Read,_:core.Entity,_:[3]f32,
    visit:proc(user:rawptr,candidate:Interaction_Candidate),user:rawptr) {
    if items:=(^Interaction_Test)(w.data).candidates;len(items)>1 {visit(user,items[1])}
}}}

@(private="file") USE :: input.Action(3)
@(private="file") DT :: f32(0.25)

@(private="file")
Interaction_Test :: struct {
    w:Interaction_World,
    actor,seat:core.Entity,
    candidates:[]Interaction_Candidate,
    sight_end:[3]f32,
    probes:int,
    solid:core.Entity,
    hit:core.World_Hit,
    balls:[]Interaction_Ball, // what the probe meets instead of hit
    single:bool, // the library of the world gives no probe_all
}

@(private="file")
Interaction_Ball :: struct {
    entity:core.Entity,
    at:[3]f32,
    radius:f32,
    dug:bool, // a sweep passes it, as a shape cut where the sphere first touches it
}

// The balls a sphere of radius meets, nearest first, with the point of contact on each.
@(private="file")
interaction_balls_probe :: proc(balls:[]Interaction_Ball,origin,direction:[3]f32,length,radius:f32,hits:[]core.World_Hit) -> (count:int) {
    for ball in balls {
        if ball.dug && radius>0 {continue}
        reach:=ball.radius+radius
        to:=ball.at-origin
        along:=linalg.dot(to,direction)
        inside:=reach*reach-(linalg.dot(to,to)-along*along)
        if inside<0 {continue}
        distance:=along-math.sqrt(inside)
        if linalg.dot(to,to)<=reach*reach {distance=0}
        if distance<0 || distance>length {continue}
        point:=ball.at+linalg.normalize(origin+direction*distance-ball.at)*ball.radius
        hit:=core.World_Hit{entity=ball.entity,collider=ball.entity,point=point,distance=distance}
        at:=count
        if at==len(hits) {
            at-=1
            if distance>=hits[at].distance {continue}
        } else {count+=1}
        for ;at>0 && hits[at-1].distance>distance;at-=1 {hits[at]=hits[at-1]}
        hits[at]=hit
    }
    return
}

@(private="file")
interaction_test_init :: proc(t:^testing.T,f:^Interaction_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.actor=core.create(&f.w.entities)
    f.seat=core.create(&f.w.entities)
    core.add(&f.w.actors,f.actor,Interactor{action=USE})
    core.add(&f.w.seats,f.seat,input.Seat{body=f.actor})
    core.add(&f.w.worlds,f.actor,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&f.w)
    input.input_seat_index(core.ref(&f.w.entities),core.read(&f.w.seats),&f.w.seat_state,nil)
    return true
}

@(private="file")
interaction_target_add :: proc(f:^Interaction_Test,at:[3]f32,item:Interactable) -> core.Entity {
    e:=core.create(&f.w.entities)
    core.add(&f.w.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
    core.add(&f.w.targets,e,item)
    return e
}

// One tick with the use action of the seat as given.
@(private="file")
interaction_tick :: proc(f:^Interaction_Test,tick:u64,use:input.Action_State={}) {
    state:=input.seat_runtime_edit(&f.w.runtime,f.seat)
    state.actions.count=u32(USE)+1
    state.actions.states[USE]=use
    test_world_settle(&f.w)
    f.w.queries.ready=true
    f.probes=0
    core.hierarchy_settle(&f.w.hierarchy,core.read(&f.w.parents),&f.w.entities)
    test_world_info(&f.w).world_query_open=proc(w:core.World_Read) -> (core.World_Query,bool) {
        f:=cast(^Interaction_Test)w.data
        solid :: proc(user:rawptr,e:core.Entity) -> bool {return e==(cast(^Interaction_Test)user).solid}
        return {user=w.data,solid=solid,probe=proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (core.World_Hit,bool) {
            f:=cast(^Interaction_Test)user
            f.probes+=1
            f.sight_end=origin+direction*length
            if len(f.balls)>0 {
                hits:[1]core.World_Hit
                count:=interaction_balls_probe(f.balls,origin,direction,length,radius,hits[:])
                return hits[0],count>0
            }
            hit:=f.hit
            hit.point=origin+direction*hit.distance
            return hit,hit.collider!=core.NONE
        },probe_all=f.single?nil:proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32,hits:[]core.World_Hit) -> int {
            return interaction_balls_probe((cast(^Interaction_Test)user).balls,origin,direction,length,radius,hits)
        }},true
    }
    view:=Interaction_View{
        aims={core.ref(&f.w.seat_state),core.ref(&f.w.runtime),core.read(&f.w.worlds),nil},
        parents=core.read(&f.w.parents),
        world={data=f,info=test_world_info(&f.w),place=.World},
        queries=core.ref(&f.w.queries),
        remotes=core.read(&f.w.remotes),
    }
    interaction_step(core.read(&f.w.targets),core.read(&f.w.actors),&f.w.states,&f.w.events,view,{tick=tick,dt=DT,playing=true},nil)
    core.table_settle(&f.w.states,&f.w.entities)
}

@(test)
look_probes_once_and_follows_the_hit_to_its_interactable :: proc(t:^testing.T) {
    f:=new(Interaction_Test)
    defer free(f)
    if !interaction_test_init(t,f) {return}
    defer test_world_destroy(&f.w)
    item:=INTERACTABLE_DEFAULT
    item.mode=.Look
    door:=interaction_target_add(f,{8,0,0},item)
    frame:=core.create(&f.w.entities)
    f.solid=core.create(&f.w.entities)
    core.add(&f.w.parents,f.solid,core.Parent{entity=frame})
    core.add(&f.w.parents,frame,core.Parent{entity=door})
    item.reach,item.sight=4,false
    point:=interaction_target_add(f,{0,0,-0.5},item)
    f.hit={entity=f.solid,collider=f.solid,distance=1.5}
    interaction_tick(f,1)
    state,ok:=core.get(&f.w.states,f.actor)
    testing.expect(t,ok && state.target==door,"the surface is in reach even with a distant pivot")
    testing.expect_value(t,f.probes,1)
    testing.expect_value(t,f.sight_end,[3]f32{0,0,-4})
    core.edit(&f.w.worlds,door).position={0,0,-0.25}
    // The distant hit is out of reach. The door's own point still wins the cone.
    f.hit.distance=3
    interaction_tick(f,2)
    state,_=core.get(&f.w.states,f.actor)
    testing.expect_value(t,state.target,door)
    testing.expect_value(t,f.probes,2)
    f.hit={}
    core.edit(&f.w.worlds,door).position={0,0,-1}
    interaction_tick(f,3)
    state,_=core.get(&f.w.states,f.actor)
    testing.expect_value(t,state.target,point)
    testing.expect_value(t,f.probes,2)
}

@(test)
look_resolves_the_nearest_interactable_from_the_hit_shape :: proc(t:^testing.T) {
    Shape :: enum {Miss,Panel,Child,Wall}
    Case :: struct {shape:Shape,x:f32,enabled,sight,focused:bool}
    for c in ([]Case{
        {.Panel,1,true,true,true},
        {.Child,1,true,true,true},
        {.Child,1,false,true,false},
        {.Miss,1,true,true,false},
        {.Miss,0,true,true,true},
        {.Wall,0,true,true,false},
        {.Wall,0,true,false,true},
    }) {
        f:=new(Interaction_Test)
        defer free(f)
        if !interaction_test_init(t,f) {return}
        defer test_world_destroy(&f.w)
        item:=INTERACTABLE_DEFAULT
        item.mode,item.look_angle=.Look,1
        body:=core.create(&f.w.entities)
        if c.shape==.Panel || c.shape==.Child {core.add(&f.w.targets,body,item)}
        item.enabled,item.sight=c.enabled,c.sight
        panel:=interaction_target_add(f,{c.x,0,-1},item)
        core.add(&f.w.parents,panel,core.Parent{entity=body})
        shape:=core.create(&f.w.entities)
        switch c.shape {
        case .Miss:
        case .Panel: f.hit={entity=body,collider=panel,distance=0.9}
        case .Child,.Wall:
            core.add(&f.w.parents,shape,core.Parent{entity=c.shape==.Child?panel:body})
            f.hit={entity=body,collider=shape,distance=0.9}
        }
        interaction_tick(f,1)
        state,_:=core.get(&f.w.states,f.actor)
        want:=c.focused?panel:core.NONE
        testing.expectf(t,state.target==want,"%v: %v",c,state.target)
    }
}

@(test)
look_down_checks_the_back_of_the_body_only_from_a_camera_behind_it :: proc(t:^testing.T) {
    Case :: struct {view:input.Seat_View,point:[3]f32,hit:f32,focused:bool,probes:int}
    eyes:=input.Seat_View{kind=.Body,eye={0,2,0},pitch=-1}
    shoulder:=input.Seat_View{kind=.Apart,eye={0,2,3},pitch=-0.3}
    for c in ([]Case{
        {eyes,{0,1,-0.5},0,true,2},
        {eyes,{0,1,-0.5},1,true,1},
        {shoulder,{0,1.3,0.6},2.5,false,1},
        {shoulder,{0,1,-0.2},0,true,2},
        {shoulder,{0,1,-0.2},3.35,true,1},
        {shoulder,{0,1,-0.2},2.5,true,2}, // surface behind the body, point in front
    }) {
        f:=new(Interaction_Test);defer free(f)
        if !interaction_test_init(t,f) {return}
        defer test_world_destroy(&f.w)
        input.seat_runtime_edit(&f.w.runtime,f.seat).view=c.view
        item:=INTERACTABLE_DEFAULT
        item.mode=.Look
        target:=interaction_target_add(f,c.point,item)
        if c.hit>0 {f.hit={entity=target,collider=target,distance=c.hit}}
        interaction_tick(f,1)
        state,_:=core.get(&f.w.states,f.actor)
        testing.expectf(t,state.target==(c.focused?target:core.NONE),"%v: %v",c,state.target)
        testing.expect_value(t,f.probes,c.probes)
    }
}

@(test)
look_cone_sight_priority_and_third_person_reach_apply_to_solid_targets :: proc(t:^testing.T) {
    f:=new(Interaction_Test);defer free(f)
    if !interaction_test_init(t,f) {return}
    defer test_world_destroy(&f.w)
    item:=INTERACTABLE_DEFAULT
    item.mode=.Look
    f.solid=interaction_target_add(f,{0.4,0,-1},item)
    wall:=core.create(&f.w.entities)
    interaction_tick(f,1)
    focused :: proc(f:^Interaction_Test) -> core.Entity {
        state,_:=core.get(&f.w.states,f.actor)
        return state.target
    }
    testing.expect_value(t,focused(f),f.solid)
    core.edit(&f.w.targets,f.solid).look_angle=10
    interaction_tick(f,2)
    testing.expect_value(t,focused(f),core.NONE)
    core.edit(&f.w.targets,f.solid).look_angle=30
    f.hit={entity=wall,collider=wall}
    interaction_tick(f,3)
    testing.expect_value(t,focused(f),core.NONE)
    core.edit(&f.w.targets,f.solid).sight=false
    interaction_tick(f,4)
    testing.expect_value(t,focused(f),f.solid)
    f.hit={entity=f.solid,collider=f.solid,distance=1}
    item.mode,item.sight,item.priority=.Proximity,false,1
    nearby:=interaction_target_add(f,{1.5,0,0},item)
    interaction_tick(f,5)
    testing.expect_value(t,focused(f),nearby)
    item.mode,item.priority=.Look,2
    f.candidates=[]Interaction_Candidate{{entity=wall,instance=2,position={0,0,-1.9},item=item}}
    interaction_tick(f,6)
    testing.expect_value(t,focused(f),wall)
    f.candidates=nil
    core.edit(&f.w.targets,nearby).enabled=false
    input.seat_runtime_edit(&f.w.runtime,f.seat).view={kind=.Apart,eye={0,0,2}}
    core.edit(&f.w.worlds,f.solid).position={0,0,1}
    interaction_tick(f,7)
    testing.expect_value(t,focused(f),core.NONE)
    f.hit={}
    interaction_tick(f,8)
    testing.expect_value(t,focused(f),core.NONE)
    core.edit(&f.w.worlds,f.solid).position={0,0,-1}
    interaction_tick(f,9)
    testing.expect_value(t,focused(f),f.solid)
}

// The aim goes along -Z from the origin. The exact ray takes ties from the
// sweep, and the sweep from the points; Direct never uses its point.
@(test)
direct_and_swept_aim_follow_the_collider :: proc(t:^testing.T) {
    Ball :: struct {at:[3]f32,radius:f32,mode:Interaction_Mode,priority:i16,wall,dug,blind:bool}
    Case :: struct {name:string,sweep:f32,balls:[]Ball,focused:int,single:bool}
    AHEAD :: [3]f32{0,0,-1.5}
    BESIDE :: [3]f32{0.4,0,-1}
    for c in ([]Case{
        {"Direct under the ray",0,{{at=AHEAD,radius=0.2,mode=.Direct}},0,false},
        {"Direct beside the ray, its point in the cone",0,{{at=BESIDE,radius=0.2,mode=.Direct}},-1,false},
        {"Look beside the ray, its point in the cone",0,{{at=BESIDE,radius=0.2,mode=.Look}},0,false},
        {"Direct in the sweep",0.3,{{at=BESIDE,radius=0.2,mode=.Direct}},0,false},
        {"Look in the sweep, its point out of the cone",0.8,{{at={0.9,0,-1},radius=0.2,mode=.Look}},0,false},
        {"the same without a sweep",0,{{at={0.9,0,-1},radius=0.2,mode=.Look}},-1,false},
        {"past the sweep",0.1,{{at=BESIDE,radius=0.2,mode=.Direct}},-1,false},
        {"out of reach",0.3,{{at={0.4,0,-3},radius=0.2,mode=.Direct}},-1,false},
        {"the ray before a nearer sweep",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at=AHEAD,radius=0.2,mode=.Direct}},1,false},
        {"a higher priority in the sweep before the ray",0.3,{{at=BESIDE,radius=0.2,mode=.Direct,priority=1},{at=AHEAD,radius=0.2,mode=.Direct}},0,false},
        {"the sweep before a nearer point",0.3,{{at={-0.35,0,-0.7},radius=0.01,mode=.Look},{at=BESIDE,radius=0.2,mode=.Direct}},1,false},
        {"the sweep never takes Proximity",0.3,{{at={0.4,0,-3},radius=2.65,mode=.Proximity}},-1,false},
        {"a wall the sweep grazes first",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={-0.3,0,-0.5},radius=0.1,wall=true}},0,false},
        {"the same for Look, its point out of the cone",0.8,{{at={0.9,0,-1},radius=0.2,mode=.Look},{at={-0.3,0,-0.5},radius=0.1,wall=true}},0,false},
        {"the same where a query gives one hit",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={-0.3,0,-0.5},radius=0.1,wall=true}},-1,true},
        {"one hit is enough without a wall",0.3,{{at=BESIDE,radius=0.2,mode=.Direct}},0,true},
        {"a wall the sweep starts in",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={0,-0.3,0.1},radius=0.2,wall=true}},0,false},
        {"a Proximity target nearer",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={-0.3,0,-0.5},radius=0.1,mode=.Proximity}},0,false},
        {"beside a wall the ray stops at",0.3,{{at={0.35,0,-1.3},radius=0.1,mode=.Direct},{at={0,0,-6.3},radius=5,wall=true}},0,false},
        {"the best aligned before the nearest",0.3,{{at={0.35,0,-0.6},radius=0.1,mode=.Direct},{at={-0.3,0,-1.5},radius=0.1,mode=.Direct}},1,false},
        {"the lowest entity where both are as aligned",0.3,{{at={0,0.4,-1},radius=0.2,mode=.Direct},{at={0,-0.4,-1},radius=0.2,mode=.Direct}},0,false},
        {"a higher priority before the best aligned",0.3,{{at={0.35,0,-0.6},radius=0.1,mode=.Direct,priority=1},{at={-0.3,0,-1.5},radius=0.1,mode=.Direct}},0,false},
        {"behind the eye the sweep starts in",0.3,{{at={0,0,0.3},radius=0.1,mode=.Direct}},-1,false},
        {"an occluder the sweep meets first",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={0.12,0,-0.4},radius=0.1,wall=true}},-1,false},
        {"an occluder only the line of sight meets",0.3,{{at=BESIDE,radius=0.2,mode=.Direct},{at={0.12,0,-0.4},radius=0.1,wall=true,dug=true}},-1,false},
        {"the same without sight",0.3,{{at=BESIDE,radius=0.2,mode=.Direct,blind=true},{at={0.12,0,-0.4},radius=0.1,wall=true,dug=true}},0,false},
    }) {
        f:=new(Interaction_Test);defer free(f)
        if !interaction_test_init(t,f) {return}
        defer test_world_destroy(&f.w)
        core.edit(&f.w.actors,f.actor).sweep_radius=c.sweep
        f.single=c.single
        f.balls=make([]Interaction_Ball,len(c.balls),context.temp_allocator)
        for ball,i in c.balls {
            item:=INTERACTABLE_DEFAULT
            item.mode,item.priority,item.sight=ball.mode,ball.priority,!ball.blind
            e:=core.create(&f.w.entities) if ball.wall else interaction_target_add(f,ball.at,item)
            f.balls[i]={e,ball.at,ball.radius,ball.dug}
        }
        interaction_tick(f,1)
        state,_:=core.get(&f.w.states,f.actor)
        want:=c.focused>=0?f.balls[c.focused].entity:core.NONE
        testing.expectf(t,state.target==want,"%s: focused %v, not %v",c.name,state.target,want)
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        {
            context.allocator=mem.tracking_allocator(&tracker)
            interaction_tick(f,2)
        }
        testing.expectf(t,tracker.total_allocation_count==0,"%s: a steady tick allocates",c.name)
    }
}

@(private="file")
interaction_kinds :: proc(f:^Interaction_Test,from:int) -> (kinds:[dynamic]Interaction_Kind) {
    kinds=make([dynamic]Interaction_Kind,context.temp_allocator)
    for event in f.w.events.items[from:] {append(&kinds,event.kind)}
    return
}

// The focus goes to the highest priority, then the nearest, then the lowest
// entity, among the targets in reach; a Look target only inside the cone of
// where the body looks, and one that needs sight only with a clear line.
@(test)
interaction_focuses_by_priority_distance_cone_and_sight :: proc(t:^testing.T) {
    Target :: struct {at:[3]f32,mode:Interaction_Mode,priority:i16,sight:bool}
    Case :: struct {name:string,targets:[]Target,walled:bool,focused:int}
    for c in ([]Case{
        {"the nearest",{{at={1.5,0,0}},{at={0.5,0,0}}},false,1},
        {"the highest priority before the nearest",{{at={1.5,0,0},priority=2},{at={0.5,0,0}}},false,0},
        {"the lowest entity at one distance",{{at={1,0,0}},{at={-1,0,0}}},false,0},
        {"out of reach is never focused",{{at={3,0,0}}},false,-1},
        {"a Look target behind the body is not",{{at={0,0,1},mode=.Look,priority=5},{at={1,0,0}}},false,1},
        {"a Look target ahead is",{{at={0,0,-1},mode=.Look,priority=5},{at={1,0,0}}},false,0},
        {"a wall hides one that needs sight",{{at={0.5,0,0},sight=true},{at={1,0,0}}},true,1},
        {"none needs sight: the wall changes nothing",{{at={0.5,0,0}}},true,0},
    }) {
        f:=new(Interaction_Test)
        defer free(f)
        if !interaction_test_init(t,f) {continue}
        defer test_world_destroy(&f.w)
        made:=make([]core.Entity,len(c.targets),context.temp_allocator)
        for target,i in c.targets {
            item:=INTERACTABLE_DEFAULT
            item.mode,item.priority,item.sight=target.mode,target.priority,target.sight
            made[i]=interaction_target_add(f,target.at,item)
        }
        wall:=core.create(&f.w.entities)
        if c.walled {f.hit={entity=wall,collider=wall}}
        interaction_tick(f,1)
        state,found:=core.get(&f.w.states,f.actor)
        want:=c.focused>=0?made[c.focused]:core.NONE
        testing.expectf(t,state.target==want && found,"%s: focused %v, not %v",c.name,state.target,want)
    }
}

// A press of the action the Interactor names starts a hold, its end completes
// it and letting go cancels it, with no call of the game: the step reads the
// seat. The state is written as the hold starts and ends, never while it runs,
// and its progress comes from the ticks.
@(test)
interaction_holds_complete_or_cancel_from_the_seat_with_no_write_while_held :: proc(t:^testing.T) {
    Case :: struct {name:string,hold:f32,release_at:u64,want:[]Interaction_Kind}
    down:=input.Action_State{down=true}
    for c in ([]Case{
        {"held to its end completes",1,0,{.Focused,.Started,.Completed}},
        {"let go before its end cancels",1,2,{.Focused,.Started,.Cancelled}},
        {"no hold completes on the press",0,0,{.Focused,.Started,.Completed}},
    }) {
        f:=new(Interaction_Test)
        defer free(f)
        if !interaction_test_init(t,f) {continue}
        defer test_world_destroy(&f.w)
        item:=INTERACTABLE_DEFAULT
        item.hold_seconds=c.hold
        target:=interaction_target_add(f,{1,0,0},item)
        interaction_tick(f,0)
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        writes:=0
        {
            context.allocator=mem.tracking_allocator(&tracker)
            interaction_tick(f,1,{down=true,pressed=true})
            for tick in u64(2)..=u64(8) {
                version:=f.w.states.version
                use:=c.release_at!=0 && tick>=c.release_at?input.Action_State{}:down
                interaction_tick(f,tick,use)
                if f.w.states.version!=version {writes+=1}
                if tick==3 && c.release_at==0 && c.hold>0 {
                    state,_:=core.get(&f.w.states,f.actor)
                    testing.expectf(t,abs(interaction_progress(state,{tick=tick,dt=DT})-0.5)<1e-5,"%s: half held at tick 3",c.name)
                }
            }
        }
        testing.expect_value(t,tracker.total_allocation_count,i64(0))
        kinds:=interaction_kinds(f,0)
        testing.expectf(t,len(kinds)==len(c.want),"%s: events %v",c.name,kinds)
        for kind,i in c.want {
            if i<len(kinds) {testing.expectf(t,kinds[i]==kind,"%s: event %d is %v, not %v",c.name,i,kinds[i],kind)}
        }
        // The end or the release is the one write after the press.
        testing.expectf(t,writes==(c.hold>0?1:0),"%s: %d writes while held",c.name,writes)
        state,_:=core.get(&f.w.states,f.actor)
        testing.expect(t,state.target==target && !state.hold.active)
        // Holding on after it completed does not start it again; a new press does.
        interaction_tick(f,9,down)
        testing.expect_value(t,len(interaction_kinds(f,0)),len(c.want))
        interaction_tick(f,10,{down=true,pressed=true})
        last:=interaction_kinds(f,len(c.want))
        testing.expectf(t,len(last)>=1 && last[0]==.Started,"%s: a new press starts it: %v",c.name,last)
    }
}

// Losing the focus cancels the hold, and an Interactor that goes stops.
@(test)
interaction_focus_loss_cancels_and_a_gone_interactor_unfocuses :: proc(t:^testing.T) {
    f:=new(Interaction_Test)
    defer free(f)
    if !interaction_test_init(t,f) {return}
    defer test_world_destroy(&f.w)
    item:=INTERACTABLE_DEFAULT
    item.hold_seconds=1
    target:=interaction_target_add(f,{1,0,0},item)
    interaction_tick(f,1,{down=true,pressed=true})
    core.edit(&f.w.worlds,target).position={5,0,0}
    interaction_tick(f,2,{down=true})
    kinds:=interaction_kinds(f,0)
    testing.expectf(t,len(kinds)==4 && kinds[2]==.Cancelled && kinds[3]==.Unfocused,"%v",kinds)
    core.edit(&f.w.worlds,target).position={1,0,0}
    interaction_tick(f,3)
    core.remove(&f.w.actors,f.actor)
    interaction_tick(f,4)
    kinds=interaction_kinds(f,0)
    testing.expectf(t,len(kinds)==6 && kinds[5]==.Unfocused && !core.has(&f.w.states,f.actor),"%v",kinds)
}

@(test)
empty_interaction_has_no_events_or_allocations :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    events:Interaction_Events
    targets:core.Table(Interactable)
    actors:core.Table(Interactor)
    states:core.Table(Interaction_State)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        interaction_step(core.read(&targets),core.read(&actors),&states,&events,{},{},nil)
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect(t,len(events.items)==0)
}

@(test)
interaction_uses_the_transformed_point_for_reach_look_and_sight :: proc(t:^testing.T) {
    f:=new(Interaction_Test)
    defer free(f)
    if !interaction_test_init(t,f) {return}
    defer test_world_destroy(&f.w)
    item:=INTERACTABLE_DEFAULT
    item.mode,item.offset=.Look,{1,0,0}
    target:=interaction_target_add(f,{3,0,-1},item)
    test_world_settle(&f.w)
    pose:=core.edit(&f.w.worlds,target)
    pose.rotation,pose.scale=quaternion(x=0,y=1,z=0,w=0),{3,1,2}
    interaction_tick(f,1)
    state,found:=core.get(&f.w.states,f.actor)
    testing.expect(t,found && state.target==target)
    testing.expect_value(t,f.sight_end,[3]f32{0,0,-1})
    wall:=core.create(&f.w.entities)
    f.hit={entity=wall,collider=wall}
    interaction_tick(f,2)
    state,_=core.get(&f.w.states,f.actor)
    testing.expect(t,state.target==core.NONE)
}

@(test)
interaction_unifies_entities_and_spatial_providers :: proc(t:^testing.T) {
    sf:=new(Interaction_Test);defer free(sf)
    if !interaction_test_init(t,sf) {return}
    defer test_world_destroy(&sf.w)
    owner:=core.create(&sf.w.entities)
    wall:=core.create(&sf.w.entities)
    test_world_settle(&sf.w)

    // 1. Spatial-provider-only scene (zero Interactable entities) focuses and completes hold.
    inst_a,inst_b:=u64(0x1_80000001),u64(0x1_80000002)
    item_hold:=INTERACTABLE_DEFAULT
    item_hold.hold_seconds=0.5
    cands:=[2]Interaction_Candidate{
        {entity=owner,instance=inst_a,position={1.0,0,0},item=item_hold},
        {entity=owner,instance=inst_b,position={1.5,0,0},item=INTERACTABLE_DEFAULT},
    }
    sf.candidates=cands[:]
    // Sight hit on the owning entity itself must NOT self-block the spatial instance.
    sf.hit={entity=owner,collider=owner}
    interaction_tick(sf,0)
    st,found:=core.get(&sf.w.states,sf.actor)
    testing.expect(t,found && st.target==owner && st.instance==inst_a,"focuses closer spatial instance")
    testing.expect(t,len(sf.w.events.items)==1 && sf.w.events.items[0]=={sf.actor,owner,inst_a,.Focused})

    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        interaction_tick(sf,1,{down=true,pressed=true})
        interaction_tick(sf,2,{down=true})
        interaction_tick(sf,3,{down=true})
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect_value(t,len(sf.w.events.items),3)
    testing.expect(t,sf.w.events.items[1]=={sf.actor,owner,inst_a,.Started})
    testing.expect(t,sf.w.events.items[2]=={sf.actor,owner,inst_a,.Completed})

    // 2. Switching between two spatial instances on the same owner emits Unfocused/Focused.
    cands[0].position={5.0,0,0} // inst_a leaves reach; inst_b takes focus
    interaction_tick(sf,4)
    st,_=core.get(&sf.w.states,sf.actor)
    testing.expect(t,st.target==owner && st.instance==inst_b)
    testing.expect(t,len(sf.w.events.items)==5 && sf.w.events.items[3]=={sf.actor,owner,inst_a,.Unfocused} && sf.w.events.items[4]=={sf.actor,owner,inst_b,.Focused})

    // 3. Entity target competes by unified distance & priority with spatial instances.
    door_item:=INTERACTABLE_DEFAULT
    door_item.sight=false
    door:=interaction_target_add(sf,{1.2,0,0},door_item)
    interaction_tick(sf,5)
    st,_=core.get(&sf.w.states,sf.actor)
    testing.expect(t,st.target==door && st.instance==0,"closer entity beats farther spatial instance")

    // Higher-priority spatial instance beats closer entity; wall hides it when sight=true.
    cands[1].item.priority=2
    interaction_tick(sf,6)
    st,_=core.get(&sf.w.states,sf.actor)
    testing.expect(t,st.target==owner && st.instance==inst_b,"higher priority spatial instance beats closer entity")
    sf.hit={entity=wall,collider=wall}
    interaction_tick(sf,7)
    st,_=core.get(&sf.w.states,sf.actor)
    testing.expect(t,st.target==door && st.instance==0,"wall blocks sight of spatial instance, falling back to entity")

    // Providers supply final world points for entities too. Neither self nor NONE may win.
    sf.hit={}
    item:=INTERACTABLE_DEFAULT
    item.offset={10,0,0}
    for invalid,i in ([2]core.Entity{sf.actor,core.NONE}) {
        cands[0]={entity=owner,position={0,0,-1},item=item}
        cands[1]={entity=invalid,position={0,0,-0.5},item=item}
        interaction_tick(sf,u64(8+i))
        st,_=core.get(&sf.w.states,sf.actor)
        testing.expect(t,st.target==owner && st.instance==0)
        testing.expect_value(t,sf.sight_end,[3]f32{0,0,-1})
    }
}

@(test)
exclusive_use_releases_on_cancel_or_despawn :: proc(t:^testing.T) {
    for gone in ([]bool{false,true}) {
        f:=new(Interaction_Test)
        defer free(f)
        if !interaction_test_init(t,f) {return}
        defer test_world_destroy(&f.w)
        item:=INTERACTABLE_DEFAULT
        item.exclusive,item.hold_seconds=true,0.5
        station:=interaction_target_add(f,{4,0,0},item)
        other,seat:=core.create(&f.w.entities),core.create(&f.w.entities)
        core.add(&f.w.actors,other,Interactor{action=USE,origin=.Body})
        core.add(&f.w.worlds,other,core.World_Transform{transform={position={3,0,0},rotation=1}})
        core.add(&f.w.seats,seat,input.Seat{body=other})
        test_world_settle(&f.w)
        input.input_seat_index(core.ref(&f.w.entities),core.read(&f.w.seats),&f.w.seat_state,nil)
        core.edit(&f.w.actors,f.actor).origin=.Camera
        input.seat_runtime_edit(&f.w.runtime,f.seat).view={kind=.Apart,eye={3,0,0}}
        second:=input.seat_runtime_edit(&f.w.runtime,seat)
        second.view={kind=.Apart,eye={-3,0,0}}
        second.actions.count=u32(USE)+1
        second.actions.states[USE]={down=true,pressed=true}
        interaction_tick(f,1,{down=true,pressed=true})
        first,_:=core.get(&f.w.states,f.actor)
        waiting,_:=core.get(&f.w.states,other)
        testing.expect(t,first.hold.active && !first.busy && waiting.target==station && !waiting.hold.active && waiting.busy)
        testing.expect(t,f.w.events.items[len(f.w.events.items)-1]==Interaction_Event{other,station,0,.Busy})
        if gone {core.destroy(&f.w.entities,f.actor)}
        interaction_tick(f,2)
        waiting,_=core.get(&f.w.states,other)
        testing.expect(t,waiting.hold.active && !waiting.busy)
        second.actions.states[USE]={down=true}
        interaction_tick(f,4)
        last:=f.w.events.items[len(f.w.events.items)-1]
        testing.expect(t,last==Interaction_Event{other,station,0,.Completed})
    }
}

// On an end that does not decide an actor, its state is the one the network gives: the step neither
// writes it, drops it nor tells its events, with targets in the world or without, and an exclusive
// target it holds is busy for the actor decided here, also when its replica has no Interactor.
@(test)
the_state_of_a_remote_actor_is_kept_and_its_exclusive_hold_is_busy :: proc(t:^testing.T) {
    for bare in ([]bool{false,true}) {
        f:=new(Interaction_Test)
        defer free(f)
        if !interaction_test_init(t,f) {return}
        defer test_world_destroy(&f.w)
        item:=INTERACTABLE_DEFAULT
        item.mode,item.exclusive,item.hold_seconds=.Proximity,true,0.5
        station:=interaction_target_add(f,{1,0,0},item)
        remote:=core.create(&f.w.entities)
        // Out of reach here: computed on this end, its state would lose the target.
        core.add(&f.w.worlds,remote,core.World_Transform{transform={position={50,0,0},rotation=1,scale=1}})
        if !bare {core.add(&f.w.actors,remote,Interactor{action=USE})}
        core.add(&f.w.remotes,remote,core.Remote{})
        held:=Interaction_State{target=station,hold={started=1,ends=100,active=true}}
        core.add(&f.w.states,remote,held)
        for tick in u64(1)..=3 {
            interaction_tick(f,tick,{down=true,pressed=tick==2})
            kept,_:=core.get(&f.w.states,remote)
            testing.expect_value(t,kept,held)
            mine,_:=core.get(&f.w.states,f.actor)
            testing.expect(t,mine.target==station && mine.busy && !mine.hold.active,"another player holds it")
        }
        for event in f.w.events.items {testing.expect(t,event.actor==f.actor)}
        testing.expect_value(t,f.w.events.items[len(f.w.events.items)-1],Interaction_Event{f.actor,station,0,.Busy})
        // Let go there, it is free here.
        core.edit(&f.w.states,remote).hold={}
        interaction_tick(f,4,{down=true,pressed=true})
        mine,_:=core.get(&f.w.states,f.actor)
        testing.expect(t,mine.hold.active && !mine.busy)
        // Without targets nor actors decided here, it goes only with the network.
        core.edit(&f.w.states,remote)^=held
        core.destroy(&f.w.entities,station)
        core.remove(&f.w.actors,f.actor)
        interaction_tick(f,5)
        test_world_settle(&f.w)
        testing.expect(t,core.has(&f.w.states,remote) && !core.has(&f.w.states,f.actor))
    }
}
