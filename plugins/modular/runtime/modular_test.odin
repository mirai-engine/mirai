package modular

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import "mirai:engine/save"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import phys "plugins:physics/runtime"

// A world with physics and modules, stepped as the loop steps them: the joins, the flood, then physics.
@(private)
@(test_world)
Modular_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    ids:core.Table(core.Id),
    modules:core.Table(Module),
    ports:core.Table(Port),
    enclosures:core.Table(Enclosure),
    asked:Modular_Requests,
    hulls:Modular_State,
    places:core.Places,
    jumps:core.Jumps,
}

@(private)
Modular_Test :: struct {
    using w:Modular_World,
    using host:phys.Test_Physics_Host,
    next_id:base.Entity_Id,
}

@(private)
modular_test_init :: proc(t:^testing.T,f:^Modular_Test) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=16,shapes=16,contacts=64,joints=4,characters=2}
    return true
}

@(private)
modular_test_destroy :: proc(f:^Modular_Test) {
    phys.test_host_destroy(&f.host)
    test_world_destroy(&f.w)
}

@(private)
modular_test_tick :: proc(f:^Modular_Test,ticks:=1,dt:f32=1.0/60) {
    for _ in 0..<ticks {
        test_world_settle(&f.w)
        modular_join(&f.asked,&f.ports,core.read(&f.modules),{&f.transforms,core.read(&f.parents),&f.places,&f.jumps},&f.host.problems)
        test_world_settle(&f.w)
        modular_flood(&f.hulls,&f.enclosures,&f.fluids,core.read(&f.ports),core.read(&f.modules),core.read(&f.volumes),core.read(&f.transforms),core.read(&f.parents),core.ref(&f.state),{dt=dt,playing=true},&f.host.problems)
        test_world_settle(&f.w)
        phys.test_step(&f.physics,&f.host,dt)
        test_world_settle(&f.w)
    }
}

@(private)
modular_test_entity :: proc(f:^Modular_Test,position:[3]f32,rotation:=mm.QUAT_IDENTITY,parent:=core.NONE) -> core.Entity {
    e:=core.create(&f.entities)
    f.next_id+=1
    core.add(&f.ids,e,core.Id{f.next_id})
    core.add(&f.transforms,e,core.Transform{position,rotation,{1,1,1}})
    if parent!=core.NONE {core.add(&f.parents,e,core.Parent{entity=parent})}
    return e
}

// A room of 4 by 2 by 4 m: its floor a static box, its air a dry box over
// the sea, and a port in the middle of its +X wall that faces out of it.
@(private)
Room :: struct {module,air,side:core.Entity}

@(private)
modular_test_room :: proc(f:^Modular_Test,position:[3]f32,rotation:=mm.QUAT_IDENTITY) -> (room:Room) {
    room.module=modular_test_entity(f,position,rotation)
    core.add(&f.modules,room.module,Module{})
    floor:=modular_test_entity(f,{0,-1.1,0},parent=room.module)
    core.add(&f.colliders,floor,phys.collider_box({2,0.1,2}))
    room.air=modular_test_entity(f,{},parent=room.module)
    core.add(&f.volumes,room.air,volume.box({2,1,2}))
    core.add(&f.fluids,room.air,phys.Fluid{priority=1})
    core.add(&f.enclosures,room.air,Enclosure{flood=1,drain=1})
    room.side=modular_test_port(f,room.module,{2,0,0},{1,0,0})
    return
}

@(private)
modular_test_port :: proc(f:^Modular_Test,module:core.Entity,position,forward:[3]f32,port:=Port{}) -> core.Entity {
    e:=modular_test_entity(f,position,mm.quat_look(forward,abs(forward.y)>0.5?[3]f32{1,0,0}:[3]f32{0,1,0}),module)
    core.add(&f.ports,e,port)
    return e
}

@(private)
modular_test_world :: proc(f:^Modular_Test,e:core.Entity) -> mm.Transform {
    world,_:=core.world_of(&f.transforms,&f.parents,e)
    return world
}

