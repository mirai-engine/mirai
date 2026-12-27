package physics

import "core:mem"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import scene "mirai:engine/scene"

@(private)
@(test_world)
Interaction_World :: struct {
    using world:Test_World,
    using physics:Test_Physics,
    queries:core.World_Queries,
    targets:core.Table(scene.Interactable),
    actors:core.Table(scene.Interactor),
    states:core.Table(scene.Interaction_State),
    remotes:core.Table(core.Remote),
    interactions:scene.Interaction_Events,
    seats:core.Table(input.Seat),
    seat_state:input.Seats,
    runtime:input.Seat_States,
}

// Two ticks of the interaction of the world over its simulation; the allocations of the second.
@(private="file")
interaction_world_run :: proc(w:^Interaction_World,h:^Test_Physics_Host) -> i64 {
    test_world_settle(w)
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    physics_prepare(&w.state,core.ref(&w.settings),&w.queries,&h.app.jobs,&h.problems,{},{playing=true,dt=1.0/60},core.read(&w.rigids),core.read(&w.colliders),core.read(&w.characters),core.read(&w.joints),core.read(&w.fluids))
    test_step(&w.physics,h,0)
    test_world_settle(w)
    test_world_info(w).world_query_open=world_query_open
    view:=scene.Interaction_View{
        aims={core.ref(&w.seat_state),core.ref(&w.runtime),core.read(&w.worlds),nil},
        parents=core.read(&w.parents),world=core.world_read(test_world_ref(w)),
        queries=core.ref(&w.queries),remotes=core.read(&w.remotes),
    }
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    for tick in u64(1)..=2 {
        context.allocator=tick==2?mem.tracking_allocator(&tracker):context.allocator
        scene.interaction_step(core.read(&w.targets),core.read(&w.actors),&w.states,
            &w.interactions,view,{tick=tick,playing=true},&h.problems)
        core.table_settle(&w.states,&w.entities)
    }
    return tracker.total_allocation_count
}

@(test)
aim_focuses_the_panel_on_a_compound_body_at_its_surface :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        x:f32, // panel center, half width 1 m
        reach,angle:f32,
        collider,wall,focused:bool,
    }
    for c in ([]Case{
        {"edge at reach",0.95,1.75,1,true,false,true},
        {"beyond reach",0.95,1.74,1,true,false,false},
        {"outside edge and cone",1.05,2.5,1,true,false,false},
        {"sibling wall before edge",0.95,2,1,true,true,false},
        {"sibling wall before point",0,2.5,1,true,true,false},
        {"grazing cone sees own shape",1.05,2.5,30,true,false,true},
        {"point in cone",0.1,2.5,5,false,false,true},
        {"point outside cone",0.1,2.5,1,false,false,false},
    }) {
        w:=new(Interaction_World)
        defer free(w)
        if !test_world_init(t,w) {return}
        defer test_world_destroy(w)
        h:=new(Test_Physics_Host)
        defer free(h)
        defer test_host_destroy(h)
        w.settings={bodies=8,shapes=8,contacts=16}
        actor:=core.create(&w.entities)
        seat:=core.create(&w.entities)
        core.add(&w.actors,actor,scene.INTERACTOR_DEFAULT)
        core.add(&w.worlds,actor,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.seats,seat,input.Seat{body=actor})
        input.seat_runtime_edit(&w.runtime,seat).view={kind=.Apart,eye={0,0,1}}
        ship:=core.create(&w.entities)
        core.add(&w.transforms,ship,core.Transform{rotation=1,scale=1})
        core.add(&w.rigids,ship,RIGID_BODY_KINEMATIC)
        panel:=core.create(&w.entities)
        core.add(&w.parents,panel,core.Parent{entity=ship})
        pose:=core.Transform{{c.x,0,-2},1,1}
        core.add(&w.transforms,panel,pose)
        core.add(&w.worlds,panel,core.World_Transform{transform=core.to_math(pose)})
        item:=scene.INTERACTABLE_DEFAULT
        item.mode,item.reach,item.look_angle=.Look,c.reach,c.angle
        core.add(&w.targets,panel,item)
        if c.collider {
            face:=core.create(&w.entities)
            core.add(&w.parents,face,core.Parent{entity=panel})
            core.add(&w.transforms,face,core.Transform{rotation=1,scale=1})
            core.add(&w.colliders,face,collider_box({1,1,0.25}))
        }
        if c.wall {
            wall:=core.create(&w.entities)
            core.add(&w.parents,wall,core.Parent{entity=ship})
            core.add(&w.transforms,wall,core.Transform{{0,0,-1},1,1})
            core.add(&w.colliders,wall,collider_box({1,1,0.1}))
        }
        allocations:=interaction_world_run(w,h)
        state,_:=core.get(&w.states,actor)
        testing.expectf(t,state.target==(c.focused?panel:core.NONE),"%s: %v",c.name,state.target)
        testing.expect_value(t,allocations,i64(0))
        testing.expect_value(t,h.problems.count,0)
    }
}

// A swept aim meets the wall or the floor an item lies on before the item
// itself, and still focuses it; what the wall hides it does not, and a trigger
// neither stops the sphere nor is touched by it, as in the exact ray.
@(test)
a_swept_aim_focuses_what_lies_against_a_wall_or_a_floor :: proc(t:^testing.T) {
    Solid :: struct {at,half:[3]f32,trigger:bool}
    Case :: struct {name:string,eye:[3]f32,pitch:f32,item:Solid,around:[]Solid,clutter:int,focused:bool}
    FLOOR :: Solid{at={0,-0.5,0},half={10,0.5,10}}
    WALL :: Solid{at={0,1,-2.5},half={10,2,0.5}} // its face at z -2
    DOWN :: f32(-0.92729522) // to the floor 1.2 m ahead of an eye at 1.6
    UP :: [3]f32{0,1.6,0}
    LOW :: [3]f32{0,0.15,0}
    for c in ([]Case{
        {"a coin on the floor",UP,DOWN,{at={0.15,0.01,-1.2},half={0.05,0.01,0.05}},{FLOOR},0,true},
        {"a button on a wall",UP,0,{at={0.15,1.6,-1.99},half={0.05,0.05,0.01}},{WALL},0,true},
        {"a panel flush with the face of its wall",UP,0,{at={0.1578,1.6,-2.05},half={0.05,0.05,0.05}},{WALL},0,true},
        {"along a floor the sphere starts in",LOW,0,{at={0.15,0.1,-1.5},half={0.05,0.1,0.05}},{FLOOR},0,true},
        {"past clutter",LOW,0,{at={0.15,0.1,-1.5},half={0.05,0.1,0.05}},{FLOOR,WALL},24,true},
        {"through a trigger",UP,0,{at={0.15,1.6,-1.99},half={0.05,0.05,0.01}},{WALL,{at={0,1,0},half={5,5,5},trigger=true}},0,true},
        {"a trigger itself",UP,0,{at={0.15,1.6,-1.9},half={0.05,0.05,0.05},trigger=true},{WALL},0,false},
        {"behind the wall",UP,0,{at={0.15,1.6,-3.2},half={0.05,0.05,0.05}},{WALL},0,false},
        {"inside the wall",UP,0,{at={0.15,1.6,-2.5},half={0.05,0.05,0.05}},{WALL},0,false},
        {"under the floor",UP,DOWN,{at={0.15,-0.1,-1.2},half={0.05,0.05,0.05}},{FLOOR},0,false},
        {"past the sweep",UP,0,{at={0.4,1.6,-1.99},half={0.05,0.05,0.01}},{WALL},0,false},
    }) {
        for mode in ([]scene.Interaction_Mode{.Direct,.Look}) {
            w:=new(Interaction_World)
            defer free(w)
            if !test_world_init(t,w) {return}
            defer test_world_destroy(w)
            h:=new(Test_Physics_Host)
            defer free(h)
            defer test_host_destroy(h)
            w.settings={bodies=8,shapes=64,contacts=16}
            actor:=core.create(&w.entities)
            seat:=core.create(&w.entities)
            interactor:=scene.INTERACTOR_DEFAULT
            interactor.sweep_radius=0.2
            core.add(&w.actors,actor,interactor)
            core.add(&w.worlds,actor,core.World_Transform{transform={rotation=1,scale=1}})
            core.add(&w.seats,seat,input.Seat{body=actor})
            input.seat_runtime_edit(&w.runtime,seat).view={kind=.Body,eye=c.eye,pitch=c.pitch}
            solid :: proc(w:^Interaction_World,s:Solid) -> core.Entity {
                e:=core.create(&w.entities)
                pose:=core.Transform{s.at,1,1}
                collider:=collider_box(s.half)
                if s.trigger {collider.preset=PRESET_TRIGGER}
                core.add(&w.transforms,e,pose)
                core.add(&w.worlds,e,core.World_Transform{transform=core.to_math(pose)})
                core.add(&w.colliders,e,collider)
                return e
            }
            target:=solid(w,c.item)
            for s in c.around {solid(w,s)}
            // A row of pebbles on the other side, each met before the item.
            for i in 0..<c.clutter {solid(w,{at={-0.15,0.02,-0.2-0.05*f32(i)},half={0.02,0.02,0.02}})}
            item:=scene.INTERACTABLE_DEFAULT
            item.mode,item.reach,item.look_angle=mode,5,1
            core.add(&w.targets,target,item)
            allocations:=interaction_world_run(w,h)
            state,_:=core.get(&w.states,actor)
            testing.expectf(t,state.target==(c.focused?target:core.NONE),"%s, %v: %v",c.name,mode,state.target)
            testing.expect_value(t,allocations,i64(0))
            testing.expect_value(t,h.problems.count,0)
        }
    }
}