// Whether the collision of the world has a floor under a place.
@(private)
modular_test_floor :: proc(t:^testing.T,f:^Modular_Test,over:[3]f32) -> bool {
    query,ready:=phys.query_of(&f.state)
    if !testing.expect(t,ready) {return false}
    _,hit:=query.probe(query.user,over,{0,-1,0},3,0,core.NONE,~u32(0))
    return hit
}

@(private)
modular_test_fill :: proc(f:^Modular_Test,air:core.Entity) -> f32 {
    fluid,_:=core.get(&f.fluids,air)
    return fluid.fill
}

@(private)
modular_test_breach :: proc(f:^Modular_Test,air:core.Entity) -> core.Entity {
    enclosure,_:=core.get(&f.enclosures,air)
    return enclosure.breach
}

// Two rooms join face to face wherever the second was, separate without
// moving, and join again; the collision of the one placed is where the join
// put it. A join that cannot be says why and changes nothing.
@(test)
modules_join_face_to_face_separate_and_join_again_and_say_why_they_cannot :: proc(t:^testing.T) {
    f:Modular_Test
    if !modular_test_init(t,&f) {return}
    defer modular_test_destroy(&f)
    a:=modular_test_room(&f,{})
    b:=modular_test_room(&f,{30,5,-7},mm.quat_axis_angle({0,1,0},0.7))
    modular_test_tick(&f)
    testing.expect(t,modular_test_floor(t,&f,{30,5,-7}) && !modular_test_floor(t,&f,{4,0,0}),"the floor of the second room is where it was made")

    join(&f.asked,b.side,a.side)
    modular_test_tick(&f)
    testing.expect_value(t,f.host.problems.count,0)
    here,there:=modular_test_world(&f,b.side),modular_test_world(&f,a.side)
    testing.expectf(t,linalg.length(here.position-there.position)<1e-4,"the ports meet: %v and %v",here.position,there.position)
    testing.expectf(t,linalg.length(mm.quat_forward(here.rotation)+mm.quat_forward(there.rotation))<1e-4,"face to face: %v and %v",mm.quat_forward(here.rotation),mm.quat_forward(there.rotation))
    testing.expect(t,linalg.length(mm.quat_rotate(here.rotation,{0,1,0})-mm.quat_rotate(there.rotation,{0,1,0}))<1e-4,"their ups alike")
    testing.expectf(t,linalg.length(modular_test_world(&f,b.module).position-{4,0,0})<1e-4,"the second room is beside the first: %v",modular_test_world(&f,b.module).position)
    mate,_:=core.get(&f.ports,a.side)
    other,_:=core.get(&f.ports,b.side)
    testing.expect(t,mate.mate==b.side && other.mate==a.side,"each is the mate of the other")
    testing.expect(t,modular_test_floor(t,&f,{4,0,0}) && !modular_test_floor(t,&f,{30,5,-7}),"its floor went with it: what reads the collision, as the navigation, finds it there")

    // What cannot be joined, and why; the link of the two stays.
    c:=modular_test_room(&f,{0,0,20})
    other_kind:=modular_test_port(&f,c.module,{-2,0,0},{-1,0,0},Port{kind=1})
    Case :: struct {port,onto:core.Entity,code:string,about:core.Entity}
    cases:=[?]Case{
        {c.side,a.side,"modular.joined",a.side},
        {a.side,c.side,"modular.joined",a.side},
        {c.side,other_kind,"modular.same",c.side},
        {other_kind,b.module,"modular.port",other_kind},
        {b.module,c.side,"modular.port",b.module},
    }
    for case_ in cases {
        core.problems_clear(&f.host.problems)
        join(&f.asked,case_.port,case_.onto)
        modular_test_tick(&f)
        testing.expectf(t,core.problem_find(&f.host.problems,case_.about,case_.code)!=nil && f.host.problems.count==1,"%v onto %v: %s of %v expected, %d problems",case_.port,case_.onto,case_.code,case_.about,f.host.problems.count)
    }
    core.problems_clear(&f.host.problems)
    free:=modular_test_port(&f,a.module,{-2,0,0},{-1,0,0})
    join(&f.asked,other_kind,free)
    modular_test_tick(&f)
    testing.expect(t,core.problem_find(&f.host.problems,other_kind,"modular.kind")!=nil)
    // Moving an already-joined module via a second free port is refused to preserve its existing links.
    core.problems_clear(&f.host.problems)
    join(&f.asked,free,c.side)
    modular_test_tick(&f)
    testing.expect(t,core.problem_find(&f.host.problems,free,"modular.joined")!=nil)
    mate,_=core.get(&f.ports,a.side)
    testing.expect(t,mate.mate==b.side && linalg.length(modular_test_world(&f,a.module).position)<1e-4 && linalg.length(modular_test_world(&f,c.module).position-{0,0,20})<1e-4,"what was refused moved and linked nothing")

    // Separated, nothing moves; the same two join again.
    core.problems_clear(&f.host.problems)
    separate(&f.asked,a.side)
    modular_test_tick(&f)
    mate,_=core.get(&f.ports,a.side)
    other,_=core.get(&f.ports,b.side)
    testing.expect(t,mate.mate==core.NONE && other.mate==core.NONE && linalg.length(modular_test_world(&f,b.module).position-{4,0,0})<1e-4)
    core.edit(&f.transforms,b.module).position={-20,3,9}
    join(&f.asked,a.side,b.side)
    modular_test_tick(&f)
    testing.expect_value(t,f.host.problems.count,0)
    testing.expectf(t,linalg.length(modular_test_world(&f,a.module).position-{-24,3,9})<1e-4,"asked of the first, it is the first that goes to the second: %v",modular_test_world(&f,a.module).position)
    mate,_=core.get(&f.ports,a.side)
    testing.expect_value(t,mate.mate,b.side)
}

// Under the sea a room alone floods through its open port up to that port
// and no higher; joined to another whose ports are closed, the hull of the
// two is watertight and drains. A hatch open in the ceiling of either floods
// both whole, a sealed port between them keeps the first dry, and a save
// brings back the links and the water as they were.
@(test)
a_hull_floods_through_its_open_ports_under_the_fluid_drains_once_closed_and_a_save_keeps_it :: proc(t:^testing.T) {
    f:Modular_Test
    if !modular_test_init(t,&f) {return}
    defer modular_test_destroy(&f)
    sea:=modular_test_entity(&f,{0,10,0})
    core.add(&f.fluids,sea,phys.Fluid{density=1025})
    core.add(&f.volumes,sea,volume.plane())
    a:=modular_test_room(&f,{})
    b:=modular_test_room(&f,{40,0,0})
    test_world_settle(&f.w)
    core.edit(&f.ports,b.side).sealed=true
    hatch:=modular_test_port(&f,b.module,{0,1,0},{0,1,0},Port{sealed=true})
    under :: proc(f:^Modular_Test,at:[3]f32) -> bool {
        sample,_,found:=phys.fluid_at(core.ref(&f.state),at)
        return found && sample.density>0
    }
    modular_test_tick(&f)
    testing.expect(t,!under(&f,{0,-0.5,0}) && under(&f,{3,0,0}),"the room starts dry in the sea")

    // The open port is at half the height of the room: the water rises to it at 1 m/s and stops.
    modular_test_tick(&f,30)
    testing.expectf(t,abs(modular_test_fill(&f,a.air)-0.25)<0.01,"half a second in, a quarter of its 2 m: %v",modular_test_fill(&f,a.air))
    modular_test_tick(&f,120)
    testing.expectf(t,modular_test_fill(&f,a.air)==0.5 && modular_test_breach(&f,a.air)==a.side,"flooded to its open port: %v through %v",modular_test_fill(&f,a.air),modular_test_breach(&f,a.air))
    testing.expect(t,under(&f,{0,-0.5,0}) && !under(&f,{0,0.5,0}),"the physics has the water under the port and the air over it")
    testing.expect(t,modular_test_fill(&f,b.air)==0 && modular_test_breach(&f,b.air)==core.NONE,"a room whose ports are sealed stays dry")

    // Joined to the sealed room through its unsealed port, the hull is watertight and drains.
    seal(&f.asked,b.side,false)
    join(&f.asked,b.side,a.side)
    modular_test_tick(&f,90)
    testing.expect_value(t,f.host.problems.count,0)
    testing.expectf(t,modular_test_fill(&f,a.air)==0 && modular_test_breach(&f,a.air)==core.NONE && !under(&f,{0,-0.5,0}),"watertight, it drained: %v",modular_test_fill(&f,a.air))

    // A hatch open in the ceiling of the second floods both whole.
    seal(&f.asked,hatch,false)
    modular_test_tick(&f,150)
    testing.expectf(t,modular_test_fill(&f,a.air)==1 && modular_test_fill(&f,b.air)==1 && modular_test_breach(&f,a.air)==hatch,"both flooded through the hatch: %v and %v",modular_test_fill(&f,a.air),modular_test_fill(&f,b.air))
    testing.expect(t,under(&f,{0,0.9,0}) && under(&f,{4,0.9,0}))

    // The port between them sealed, the first is a hull of its own again and drains; the second stays flooded.
    seal(&f.asked,a.side,true)
    modular_test_tick(&f,60)
    testing.expectf(t,abs(modular_test_fill(&f,a.air)-0.5)<0.01 && modular_test_fill(&f,b.air)==1,"a second of draining behind the sealed port: %v and %v",modular_test_fill(&f,a.air),modular_test_fill(&f,b.air))

    // Saved here: later changes go, and the links, the seals and the water come back.
    writer:serial.Writer
    serial.writer_init(&writer,0,context.allocator)
    defer serial.writer_destroy(&writer)
    ref:=core.world_ref(&f.w,&f.w.made_of)
    if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&writer),save.Error.None) {return}
    saved_a,saved_b:=core.id_of(&f.ids,a.side),core.id_of(&f.ids,b.side)
    saved_air,saved_other,saved_hatch:=core.id_of(&f.ids,a.air),core.id_of(&f.ids,b.air),core.id_of(&f.ids,hatch)
    separate(&f.asked,a.side)
    seal(&f.asked,hatch,true)
    modular_test_tick(&f,200)
    testing.expectf(t,modular_test_fill(&f,a.air)==0 && modular_test_fill(&f,b.air)==0,"separated and the hatch closed, the first drains and the second, whose open port faces that dry room, drains too: %v and %v",modular_test_fill(&f,a.air),modular_test_fill(&f,b.air))
    app:=host.App{info=&f.w.made_of,allocator=context.allocator}
    defer delete(app.worlds)
    if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&writer)),save.Error.None) {return}
    test_world_settle(&f.w)
    side,other_side:=core.entity_of(&f.entities,saved_a),core.entity_of(&f.entities,saved_b)
    air,other_air,top:=core.entity_of(&f.entities,saved_air),core.entity_of(&f.entities,saved_other),core.entity_of(&f.entities,saved_hatch)
    port,_:=core.get(&f.ports,side)
    testing.expect(t,port.mate==other_side && port.sealed,"the link and the seal of the save")
    testing.expectf(t,abs(modular_test_fill(&f,air)-0.5)<0.01 && modular_test_fill(&f,other_air)==1,"the water of the save: %v and %v",modular_test_fill(&f,air),modular_test_fill(&f,other_air))
    modular_test_tick(&f,90)
    testing.expectf(t,modular_test_fill(&f,air)==0 && modular_test_fill(&f,other_air)==1 && modular_test_breach(&f,other_air)==top,"and it goes on from there: %v and %v",modular_test_fill(&f,air),modular_test_fill(&f,other_air))
    testing.expect(t,!under(&f,{0,-0.5,0}) && under(&f,{4,0.9,0}),"with the physics on the fills it brought back")
    // Negative flood/drain clamps to zero and asymmetric mates do not reconnect hulls.
    core.edit(&f.enclosures,air).flood=-2
    core.edit(&f.enclosures,air).drain=-2
    core.edit(&f.ports,other_side).mate=core.NONE
    seal(&f.asked,side,false)
    modular_test_tick(&f,10)
    testing.expectf(t,modular_test_fill(&f,air)==0,"negative flood/drain keeps fill in [0,1] and asymmetric mate stays detached: %v",modular_test_fill(&f,air))
}
