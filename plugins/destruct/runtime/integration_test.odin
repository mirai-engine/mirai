package destruct

import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import volume "mirai:engine/volume"
import phys "plugins:physics/runtime"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"
import mm "mirai:std/math"

@(private)
@(test_world)
Destruct_World :: struct {
    using world:Test_World,
    using rows:Test_Destruct,
}

@(private)
Destruct_Test :: struct {
    using w:Destruct_World,
    using application:Test_Destruct_Host,
    tick:u64,
    folder:string,
}

// A .fracture of pieces cubes of 1 m in a row along X, bonded to their neighbours, the first anchored
// with anchor_first; with debris, a cube of 0.25 m more after the last, under the share of volume that
// makes debris: asset {1,2} of folder.
@(private)
fracture_test_save :: proc(folder:string,anchor_first:bool,pieces:int,debris:bool) -> bool {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    b:Fracture_Builder;fracture_builder_init(&b);defer fracture_builder_destroy(&b)
    cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube);geom.cube_build(&cube)
    for part in 0..<pieces {fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{{f32(part)*1.02-f32(pieces-1)*.51,0,0},1,{1,1,1}},anchor=anchor_first && part==0)}
    if debris {fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{{f32(pieces-1)*.51+.5+.01+.125,0,0},1,{.25,.25,.25}})}
    if fracture_connect_proximity(&b,.03)!=.None {return false}
    return fracture_save(fmt.tprintf("%s/source.fracture",folder),&types,fracture_builder_desc(&b,{1,2}))==.None
}

// The test world of fracture_test_save, with its destruct step. folder: of base.test_folder, asked for
// before the test puts an allocator of its own in the context.
@(private)
destruct_test_init :: proc(t:^testing.T,f:^Destruct_Test,folder:string,hulls:int=8,anchor_first:bool=true,pieces:int=2,events:int=0,debris:=false) -> bool {
    if folder=="" || !fracture_test_save(folder,anchor_first,pieces,debris) {return false}
    f.folder=folder
    if !test_world_init(t,&f.w) {return false}
    f.app.assets,f.app.allocator=&f.assets,context.allocator
    if !jobs.system_init(&f.app.jobs,{threads=0}) {return false}
    if !host.assets_init(&f.assets,{root=folder,capacity=32}) {return false}
    return phys.test_state_make(&f.physics,{bodies=16,shapes=32,contacts=64,joints=4,hulls=i32(hulls),breakables=2,pieces=32,bonds=64,events=i32(events)})
}

@(private)
destruct_test_destroy :: proc(f:^Destruct_Test) {
    cache_destroy(f.app.assets,&f.app.jobs,&f.cache);host.app_content_destroy(&f.app);jobs.system_destroy(&f.app.jobs)
    test_world_destroy(&f.w)
    host.assets_destroy(&f.assets)
}

@(private)
destruct_test_step :: proc(f:^Destruct_Test,resimulating:=false,jumps:^core.Jumps=nil) {
    test_world_settle(&f.w)
    // The logs of a tick, as their readers are handed them.
    clear(&f.events.fractured.items);clear(&f.events.applied.items);clear(&f.events.replayed.items);clear(&f.events.grouped.items)
    f.tick+=1
    test_step(&f.rows,&f.application,core.commands_of(test_world_ref(&f.w)),{dt=1.0/60,playing=true,tick=f.tick,resimulating=resimulating},jumps)
    test_world_settle(&f.w)
}

// A tick of physics, then of destruct.
@(private)
destruct_test_tick :: proc(f:^Destruct_Test) {
    phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
    destruct_test_step(f)
}

@(private)
destruct_test_view :: proc(f:^Destruct_Test) -> Destruct_View {
    return {core.ref(&f.physics),core.read(&f.states),core.read(&f.groups),core.ref(&f.cache)}
}

@(private)
destruct_test_handle :: proc(f:^Destruct_Test,e:core.Entity) -> phys.Breakable_Handle {
    st,_:=core.get(&f.states,e)
    return st.handle
}

// A Mesh_Renderer and a Destructible, with a Rigid_Body for another gravity.
@(private)
destruct_test_entity :: proc(f:^Destruct_Test,config:Destructible,pose:=core.TRANSFORM_IDENTITY,gravity_scale:f32=1) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.configs,e,config);core.add(&f.transforms,e,pose);core.add(&f.meshes,e,render.Mesh_Renderer{shape=.Cube})
    if gravity_scale!=1 {
        rigid:=phys.RIGID_BODY_DYNAMIC;rigid.gravity_scale=gravity_scale
        core.add(&f.rigids,e,rigid)
    }
    return e
}

@(private)
authored :: proc() -> Destructible {
    config:=destructible()
    config.fracture={1,2}
    return config
}

// Every piece in the world is drawn on its body as it collides: a visual found through its id with a
// generated mesh, whose geometry, a box, has the center the piece has in the frame of its body.
@(private)
pieces_drawn_as_they_collide :: proc(t:^testing.T,f:^Destruct_Test,e:core.Entity,loc:=#caller_location) -> bool {
    entry:=entry_find(&f.cache,e)
    if !testing.expect(t,entry!=nil,"the destructible has an entry",loc=loc) {return false}
    infos:[64]Piece_Info
    count:=min(pieces(destruct_test_view(f),e,infos[:]),len(infos))
    drawn:=0
    for piece in infos[:count] {
        if piece.body=={} {continue}
        visual,at:=visual_find(&f.cache,entry,piece.id)
        if !testing.expectf(t,visual!=nil,"piece %v has a visual",piece.id,loc=loc) {return false}
        mesh:=visual_mesh(entry,visual)
        lo,hi:=geom.mesh_bounds(mesh.positions)
        testing.expectf(t,linalg.length(0.5*(lo+hi)-piece.center)<1e-3,"piece %v is drawn with the geometry of another: %v, not %v",piece.id,0.5*(lo+hi),piece.center,loc=loc)
        testing.expectf(t,visual.mesh!={} && host.assets_mesh_generated(&f.assets,visual.mesh),"piece %v has a generated mesh",piece.id,loc=loc)
        found:=false
        for b in entry.bodies {
            if b.body!=piece.body {continue}
            for drawn_at in entry.drawn[b.first:][:b.count] {found||=drawn_at==at}
        }
        testing.expectf(t,found,"piece %v is drawn on its body",piece.id,loc=loc)
        drawn+=1
    }
    return testing.expect(t,drawn>0,loc=loc)
}

@(test)
pieces_replace_a_collider_of_any_kind_with_its_surface_and_a_new_preset_keeps_them :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-collision"))) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored())
    core.add(&f.colliders,e,phys.collider_box({0.5,0.5,0.5}))
    destruct_test_step(f);destruct_test_step(f)
    made:=destruct_test_handle(f,e)
    surface:=core.edit(&f.colliders,e)
    surface.friction,surface.restitution=0.2,0.4
    destruct_test_step(f)
    handle:=destruct_test_handle(f,e)
    testing.expect(t,handle!=made,"a new surface makes it again")
    infos:[2]Piece_Info
    if !testing.expect_value(t,pieces(destruct_test_view(f),e,infos[:]),2) {return}
    solid:=phys.collision_filter(nil,phys.COLLIDER_DEFAULT)
    for piece in infos {
        shape:=&f.physics.world.shapes[base.handle_index(base.Handle(piece.shape))]
        testing.expect(t,shape.friction==0.2 && shape.restitution==0.4 && shape.filter==solid)
    }
    core.edit(&f.colliders,e).preset=phys.PRESET_TRIGGER
    destruct_test_step(f)
    trigger:=phys.collision_filter(nil,{preset=phys.PRESET_TRIGGER})
    testing.expect_value(t,destruct_test_handle(f,e),handle)
    _,_,_,filter,_:=phys.breakable_surface(core.ref(&f.physics),handle)
    testing.expect_value(t,filter,trigger)
    for piece in infos {testing.expect_value(t,f.physics.world.shapes[base.handle_index(base.Handle(piece.shape))].filter,trigger)}
    testing.expect_value(t,f.problems.count,0)
}

@(test)
a_destructible_that_cannot_be_made_names_its_entity_and_the_fix :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-problems"))) {return}
    defer destruct_test_destroy(f)
    cases:=[2]struct{problem,text:string}{{"destruct.pieces","raise pieces"},{"destruct.mesh","it has no Mesh_Renderer"}}
    many:=destruct_test_entity(f,destructible(pieces=1000))
    bare:=destruct_test_entity(f,authored())
    core.remove(&f.meshes,bare)
    destruct_test_step(f);destruct_test_step(f)
    for c,i in cases {
        e:=i==0?many:bare
        problem:=core.problem_find(&f.problems,e,c.problem)
        if !testing.expectf(t,problem!=nil,"%s is a problem of its own entity",c.problem) {continue}
        testing.expect(t,strings.contains(core.problem_text(problem),c.text),core.problem_text(problem))
        testing.expect(t,core.at(&f.states,core.row_of(&f.states,e)).failed)
    }
    // Given what it lacked, it is made.
    core.add(&f.meshes,bare,render.Mesh_Renderer{shape=.Cube})
    destruct_test_step(f);destruct_test_step(f)
    testing.expect(t,phys.breakable_valid(core.ref(&f.physics),destruct_test_handle(f,bare)))
}

@(test)
a_strain_asked_of_physics_in_a_volume_breaks_a_destructible_and_is_applied_as_its_events :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-strain-area"),pieces=4)) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    bodies:phys.Body_Requests;defer delete(bodies.queue.items)
    out:[4]Group_Info
    // A weakening reaches its bonds by the weight of the volume and lets nothing go.
    phys.strain_area(&bodies,volume.sphere(4),{},1,weakening=true,blend=1)
    testing.expect(t,phys.simulate(&f.physics,&bodies,&f.app.jobs,1.0/60,{}))
    destruct_test_step(f)
    if !testing.expect_value(t,len(f.events.applied.items),1) {return}
    applied:=f.events.applied.items[0]
    testing.expect(t,applied.entity==e && applied.record.kind==.Weaken && applied.record.radius==4 && applied.record.blend==1 && applied.record.strain==1)
    testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),1)
    // What breaks it is applied as one event, and every piece is a body of its own.
    phys.strain_area(&bodies,volume.sphere(4),{},1e6)
    testing.expect(t,phys.simulate(&f.physics,&bodies,&f.app.jobs,1.0/60,{}))
    destruct_test_step(f)
    testing.expect(t,len(f.events.applied.items)==1 && f.events.applied.items[0].record.kind==.Damage)
    testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),4)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
impact_damage_configuration_keeps_passive_clients_intact_and_explicit_server_damage_enabled :: proc(t:^testing.T) {
    for client in ([2]bool{false,true}) {
        f:=new(Destruct_Test)
        defer free(f)
        if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-impact-policy"))) {return}
        defer destruct_test_destroy(f)
        config:=authored();config.min_impact_speed,config.collapse=0,true
        testing.expect(t,config.impact_damage)
        f.authority.role=.Client if client else .Server
        e:=destruct_test_entity(f,config,gravity_scale=0)
        destruct_test_step(f);destruct_test_step(f)
        // Neither the hits nor its weight break it on a client, which is told both.
        made:=&f.physics.world.breakables[base.handle_index(base.Handle(destruct_test_handle(f,e)))]
        testing.expect(t,(.Collapses in made.flags) && (.Passive in made.flags)==client)
        ball:=phys.test_ball(&f.physics,{-.51,0,3},{0,0,-30})
        impacts:=0
        for _ in 0..<12 {
            phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
            impacts+=len(phys.breakable_events(core.ref(&f.physics)))
        }
        slowed,_:=phys.body_info(core.ref(&f.physics),ball)
        testing.expect(t,slowed.linear.z>-30)
        if client {testing.expect_value(t,impacts,0)} else {testing.expect(t,impacts>0)}
        config.impact_damage=false
        core.edit(&f.configs,e)^=config
        destruct_test_step(f);destruct_test_step(f)
        second:=phys.test_ball(&f.physics,{.51,0,3},{0,0,-30})
        for _ in 0..<12 {
            phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
            testing.expect_value(t,len(phys.breakable_events(core.ref(&f.physics))),0)
        }
        slowed,_=phys.body_info(core.ref(&f.physics),second)
        testing.expect(t,slowed.linear.z>-30)
        damage(&f.requests,e,{},4,1000)
        destruct_test_step(f)
        out:[4]Group_Info
        testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),1 if client else 2)
    }
}

// What comes off with a small share of the volume is debris: it has no entity, a moving body goes through it, and
// it leaves by itself; with a lifetime of 0 it stays.
@(test)
a_small_piece_that_comes_off_is_debris_without_an_entity :: proc(t:^testing.T) {
    for lifetime in ([2]f32{destructible().debris_lifetime,0}) {
        f:=new(Destruct_Test)
        defer free(f)
        if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-small-piece"),debris=true)) {return}
        defer destruct_test_destroy(f)
        config:=authored();config.debris_lifetime=lifetime
        e:=destruct_test_entity(f,config,gravity_scale=0)
        destruct_test_step(f);destruct_test_step(f)
        damage(&f.requests,e,{},4,1000);destruct_test_step(f)
        out:[4]Group_Info
        if !testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),3) {return}
        small:Group_Info
        for group in out[:3] {if group.center.x>1 {small=group}}
        testing.expect(t,small.debris && small.entity==core.NONE && small.expires==(lifetime>0))
        for b in entry_find(&f.cache,e).bodies {
            testing.expect_value(t,b.expire,b.debris && lifetime>0?f.tick+u64(small.remaining_ticks):max(u64))
        }
        ball:=phys.test_ball(&f.physics,small.center+{.2,0,2},{0,0,-20},radius=.1)
        for _ in 0..<12 {destruct_test_tick(f)}
        hit,_:=phys.body_info(core.ref(&f.physics),small.body)
        struck,_:=phys.body_info(core.ref(&f.physics),ball)
        testing.expectf(t,hit.linear=={} && struck.linear=={0,0,-20},"the piece goes at %v and the ball at %v",hit.linear,struck.linear)
        testing.expect_value(t,f.problems.count,0)
    }
}

// A wall that loses its base but for one end comes down where the server says: the wave its weight breaks is an event of the
// destructible like any other, and a client that is told it ends alike.
@(test)
a_destructible_that_loses_its_support_comes_down_on_both_ends :: proc(t:^testing.T) {
    ends:[2]^Destruct_Test
    entities:[2]core.Entity
    for &f,at in ends {
        f=new(Destruct_Test)
        folder:=base.test_folder(t,at==0?"destruct-weight-server":"destruct-weight-client")
        if !testing.expect(t,destruct_test_init(t,f,folder)) {return}
        phys.physics_state_free(&f.physics)
        if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        b:Fracture_Builder;fracture_builder_init(&b);defer fracture_builder_destroy(&b)
        cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube);geom.cube_build(&cube)
        for y in 0..<5 {for x in 0..<9 {fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{{f32(x)-4,f32(y),0},1,{1,1,1}},anchor=y==0)}}
        fracture_connect_proximity(&b,.01)
        testing.expect_value(t,fracture_save(fmt.tprintf("%s/wall.fracture",folder),&types,fracture_builder_desc(&b,{1,3})),asset.Error.None)
        testing.expect(t,host.assets_refresh(&f.assets,{"wall.fracture"}))
        f.authority.role=at==0?.Server:.Client
        config:=authored();config.fracture={1,3};config.collapse,config.impact_damage,config.brittleness=true,false,0
        entities[at]=destruct_test_entity(f,config)
        for _ in 0..<3 {destruct_test_tick(f)}
    }
    defer for f in ends {destruct_test_destroy(f);free(f)}
    for x in -4..<4 {damage(&ends[0].requests,entities[0],{f32(x),.5,0},.4,1000)}
    waves:=0
    for _ in 0..<40 {
        destruct_test_tick(ends[0])
        for item in ends[0].events.applied.items {
            waves+=int(item.record.kind==.Load)
            replay(&ends[1].requests,entities[1],item.record)
        }
        destruct_test_tick(ends[1])
    }
    checks:[2]u32
    for f,at in ends {checks[at]=phys.breakable_check(core.ref(&f.physics),destruct_test_handle(f,entities[at]))}
    st,_:=core.get(&ends[1].states,entities[1])
    testing.expectf(t,waves>0 && checks[0]==checks[1] && st.detached>5,"%d waves, %d pieces off the client, checks %v",waves,st.detached,checks)
}

// remove takes a body that came off out of the world, its entity with it; the destructible itself, or
// what is not the entity of such a body, is refused.
@(test)
removing_a_body_that_came_off_ends_its_entity_its_proxy_and_its_body :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-remove"))) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    testing.expect(t,!remove(&f.requests,core.read(&f.groups),e))
    testing.expect_value(t,len(f.requests.queue.items),0)
    damage(&f.requests,e,{},4,1000);destruct_test_step(f)
    out:[4]Group_Info
    testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),2)
    fragment:Group_Info
    for group in out[:2] {
        if group.group!=0 {fragment=group;continue}
        testing.expect(t,group.entity==e && !group.expires)
    }
    testing.expect(t,fragment.entity!=core.NONE && fragment.entity!=e && !fragment.debris)
    testing.expect(t,remove(&f.requests,core.read(&f.groups),fragment.entity))
    destruct_test_step(f)
    testing.expect(t,core.alive(&f.entities,e) && !core.alive(&f.entities,fragment.entity))
    _,standing:=phys.body_pose(core.ref(&f.physics),fragment.body)
    testing.expect(t,!standing)
    testing.expect_value(t,phys.body_of(core.ref(&f.physics),fragment.entity),phys.Body_Handle(0))
    testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),1)
    testing.expect(t,!remove(&f.requests,core.read(&f.groups),fragment.entity))
}

@(test)
the_fractures_one_end_applies_replay_alike_on_another :: proc(t:^testing.T) {
    a,b:=new(Destruct_Test),new(Destruct_Test)
    defer free(a);defer free(b)
    if !testing.expect(t,destruct_test_init(t,a,base.test_folder(t,"destruct-replay-server"))) {return}
    defer destruct_test_destroy(a)
    if !testing.expect(t,destruct_test_init(t,b,base.test_folder(t,"destruct-replay-client"))) {return}
    defer destruct_test_destroy(b)
    first:=destruct_test_entity(a,authored(),gravity_scale=0);second:=destruct_test_entity(b,authored(),gravity_scale=0)
    core.add(&a.ids,first,core.Id{42});core.add(&b.ids,second,core.Id{42})
    a.authority.role=.Server
    b.authority.role=.Client
    destruct_test_step(a);destruct_test_step(a);destruct_test_step(b);destruct_test_step(b)
    deliver :: proc(a,b:^Destruct_Test,to:core.Entity) {
        for item in a.events.applied.items {replay(&b.requests,to,item.record)}
    }
    damage(&a.requests,first,{},4,1000);destruct_test_step(a)
    deliver(a,b,second);destruct_test_step(b)
    server,client:[4]Group_Info
    testing.expect_value(t,groups(destruct_test_view(a),first,server[:]),2)
    testing.expect_value(t,groups(destruct_test_view(b),second,client[:]),2)
    detached_a,detached_b:Group_Info
    for group in server[:2] {if group.group!=0 {detached_a=group}}
    for group in client[:2] {if group.group!=0 {detached_b=group}}
    // Both ends give the entity of the body that came off the same Id.
    testing.expect(t,core.id_of(&a.ids,detached_a.entity)!=0 && core.id_of(&a.ids,detached_a.entity)==core.id_of(&b.ids,detached_b.entity))
    testing.expect(t,remove(&a.requests,core.read(&a.groups),detached_a.entity))
    destruct_test_step(a);deliver(a,b,second);destruct_test_step(b)
    testing.expect(t,!core.alive(&a.entities,detached_a.entity) && !core.alive(&b.entities,detached_b.entity))
    testing.expect_value(t,phys.breakable_check(core.ref(&a.physics),destruct_test_handle(a,first)),phys.breakable_check(core.ref(&b.physics),destruct_test_handle(b,second)))
    testing.expect_value(t,core.at(&a.states,core.row_of(&a.states,first)).sequence,u32(2))
    testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,second)).sequence,u32(2))
    for item in b.events.replayed.items {testing.expect(t,item.done)}
}

@(test)
authored_destruction_proxies_geometry_and_groups_survive_cache_recovery_offline :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-recover"))) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),core.Transform{{0,2,0},1,{1,1,1}},gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    initial:=destruct_test_handle(f,e)
    testing.expect(t,phys.body_of(core.ref(&f.physics),e)!=0)
    damage(&f.requests,e,{0,2,0},4,1000)
    destruct_test_step(f)
    out:[8]Group_Info
    testing.expect_value(t,groups(destruct_test_view(f),e,out[:]),2)
    for group in out[:2] {
        testing.expect_value(t,phys.body_of(core.ref(&f.physics),group.entity),group.body)
        testing.expect_value(t,phys.entity_of(core.ref(&f.physics),group.body),group.entity)
    }
    cut_geometry:geom.Mesh_Buffer;geom.mesh_buffer_init(&cut_geometry);defer geom.mesh_buffer_destroy(&cut_geometry)
    before:=phys.state_hash(core.ref(&f.physics))
    prepared_before:=entry_find(&f.cache,e).prepared
    f.physics.epoch+=1
    destruct_test_step(f)
    testing.expect_value(t,entry_find(&f.cache,e).prepared,prepared_before)
    testing.expect_value(t,destruct_test_handle(f,e),initial)
    testing.expect_value(t,phys.state_hash(core.ref(&f.physics)),before)
    after:[8]Group_Info
    testing.expect_value(t,groups(destruct_test_view(f),e,after[:]),2)
    for group,at in after[:2] {testing.expect_value(t,group.entity,out[at].entity)}
    info:[4]Piece_Info;testing.expect_value(t,pieces(destruct_test_view(f),e,info[:]),2)
    testing.expect(t,piece_geometry(core.ref(&f.cache),e,info[0].id,&cut_geometry))
    testing.expect_value(t,len(cut_geometry.indices),36)
    pieces_drawn_as_they_collide(t,f,e)
    transforms:core.Seen
    _=core.touched(&f.transforms,&transforms)
    destruct_test_step(f)
    testing.expect(t,!core.touched(&f.transforms,&transforms))
    core.remove(&f.configs,e);core.remove(&f.states,e);destruct_test_step(f)
    testing.expect_value(t,phys.body_of(core.ref(&f.physics),e),phys.Body_Handle(0))
    testing.expect_value(t,core.count(&f.groups),0)
    testing.expect_value(t,f.physics.world.body_count,i32(0))
}

@(test)
a_destructible_moves_as_its_rigid_body_says_and_a_new_one_makes_it_again :: proc(t:^testing.T) {
    f:=new(Destruct_Test);defer free(f);if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-rigid"),anchor_first=false)) {return};defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored())
    destruct_test_step(f);destruct_test_step(f)
    made:=destruct_test_handle(f,e)
    held,_:=phys.body_info(core.ref(&f.physics),phys.body_of(core.ref(&f.physics),e))
    testing.expect_value(t,held.type,phys.Body_Type.Dynamic)
    // A static one is static, and not only still: what comes off as debris touches static bodies alone.
    for type in ([2]phys.Body_Type{.Kinematic,.Static}) {
        rigid:=phys.RIGID_BODY_KINEMATIC;rigid.type=type
        core.add(&f.rigids,e,rigid)
        destruct_test_step(f)
        handle:=destruct_test_handle(f,e)
        testing.expect(t,handle!=made && phys.breakable_valid(core.ref(&f.physics),handle))
        held,_=phys.body_info(core.ref(&f.physics),phys.body_of(core.ref(&f.physics),e))
        testing.expect_value(t,held.type,type)
        made=handle
    }
}

@(test)
rejected_authored_destruction_does_not_leave_root_or_fragment_proxies :: proc(t:^testing.T) {
    f:=new(Destruct_Test);defer free(f);if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-budget"),1)) {return};defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored())
    destruct_test_step(f)
    testing.expect(t,core.at(&f.states,core.row_of(&f.states,e)).waiting)
    destruct_test_step(f)
    testing.expect(t,core.at(&f.states,core.row_of(&f.states,e)).failed)
    testing.expect_value(t,phys.body_of(core.ref(&f.physics),e),phys.Body_Handle(0))
    testing.expect_value(t,core.count(&f.groups),0)
    testing.expect_value(t,f.physics.world.body_count,i32(0))
    testing.expect_value(t,f.physics.world.shape_count,i32(0))
}

@(test)
damage_requested_before_the_first_tick_waits_for_an_authored_body_then_applies_once :: proc(t:^testing.T) {
    f:=new(Destruct_Test);defer free(f);if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-initial-intent"))) {return};defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    damage(&f.requests,e,{},4,1000)
    destruct_test_step(f)
    testing.expect_value(t,len(f.requests.waiting.items),1)
    testing.expect_value(t,core.at(&f.states,core.row_of(&f.states,e)).revision,u32(0))
    destruct_test_step(f)
    testing.expect_value(t,len(f.requests.waiting.items),0)
    testing.expect(t,core.at(&f.states,core.row_of(&f.states,e)).revision>0)
    revision:=core.at(&f.states,core.row_of(&f.states,e)).revision
    destruct_test_step(f)
    testing.expect_value(t,core.at(&f.states,core.row_of(&f.states,e)).revision,revision)
}

// Each cut of a body that came off keeps its entity, and its pieces are drawn as they collide: each cut
// makes the meshes of its two halves alone.
@(test)
successive_cuts_keep_detached_proxies_and_draw_every_piece :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-repeated-cuts"))) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    damage(&f.requests,e,{},4,1000);destruct_test_step(f)
    poses:[16]Group_Info
    testing.expect_value(t,groups(destruct_test_view(f),e,poses[:]),2)
    target:Group_Info
    for pose in poses[:2] {if pose.group!=0 {target=pose}}
    generated:=f.assets.stats.generated
    testing.expect_value(t,generated,2)
    for pass in 0..<3 {
        pieces_out:[16]Piece_Info
        count:=min(pieces(destruct_test_view(f),e,pieces_out[:]),len(pieces_out))
        point:[3]f32
        found:=false
        for piece in pieces_out[:count] {
            if piece.body!=target.body {continue}
            pose,_:=phys.body_pose(core.ref(&f.physics),target.body)
            point=pose.p+mm.quat_rotate(pose.q,piece.center);found=true;break
        }
        if !testing.expect(t,found,"the original detached proxy still owns a live piece") {return}
        slice(&f.requests,target.entity,point,{0,1,0})
        destruct_test_step(f)
        phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
        destruct_test_step(f)
        testing.expect(t,core.alive(&f.entities,target.entity))
        testing.expect_value(t,phys.body_of(core.ref(&f.physics),target.entity),target.body)
        testing.expect_value(t,groups(destruct_test_view(f),e,poses[:]),3+pass)
        testing.expect_value(t,core.count(&f.groups),2+pass)
        testing.expect_value(t,f.assets.stats.generated,generated+2*(pass+1))
        pieces_drawn_as_they_collide(t,f,e)
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
root_slice_requests_preserve_previous_groups_and_volume_across_ticks :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-root-repeated-cuts"),hulls=32,anchor_first=false)) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    live_volume :: proc(f:^Destruct_Test,e:core.Entity) -> (volume:f32) {
        held:[64]Piece_Info
        count:=min(pieces(destruct_test_view(f),e,held[:]),len(held))
        for piece in held[:count] {
            if piece.body!=0 {volume+=piece.volume}
        }
        return
    }
    whole:=live_volume(f,e)
    previous:[16]Group_Info
    previous_count:=min(groups(destruct_test_view(f),e,previous[:]),len(previous))
    for pass in 0..<3 {
        pieces_out:[32]Piece_Info
        count:=min(pieces(destruct_test_view(f),e,pieces_out[:]),len(pieces_out))
        point:[3]f32
        for piece in pieces_out[:count] {
            if piece.body==0 {continue}
            pose,_:=phys.body_pose(core.ref(&f.physics),piece.body)
            point=pose.p+mm.quat_rotate(pose.q,piece.center);break
        }
        slice(&f.requests,e,point,pass%2==0?[3]f32{0,1,0}:{1,0,0})
        destruct_test_step(f)
        phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
        destruct_test_step(f)
        for group in previous[:previous_count] {
            testing.expect(t,core.alive(&f.entities,group.entity))
            testing.expect_value(t,phys.body_of(core.ref(&f.physics),group.entity),group.body)
        }
        testing.expect(t,abs(live_volume(f,e)-whole)<5e-6,"successive root cuts preserve all live volume")
        previous_count=min(groups(destruct_test_view(f),e,previous[:]),len(previous))
        testing.expect(t,previous_count>=pass+2)
        pieces_drawn_as_they_collide(t,f,e)
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
a_cut_the_simulation_has_no_room_for_names_the_capacity_to_raise :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-cut-capacity"),hulls=3)) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    slice(&f.requests,e,{-.51,0,0},{1,0,0})
    destruct_test_step(f)
    testing.expect_value(t,phys.breakable_revision(core.ref(&f.physics),destruct_test_handle(f,e)),u32(0))
    problem:=core.problem_find(&f.problems,e,"destruct.capacity")
    if !testing.expect(t,problem!=nil,"the refused cut is a problem of its destructible") {return}
    testing.expect(t,strings.contains(core.problem_text(problem),"raise Physics_Settings.hulls"),core.problem_text(problem))
}

// A world without settings holds every breakable and piece it advertises: as many destructibles as
// breakables, with their default pieces or with all the pieces there are, and the hulls of the colliders
// are still free.
@(test)
the_default_capacities_hold_every_destructible_they_advertise :: proc(t:^testing.T) {
    default:=phys.settings_capacities({})
    each:=int(default.pieces/default.breakables)
    for config in ([2]Destructible{destructible(),authored()}) {
        f:=new(Destruct_Test)
        defer free(f)
        if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-default-capacity"),pieces=each)) {return}
        defer destruct_test_destroy(f)
        phys.physics_state_free(&f.physics)
        if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
        for i in 0..<default.breakables {
            pose:=core.TRANSFORM_IDENTITY;pose.position={0,f32(i)*2,0}
            destruct_test_entity(f,config,pose)
        }
        made:=0
        for tick:=0;tick<400 && made<int(default.breakables) && f.problems.count==0;tick+=1 {
            destruct_test_step(f)
            made=0
            for row in 0..<core.count(&f.states) {made+=int(core.at(&f.states,row).handle!={})}
        }
        testing.expect_value(t,made,int(default.breakables))
        testing.expectf(t,f.problems.count==0,"%s",core.problem_text(&f.problems.entries[0]))
        w:=&f.physics.world
        if config.fracture!={} {testing.expect_value(t,w.piece_count,default.pieces)}
        testing.expect(t,len(w.hulls)-int(w.piece_count)>=256,"the colliders keep their hulls")
    }
}

@(test)
impacts_lost_for_lack_of_events_name_the_setting_to_raise :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-lost-events"),anchor_first=false,events=1)) {return}
    defer destruct_test_destroy(f)
    // One wall falls on the other: their hit is one event of the step, and damages both.
    walls:[2]core.Entity
    for &wall,i in walls {
        pose:=core.TRANSFORM_IDENTITY;pose.position={0,f32(i)*1.5,0}
        config:=authored();config.min_impact_speed=0
        wall=destruct_test_entity(f,config,pose,gravity_scale=f32(i))
    }
    destruct_test_step(f);destruct_test_step(f)
    for _ in 0..<40 {
        destruct_test_tick(f)
        for wall in walls {
            if problem:=core.problem_find(&f.problems,wall,"destruct.events");problem!=nil {
                st,_:=core.get(&f.states,wall)
                testing.expect(t,resync_version(core.ref(&f.physics),st)>0)
                testing.expect(t,strings.contains(core.problem_text(problem),"raise events"),core.problem_text(problem))
                return
            }
        }
    }
    testing.expect(t,false,"an impact that did not fit was not reported")
}

// The entity of a body that comes off stands at the center of mass of its pieces, with the axes of the
// body, and is the proxy of that body there; debris has none. Group_Info tells that center.
@(test)
the_entity_of_a_body_that_came_off_stands_at_the_center_of_mass_of_its_pieces :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-centers"),pieces=3,debris=true)) {return}
    defer destruct_test_destroy(f)
    turned:=core.Transform{{1,2,3},mm.quat_axis_angle(linalg.normalize([3]f32{1,1,0}),0.7),{1,1,1}}
    e:=destruct_test_entity(f,authored(),turned,gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    // Every bond breaks: each piece is a body, and the small one is debris.
    damage(&f.requests,e,{1,2,3},4,1000)
    destruct_test_step(f)
    out:[8]Group_Info
    count:=groups(destruct_test_view(f),e,out[:])
    if !testing.expect_value(t,count,4) {return}
    infos:[8]Piece_Info
    listed:=min(pieces(destruct_test_view(f),e,infos[:]),len(infos))
    entities,debris:=0,0
    for group in out[:count] {
        body,_:=phys.body_pose(core.ref(&f.physics),group.body)
        center:[3]f32
        volume:f32
        for piece in infos[:listed] {
            if piece.body!=group.body {continue}
            center+=piece.center*piece.volume
            volume+=piece.volume
        }
        center/=volume
        at:=body.p+mm.quat_rotate(body.q,center)
        testing.expectf(t,linalg.length(group.center-at)<1e-4,"group %v tells its center at %v, not %v",group.group,group.center,at)
        if group.debris {
            debris+=1
            testing.expect(t,group.entity==core.NONE && group.expires)
            continue
        }
        if group.group==0 {
            testing.expect(t,group.entity==e)
            continue
        }
        entities+=1
        pose,placed:=core.get(&f.transforms,group.entity)
        testing.expectf(t,placed && linalg.length(pose.position-at)<1e-4 && abs(linalg.dot(pose.rotation,body.q))>1-1e-5,"group %v stands at %v, not at the center of mass of its pieces %v",group.group,pose.position,at)
        testing.expect_value(t,phys.body_of(core.ref(&f.physics),group.entity),group.body)
    }
    testing.expect(t,entities==2 && debris==1,"two bodies with an entity, and the debris without")
    testing.expect_value(t,core.count(&f.groups),2)
    pieces_drawn_as_they_collide(t,f,e)
    testing.expect_value(t,f.problems.count,0)
}

// Records of the impacts one step applied together on a destructible, the hits of two balls on two of its
// pieces, replayed on another end, are applied together there too (physics.break_strains): they give the
// check of the source. Applied one by one, each after the regroup of the one before, they do not.
@(test)
the_impacts_of_one_tick_replay_together_as_the_step_applied_them :: proc(t:^testing.T) {
    a,b,c:=new(Destruct_Test),new(Destruct_Test),new(Destruct_Test)
    defer free(a);defer free(b);defer free(c)
    if !testing.expect(t,destruct_test_init(t,a,base.test_folder(t,"destruct-impacts-source"),pieces=5,anchor_first=false)) {return}
    defer destruct_test_destroy(a)
    if !testing.expect(t,destruct_test_init(t,b,base.test_folder(t,"destruct-impacts-replay"),pieces=5,anchor_first=false)) {return}
    defer destruct_test_destroy(b)
    if !testing.expect(t,destruct_test_init(t,c,base.test_folder(t,"destruct-impacts-apart"),pieces=5,anchor_first=false)) {return}
    defer destruct_test_destroy(c)
    config:=authored();config.brittleness=0
    ends:=[3]^Destruct_Test{a,b,c}
    es:[3]core.Entity
    b.authority.role=.Client
    for f,i in ends {
        es[i]=destruct_test_entity(f,config,gravity_scale=0)
        destruct_test_step(f);destruct_test_step(f)
    }
    // Two balls on the second and the fourth of five cubes, in the same step: together they split it once;
    // one by one, the first hit splits it and the second splits again a body that had just come off.
    for x in ([2]f32{-1.02,1.02}) {phys.test_ball(&a.physics,{x,1.5,0},{0,-30,0},radius=0.8)}
    records:[dynamic]Fracture_Record
    defer delete(records)
    for _ in 0..<30 {
        destruct_test_tick(a)
        for item in a.events.applied.items {
            if item.entity==es[0] && item.record.kind==.Impact {append(&records,item.record)}
        }
        if len(records)>0 {break}
    }
    if !testing.expectf(t,len(records)>=2,"the balls hit it in one step: %v",records[:]) {return}
    tick:=records[0].tick
    hit:=map[u32]bool{}
    defer delete(hit)
    for record in records {
        testing.expect_value(t,record.tick,tick)
        hit[record.piece]=true
    }
    testing.expect(t,len(hit)>=2,"two pieces are hit")
    source:=phys.breakable_check(core.ref(&a.physics),destruct_test_handle(a,es[0]))
    testing.expect(t,phys.breakable_revision(core.ref(&a.physics),destruct_test_handle(a,es[0]))!=0,"the hits broke it")
    // Replayed: the impacts of the tick go together.
    for record in records {replay(&b.requests,es[1],record)}
    destruct_test_step(b)
    testing.expect_value(t,len(b.events.replayed.items),len(records))
    for item in b.events.replayed.items {testing.expect(t,item.done && item.check==source)}
    testing.expect_value(t,phys.breakable_check(core.ref(&b.physics),destruct_test_handle(b,es[1])),source)
    // One by one, from the frames of their bodies as events_replay takes them.
    handle:=destruct_test_handle(c,es[2])
    for record in records {
        infos:[16]Piece_Info
        count:=min(phys.breakable_pieces(core.ref(&c.physics),handle,infos[:]),len(infos))
        if !testing.expect(t,int(record.piece)<count) {return}
        piece:=infos[record.piece]
        frame,_:=phys.body_pose(core.ref(&c.physics),piece.body)
        event:=phys.Break_Event{breakable=handle,piece=piece.id,kind=record.kind,region={radius=record.radius,half_extents=record.half_extents,blend=record.blend},strain=record.strain}
        event.point=frame.p+mm.quat_rotate(frame.q,record.point)
        event.vector=mm.quat_rotate(frame.q,record.vector)
        event.rotation=frame.q*record.rotation
        phys.break_apply(&c.physics,event)
    }
    // Without brittleness each hit breaks the bonds of its own cube alone: one by one, the groups are named otherwise.
    testing.expect(t,phys.breakable_check(core.ref(&c.physics),handle)!=source,"impacts applied apart break it otherwise")
}

// Several damages of one tick on a destructible already in pieces, asked of it and of a body that came off, go
// through it once: one version of its state. A cut between them parts them in two, and a volume that strains it in
// the step of the tick is apart. Told in the records, the other end applies them alike and gives the same check.
@(test)
the_damage_asked_in_one_tick_applies_at_once_and_replays_alike :: proc(t:^testing.T) {
    for case_ in ([3]struct{cut,area:bool,batches:int}{{false,false,1},{true,false,3},{false,true,2}}) {
        a,b:=new(Destruct_Test),new(Destruct_Test)
        defer free(a);defer free(b)
        if !testing.expect(t,destruct_test_init(t,a,base.test_folder(t,"destruct-batch-source"),pieces=10,hulls=32,anchor_first=false)) {return}
        defer destruct_test_destroy(a)
        if !testing.expect(t,destruct_test_init(t,b,base.test_folder(t,"destruct-batch-replay"),pieces=10,hulls=32,anchor_first=false)) {return}
        defer destruct_test_destroy(b)
        b.authority.role=.Client
        config:=authored();config.brittleness=0
        es:[2]core.Entity
        for f,i in ([2]^Destruct_Test{a,b}) {
            es[i]=destruct_test_entity(f,config,gravity_scale=0)
            destruct_test_step(f);destruct_test_step(f)
        }
        tell :: proc(t:^testing.T,a,b:^Destruct_Test,from,to:core.Entity) -> (batches:int) {
            last:=max(u32)
            for item in a.events.applied.items {
                if item.record.batch!=last {batches+=1}
                last=item.record.batch
                replay(&b.requests,to,item.record)
            }
            destruct_test_tick(b)
            for item in b.events.replayed.items {testing.expect(t,item.done)}
            testing.expect_value(t,phys.breakable_check(core.ref(&b.physics),destruct_test_handle(b,to)),phys.breakable_check(core.ref(&a.physics),destruct_test_handle(a,from)))
            return
        }
        // In two halves of five cubes first.
        damage(&a.requests,es[0],{0,0,0},.3,100);destruct_test_tick(a)
        testing.expect_value(t,tell(t,a,b,es[0],es[1]),1)
        out:[2]Group_Info
        if !testing.expect_value(t,groups(destruct_test_view(a),es[0],out[:]),2) {return}
        half:=out[0].group!=0?out[0]:out[1]
        version:=state_version(destruct_test_view(a),es[0])
        damage(&a.requests,es[0],{-2.04,0,0},1.2,30,{0,40,0})
        damage(&a.requests,half.entity,half.center,.8,30,{0,0,40})
        if case_.cut {slice(&a.requests,es[0],{-4.6,0,0},{1,0,0})}
        damage(&a.requests,es[0],{0,0,0},9,15,{10,0,0})
        bodies:phys.Body_Requests;defer delete(bodies.queue.items)
        if case_.area {phys.strain_area(&bodies,volume.sphere(1),{position={3.5,0,0}},20)}
        phys.simulate(&a.physics,&bodies,&a.app.jobs,1.0/60)
        destruct_test_step(a)
        testing.expect(t,len(a.events.applied.items)>=4)
        testing.expect_value(t,state_version(destruct_test_view(a),es[0])-version,u32(case_.batches))
        testing.expect_value(t,tell(t,a,b,es[0],es[1]),case_.batches)
        testing.expect(t,groups(destruct_test_view(a),es[0],nil)>4 && a.problems.count==0 && b.problems.count==0)
    }
}

// Damage is a speed: two destructibles of the same pieces, one of 0.3 kg and one of 1500 kg, dropped from
// the same height both break or both stay whole, whatever that height, below or above what min_impact_speed
// and the strength of their bonds let through.
@(test)
a_light_and_a_heavy_destructible_dropped_from_the_same_height_break_alike :: proc(t:^testing.T) {
    GRAVITY :: 9.81
    speeds:=[?]f32{2,5,8,11,14,18,24,32}
    broke:[len(speeds)][2]bool
    for speed,s in speeds {
        for mass,m in ([2]f32{0.3,1500}) {
            f:=new(Destruct_Test)
            defer free(f)
            if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,fmt.tprintf("destruct-landing-%v-%v",s,m)),anchor_first=false)) {return}
            defer destruct_test_destroy(f)
            floor,made:=phys.owned_body_create(&f.physics,{owner=1},{0,-0.5,0},1)
            if !testing.expect(t,made==.None && phys.owned_shape_create(&f.physics,nil,floor,{collider=phys.collider_box({20,0.5,20}),rotation=1})!={}) {return}
            // Its bottom lands at speed.
            pose:=core.TRANSFORM_IDENTITY;pose.position.y=0.5+speed*speed/(2*GRAVITY)
            e:=destruct_test_entity(f,authored(),pose)
            // The two pieces are 2 m3.
            collider:=phys.COLLIDER_DEFAULT;collider.density=mass/2
            core.add(&f.colliders,e,collider)
            destruct_test_step(f);destruct_test_step(f)
            info,found:=phys.body_info(core.ref(&f.physics),phys.breakable_body(core.ref(&f.physics),destruct_test_handle(f,e)))
            if !testing.expect(t,found && abs(info.mass-mass)<1e-3*mass,"made at its mass") {return}
            for _ in 0..<int(speed/GRAVITY*60)+30 {destruct_test_tick(f)}
            broke[s][m]=phys.breakable_revision(core.ref(&f.physics),destruct_test_handle(f,e))!=0
        }
    }
    some,none:=false,false
    for outcome,s in broke {
        testing.expectf(t,outcome[0]==outcome[1],"landing at %v m/s the light one broke %v and the heavy one %v",speeds[s],outcome[0],outcome[1])
        some||=outcome[1]
        none||=!outcome[1]
    }
    testing.expect(t,some && none,"the heights reach from whole to broken")
}

// What a recording of a destructible keeps of a tick: the state it had then, and its poses.
@(private="file")
Recorded_Tick :: struct {
    state:int,
    poses:[8]Group_Pose,
    count:int,
}

@(private="file")
Shown_Group :: struct {entity:core.Entity,group:u32}

@(private="file")
shown_groups :: proc(f:^Destruct_Test,owner:core.Entity,out:[]Shown_Group) -> int {
    count:=0
    for row in 0..<core.count(&f.groups) {
        group:=f.groups.values[row]
        if group.owner!=owner || !core.alive(&f.entities,f.groups.entities[row]) {continue}
        out[count]={f.groups.entities[row],group.group}
        count+=1
    }
    return count
}

@(test)
a_recording_of_a_destructible_plays_back_tick_by_tick_in_place_and_goes_on_when_let_go :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-playback"),pieces=3,debris=true)) {return}
    defer destruct_test_destroy(f)
    config:=authored();config.debris_lifetime=0.1
    e:=destruct_test_entity(f,config)
    view:=destruct_test_view(f)
    destruct_test_tick(f);destruct_test_tick(f)
    // Recorded: a state each time it changes, with the debris, and the poses of every tick.
    states:[dynamic][]u8
    defer {
        for state in states {delete(state)}
        delete(states)
    }
    ticks:[dynamic]Recorded_Tick
    defer delete(ticks)
    version:u32
    for at in 0..<24 {
        if at==3 {damage(&f.requests,e,{},4,1000)}
        destruct_test_tick(f)
        if now:=state_version(view,e);len(states)==0 || now!=version {
            version=now
            state:=make([]u8,state_size(view,e))
            testing.expect_value(t,state_write(view,e,state,true),len(state))
            append(&states,state)
        }
        recorded:=Recorded_Tick{state=len(states)-1}
        recorded.count=poses(view,e,recorded.poses[:])
        append(&ticks,recorded)
    }
    shown:[8]Shown_Group
    if !testing.expect(t,len(states)>=3,"recorded as created, broken and with its debris expired") {return}
    // The two bodies that came off that are not debris.
    testing.expect_value(t,shown_groups(f,e,shown[:]),2)
    // Back, tick by tick, held: each state where it changed, the poses every tick.
    current,came_back,debris_before:=-1,0,0
    for k:=len(ticks)-1;k>=0;k-=1 {
        recorded:=&ticks[k]
        before:[8]Shown_Group
        had:=shown_groups(f,e,before[:])
        restated:=recorded.state!=current
        if restated {state_replay(&f.requests,e,states[recorded.state])}
        current=recorded.state
        poses_replay(&f.requests,e,recorded.poses[:recorded.count],hold=true)
        destruct_test_tick(f)
        for item in f.events.replayed.items {testing.expect(t,item.done,"a state applies in the tick it is asked")}
        testing.expect_value(t,len(f.events.fractured.items),0)
        now:[8]Group_Pose
        if !testing.expect_value(t,poses(view,e,now[:]),recorded.count) {return}
        for pose,at in now[:recorded.count] {
            testing.expectf(t,pose.group==recorded.poses[at].group && linalg.length(pose.position-recorded.poses[at].position)<1e-5,"tick %v: group %v is where it was",k,pose.group)
        }
        count:=shown_groups(f,e,shown[:])
        for group in shown[:count] {
            // A group whose pieces did not change keeps its entity.
            for old in before[:had] {
                if old.entity==group.entity {testing.expect(t,old.group==group.group)}
            }
        }
        // Debris that comes back is where its pose is from its first tick.
        infos:[8]Group_Info
        listed:=min(groups(view,e,infos[:]),len(infos))
        debris:=0
        for info in infos[:listed] {
            if !info.debris {continue}
            debris+=1
            for pose in recorded.poses[:recorded.count] {
                if pose.group==info.group {testing.expectf(t,linalg.length(info.rotation-pose.rotation)<1e-5 || linalg.length(info.rotation+pose.rotation)<1e-5,"tick %v: debris %v comes back turned as it was",k,info.group)}
            }
        }
        if debris>debris_before {came_back+=1}
        debris_before=debris
        if !restated {testing.expect(t,count==had,"poses alone make and end no group")}
        // Let go in the air, a tick after the break: it falls from there with its velocity, and its debris expires again.
        if k!=5 {continue}
        flying:=recorded.poses[1]
        poses_replay(&f.requests,e,recorded.poses[:recorded.count],hold=false)
        destruct_test_tick(f)
        handle:=destruct_test_handle(f,e)
        body:phys.Body_Handle
        pieces:[8]Piece_Info
        for piece in pieces[:phys.breakable_pieces(view.physics,handle,pieces[:])] {
            if piece.group==flying.group {body=piece.body}
        }
        info,found:=phys.body_info(view.physics,body)
        if !testing.expect(t,found,"the group let go is there") {return}
        testing.expect(t,info.linear==flying.linear && info.awake,"it is let go with the velocity it had")
        destruct_test_tick(f)
        info,_=phys.body_info(view.physics,body)
        testing.expect(t,info.pose.position.y<flying.position.y && info.linear.y<flying.linear.y,"it falls from where it was let go")
        for _ in 0..<11 {destruct_test_tick(f)}
        testing.expect_value(t,shown_groups(f,e,shown[:]),2)
        debris_before=0
        for info in infos[:min(groups(view,e,infos[:]),len(infos))] {debris_before+=int(info.debris)}
        testing.expect_value(t,debris_before,0)
        current=-1
    }
    testing.expect(t,came_back>=2,"the expired debris came back twice")
    // As created again: drawn by its own mesh, no group.
    st:=core.at(&f.states,core.row_of(&f.states,e))
    testing.expect(t,st.revision==0 && !st.broken && !core.has(&f.elsewhere,e))
    testing.expect_value(t,shown_groups(f,e,shown[:]),0)
    testing.expect_value(t,f.problems.count,0)
}

// A state that undoes a cut and makes another one in the same piece slots, as a server that corrects a
// misprediction does, draws each piece as it collides: the halves keep their ids, not their geometry, and
// each gets the geometry of the cut that made it.
@(test)
a_state_that_cuts_again_into_the_same_slots_draws_each_piece_as_it_collides :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-recut"),anchor_first=false)) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),gravity_scale=0)
    view:=destruct_test_view(f)
    destruct_test_step(f);destruct_test_step(f)
    cut :: proc(f:^Destruct_Test,e:core.Entity,x:f32) {
        slice(&f.requests,e,{x,0,0},{1,0,0})
        destruct_test_tick(f)
        destruct_test_tick(f)
    }
    whole:=make([]u8,state_size(view,e))
    defer delete(whole)
    testing.expect_value(t,state_write(view,e,whole),len(whole))
    cut(f,e,0.7)
    first:[4]Shown_Group
    first_count:=shown_groups(f,e,first[:])
    pieces_drawn_as_they_collide(t,f,e)
    cut_state:=make([]u8,state_size(view,e))
    defer delete(cut_state)
    testing.expect_value(t,state_write(view,e,cut_state),len(cut_state))
    // Whole again, then cut elsewhere: the halves take the slots of the first ones.
    state_replay(&f.requests,e,whole)
    destruct_test_tick(f)
    cut(f,e,0.3)
    pieces_drawn_as_they_collide(t,f,e)
    other:[4]Shown_Group
    other_count:=shown_groups(f,e,other[:])
    // The first cut again, in place: the groups keep their entities.
    state_replay(&f.requests,e,cut_state)
    destruct_test_tick(f)
    now:[4]Shown_Group
    if !testing.expect(t,first_count>=1 && other_count==first_count && shown_groups(f,e,now[:])==first_count,"each cut leaves the same groups") {return}
    for group in now[:first_count] {
        for was in other[:other_count] {
            if was.group==group.group {testing.expect(t,was.entity==group.entity,"a group both cuts have keeps its entity")}
        }
    }
    pieces_drawn_as_they_collide(t,f,e)
    testing.expect_value(t,f.problems.count,0)
}

// The fade of the debris of a destructible, as the frames until the next tick draw it.
@(private="file")
debris_fade :: proc(f:^Destruct_Test,e:core.Entity) -> (fade:f32,found:bool) {
    entry:=entry_find(&f.cache,e)
    if entry==nil {return}
    for b in entry.bodies {
        if b.debris {return b.fade[1],true}
    }
    return
}

// Debris lives as long as what is replayed says: poses held from a tick when it had more life, or a state
// that gives it more, bring it back to full, not left fading to its old end.
@(test)
debris_given_more_life_by_a_replay_is_drawn_whole_again :: proc(t:^testing.T) {
    for by_state in ([2]bool{false,true}) {
        f:=new(Destruct_Test)
        defer free(f)
        if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,fmt.tprintf("destruct-debris-life-%v",by_state)),pieces=3,debris=true)) {return}
        defer destruct_test_destroy(f)
        config:=authored();config.debris_lifetime=0.6
        e:=destruct_test_entity(f,config,gravity_scale=0)
        view:=destruct_test_view(f)
        destruct_test_tick(f);destruct_test_tick(f)
        damage(&f.requests,e,{},4,1000)
        destruct_test_tick(f)
        recorded:[8]Group_Pose
        count:=min(poses(view,e,recorded[:]),len(recorded))
        state:=make([]u8,state_size(view,e))
        defer delete(state)
        testing.expect_value(t,state_write(view,e,state,true),len(state))
        for _ in 0..<30 {destruct_test_tick(f)}
        fading,_:=debris_fade(f,e)
        if !testing.expectf(t,fading>0 && fading<1,"by state %v: the debris fades near its end: %v",by_state,fading) {continue}
        if by_state {state_replay(&f.requests,e,state)} else {poses_replay(&f.requests,e,recorded[:count],hold=true)}
        destruct_test_tick(f)
        fade,found:=debris_fade(f,e)
        testing.expectf(t,found && fade==1,"by state %v: the debris given its life back fades %v",by_state,fade)
        testing.expect_value(t,f.problems.count,0)
    }
}

// The entities of the groups a destructible owns, alive.
@(private="file")
groups_alive :: proc(f:^Destruct_Test,owner:core.Entity) -> int {
    count:=0
    for row in 0..<core.count(&f.groups) {
        if f.groups.values[row].owner==owner && core.alive(&f.entities,f.groups.entities[row]) {count+=1}
    }
    return count
}

// A broken destructible of two pieces, with the entity of the body that came off, and the state it had
// whole, which the caller deletes.
@(private="file")
broken_test :: proc(t:^testing.T,f:^Destruct_Test,name:string) -> (e:core.Entity,whole:[]u8,ok:bool) {
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,name))) {return}
    e=destruct_test_entity(f,authored(),gravity_scale=0)
    destruct_test_step(f);destruct_test_step(f)
    view:=destruct_test_view(f)
    whole=make([]u8,state_size(view,e))
    if !testing.expect_value(t,state_write(view,e,whole),len(whole)) {return}
    damage(&f.requests,e,{},4,1000)
    destruct_test_tick(f)
    return e,whole,testing.expect(t,groups_alive(f,e)==1 && core.has(&f.elsewhere,e),"broken, with the entity of a group")
}

// Editing a Destructible in play makes it again only when that says what its pieces are. Anything else the broken one
// takes as it is, its bodies and their entities where they were: how it breaks from then on, and how long the debris
// it has lasts.
@(test)
only_what_its_pieces_are_of_makes_a_destructible_again :: proc(t:^testing.T) {
    Case :: struct {what:string,edit:proc(d:^Destructible),again:bool,ticks:int,debris:enum u8 {Lasts,Stays,Gone}}
    for c in ([]Case{
        {what="strength",edit=proc(d:^Destructible) {d.strength=3}},
        {what="impact_damage",edit=proc(d:^Destructible) {d.impact_damage=false}},
        {what="min_impact_speed",edit=proc(d:^Destructible) {d.min_impact_speed=9}},
        {what="brittleness",edit=proc(d:^Destructible) {d.brittleness=1}},
        {what="collapse",edit=proc(d:^Destructible) {d.collapse=true}},
        {what="interior",edit=proc(d:^Destructible) {d.interior={7,7}}},
        {what="debris_lifetime 0",edit=proc(d:^Destructible) {d.debris_lifetime=0},debris=.Stays},
        {what="debris_lifetime short",edit=proc(d:^Destructible) {d.debris_lifetime=.1},ticks=40,debris=.Gone},
        {what="seed",edit=proc(d:^Destructible) {d.seed=9},again=true},
        {what="pieces",edit=proc(d:^Destructible) {d.pieces=5},again=true},
        {what="pattern",edit=proc(d:^Destructible) {d.pattern=Destruct_Pattern(1)},again=true},
        {what="anchored",edit=proc(d:^Destructible) {d.anchored=true},again=true},
        {what="fracture",edit=proc(d:^Destructible) {d.fracture={}},again=true},
    }) {
        f:=new(Destruct_Test)
        defer free(f)
        if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-tune"),hulls=32,debris=true)) {return}
        defer destruct_test_destroy(f)
        e:=destruct_test_entity(f,authored(),gravity_scale=0)
        destruct_test_tick(f);destruct_test_tick(f)
        damage(&f.requests,e,{},4,1000)
        destruct_test_tick(f)
        made:=destruct_test_handle(f,e)
        before,after:[4]Group_Info
        if !testing.expect_value(t,groups(destruct_test_view(f),e,before[:]),3) {return}
        c.edit(core.edit(&f.configs,e))
        config,_:=core.get(&f.configs,e)
        for _ in 0..<max(c.ticks,4) {destruct_test_tick(f)}
        handle:=destruct_test_handle(f,e)
        st,_:=core.get(&f.states,e)
        testing.expectf(t,(handle!=made)==c.again && phys.breakable_valid(core.ref(&f.physics),handle) && st.broken!=c.again,"%s: made again %v, broken %v",c.what,handle!=made,st.broken)
        testing.expectf(t,f.problems.count==0,"%s: %d problems",c.what,f.problems.count)
        if c.again {continue}
        d:=&f.physics.world.breakables[base.handle_index(base.Handle(handle))]
        testing.expectf(t,d.strength==config.strength && d.min_impact_speed==config.min_impact_speed && d.brittleness==config.brittleness &&
            (.Impact_Damage in d.flags)==config.impact_damage && (.Collapses in d.flags)==config.collapse && entry_find(&f.cache,e).interior==config.interior,"%s: the broken one did not take it",c.what)
        testing.expectf(t,(f.physics.world.hit_shapes>0)==config.impact_damage,"%s: %d shapes raise hits",c.what,f.physics.world.hit_shapes)
        count:=groups(destruct_test_view(f),e,after[:])
        testing.expectf(t,count==(2 if c.debris==.Gone else 3),"%s: %d groups",c.what,count)
        for group in before {
            if group.debris || group.body==0 {continue}
            stays:=false
            for now in after[:count] {stays||=now.body==group.body && now.entity==group.entity}
            testing.expectf(t,stays,"%s: group %d is another",c.what,group.group)
        }
        for b in entry_find(&f.cache,e).bodies {
            if b.debris {testing.expectf(t,(b.expire==max(u64))==(c.debris==.Stays),"%s: its debris is drawn until %d",c.what,b.expire)}
        }
    }
}

// The simulation the cache was made for replaced (a world copied or restored): the destructible that
// leaves in that tick ends with its breakable, its state and its groups, which the cache no longer tracks;
// one made again in it ends the groups it had; one whole there drops them.
@(test)
a_destructible_whose_simulation_was_replaced_ends_the_groups_it_no_longer_has :: proc(t:^testing.T) {
    Case :: enum {Leaves,Made_Again,Whole_There}
    for c in Case {
        f:=new(Destruct_Test)
        defer free(f)
        e,whole,ok:=broken_test(t,f,fmt.tprintf("destruct-replaced-%v",c))
        defer destruct_test_destroy(f)
        defer delete(whole)
        if !ok {continue}
        view:=destruct_test_view(f)
        switch c {
        case .Leaves:
            core.remove(&f.configs,e)
        case .Made_Again:
            denser:=phys.COLLIDER_DEFAULT;denser.density*=2
            core.add(&f.colliders,e,denser)
        case .Whole_There:
            // What a simulation of before the break holds of it.
            handle:=destruct_test_handle(f,e)
            if !testing.expect(t,phys.breakable_state_apply(&f.physics,handle,whole) && phys.breakable_revision(view.physics,handle)==0) {continue}
        }
        f.physics.epoch+=1
        destruct_test_step(f)
        testing.expectf(t,groups_alive(f,e)==0,"%v: %d entities of its groups are left",c,groups_alive(f,e))
        if c==.Leaves {
            testing.expectf(t,!core.has(&f.states,e) && phys.breakable_of(view.physics,e)==0 && f.physics.world.body_count==0,"%v: its state or its breakable is left",c)
            continue
        }
        st,_:=core.get(&f.states,e)
        testing.expectf(t,phys.breakable_valid(view.physics,st.handle) && !st.broken && !core.has(&f.elsewhere,e),"%v: it is whole again",c)
        testing.expect_value(t,f.problems.count,0)
    }
}

// A replayed state that makes a broken destructible again, empty or one that does not apply here, leaves
// it whole in that tick: drawn by its own mesh, without the entities of its groups; made in the next.
@(test)
a_state_that_makes_a_broken_destructible_again_ends_its_groups_at_once :: proc(t:^testing.T) {
    for refused in ([2]bool{false,true}) {
        f:=new(Destruct_Test)
        defer free(f)
        e,whole,ok:=broken_test(t,f,fmt.tprintf("destruct-remade-%v",refused))
        defer destruct_test_destroy(f)
        defer delete(whole)
        if !ok {continue}
        garbage:=[16]u8{0..<16=0xff}
        state_replay(&f.requests,e,refused?garbage[:]:nil)
        destruct_test_step(f)
        entry:=entry_find(&f.cache,e)
        testing.expectf(t,groups_alive(f,e)==0 && !core.has(&f.elsewhere,e),"refused %v: %d entities of its groups, drawn elsewhere %v",refused,groups_alive(f,e),core.has(&f.elsewhere,e))
        testing.expectf(t,entry!=nil && !entry.mirrored && len(entry.bodies)==0,"refused %v: its entry still holds its bodies",refused)
        testing.expect_value(t,core.problem_find(&f.problems,e,"destruct.replay_state")!=nil,refused)
        destruct_test_step(f)
        st,_:=core.get(&f.states,e)
        view:=destruct_test_view(f)
        testing.expectf(t,phys.breakable_valid(view.physics,st.handle) && phys.breakable_revision(view.physics,st.handle)==0 && groups_alive(f,e)==0,"refused %v: made whole in the next tick",refused)
    }
}

// A body whose entity jumped in the tick (core.Jumps: a teleport) is drawn from where it was moved as the
// jump moved it, so the frames between the ticks do not streak across the jump; the others are not moved.
@(test)
a_body_whose_entity_jumped_is_drawn_from_where_the_jump_took_it :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    e,whole,ok:=broken_test(t,f,"destruct-jump")
    defer destruct_test_destroy(f)
    defer delete(whole)
    if !ok {return}
    destruct_test_tick(f)
    entry:=entry_find(&f.cache,e)
    if !testing.expect(t,entry!=nil && len(entry.bodies)==2) {return}
    before:[2]phys.Body_Pose
    jumped:core.Entity
    for b,at in entry.bodies {
        before[at]=b.current
        if b.entity!=e {jumped=b.entity}
    }
    jumps:core.Jumps
    defer delete(jumps.queue.items)
    by:=mm.Transform{position={10,0,0},rotation=mm.quat_axis_angle({0,1,0},0.5),scale={1,1,1}}
    core.jump(&jumps,jumped,by)
    phys.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
    destruct_test_step(f,jumps=&jumps)
    for b,at in entry.bodies {
        want:=before[at]
        if b.entity==jumped {
            moved:=mm.transform_compose(by,{want.p,want.q,{1,1,1}})
            want={moved.position,moved.rotation}
        }
        testing.expectf(t,linalg.length(b.previous.p-want.p)<1e-4 && abs(linalg.dot(b.previous.q,want.q))>1-1e-5,"the body of %v is drawn from %v, not %v",b.entity,b.previous,want)
    }
    testing.expect_value(t,f.problems.count,0)
}

// A world with physics and destruct, stepped as the loop steps them: physics writes the Transform of the
// destructibles and of their groups.
@(private)
@(test_world)
Destruct_Physics_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    configs:core.Table(Destructible),
    slots:core.Table(render.Material_Slots),
    states:core.Table(Destructible_State),
    groups:core.Table(Destructible_Group),
    elsewhere:core.Table(render.Drawn_Elsewhere),
    ids:core.Table(core.Id),
    destruct_requests:Destruct_Requests,
    destruct_events:Destruct_Events,
    authority:core.Network,
}

@(private)
Destruct_Physics_Test :: struct {
    using w:Destruct_Physics_World,
    physics_host:phys.Test_Physics_Host,
    assets:host.Assets,
    cache:Destruct_Cache,
    tick:u64,
}

@(private="file")
destruct_physics_init :: proc(t:^testing.T,f:^Destruct_Physics_Test,folder:string,pieces:int) -> bool {
    if folder=="" || !fracture_test_save(folder,false,pieces,false) || !test_world_init(t,&f.w) {return false}
    f.settings={bodies=16,shapes=32,contacts=64,joints=4,hulls=16,breakables=2,pieces=32,bonds=64}
    f.physics_host.app.assets,f.physics_host.app.allocator=&f.assets,context.allocator
    return jobs.system_init(&f.physics_host.app.jobs,{threads=0}) && host.assets_init(&f.assets,{root=folder,capacity=32})
}

@(private="file")
destruct_physics_destroy :: proc(f:^Destruct_Physics_Test) {
    cache_destroy(&f.assets,&f.physics_host.app.jobs,&f.cache);host.app_content_destroy(&f.physics_host.app);jobs.system_destroy(&f.physics_host.app.jobs)
    phys.test_host_destroy(&f.physics_host)
    test_world_destroy(&f.w)
    host.assets_destroy(&f.assets)
}

// A tick of the loop: physics steps, then destruct.
@(private="file")
destruct_physics_tick :: proc(f:^Destruct_Physics_Test) {
    test_world_settle(&f.w)
    phys.test_step(&f.physics,&f.physics_host,1.0/60)
    test_world_settle(&f.w)
    f.tick+=1
    host.app_content_adopt(&f.physics_host.app)
    destruct_step(&f.state,&f.cache,&f.destruct_requests,&f.destruct_events,core.ref(&f.authority),&f.physics_host.app,{dt=1.0/60,playing=true,tick=f.tick},core.commands_of(test_world_ref(&f.w)),
        core.read(&f.configs),core.read(&f.statics),core.read(&f.parents),&f.states,&f.groups,&f.elsewhere,&f.transforms,&f.ids,core.read(&f.colliders),core.read(&f.rigids),core.ref(&f.collision),{},&f.physics_host.problems)
    test_world_settle(&f.w)
}

// The center of mass of a body that came off changes while it stays one body: it loses pieces to a second
// break or a cut, awake or after it slept, or a state played back held gives back what it lost. After the
// next tick its entity stands at the center of mass of the pieces it holds.
@(test)
the_entity_of_a_body_whose_pieces_change_stands_at_their_center_of_mass :: proc(t:^testing.T) {
    Case :: struct {name:string,cut,slept,restate:bool}
    for c in ([?]Case{{"a break",false,false,false},{"a break after it slept",false,true,false},{"a cut after it slept",true,true,false},{"a state played back held",false,false,true}}) {
        f:=new(Destruct_Physics_Test)
        defer free(f)
        if !testing.expectf(t,destruct_physics_init(t,f,base.test_folder(t,fmt.tprintf("destruct-proxy-center-%v",c.name)),4),"%s",c.name) {continue}
        defer destruct_physics_destroy(f)
        e:=core.create(&f.entities)
        // Without brittleness a damage breaks the bonds in its radius alone.
        config:=authored();config.brittleness=0
        core.add(&f.configs,e,config);core.add(&f.transforms,e,core.TRANSFORM_IDENTITY);core.add(&f.statics,e,render.Mesh_Renderer{shape=.Cube})
        destruct_physics_tick(f);destruct_physics_tick(f)
        view:=Destruct_View{core.ref(&f.state),core.read(&f.states),core.read(&f.groups),core.ref(&f.cache)}
        sleep :: proc(f:^Destruct_Physics_Test,body:phys.Body_Handle) -> bool {
            for _ in 0..<600 {
                info,_:=phys.body_info(core.ref(&f.state),body)
                if !info.awake {return true}
                destruct_physics_tick(f)
            }
            return false
        }
        find :: proc(view:Destruct_View,e,entity:core.Entity) -> (found:Group_Info,ok:bool) {
            out:[8]Group_Info
            for group in out[:min(groups(view,e,out[:]),len(out))] {if group.entity==entity {return group,true}}
            return
        }
        // Split in the middle: two bodies of two cubes each.
        damage(&f.destruct_requests,e,{},0.3,1000)
        destruct_physics_tick(f)
        out:[8]Group_Info
        if !testing.expectf(t,groups(view,e,out[:])==2,"%s: split in two",c.name) {continue}
        target:Group_Info
        for group in out[:2] {if group.entity!=e {target=group}}
        split:=make([]u8,state_size(view,e))
        defer delete(split)
        state_write(view,e,split)
        recorded:[8]Group_Pose
        recorded_count:=min(poses(view,e,recorded[:]),len(recorded))
        if c.slept {testing.expectf(t,sleep(f,target.body),"%s: the body that came off sleeps",c.name)}
        // The middle of its two cubes, through the second of them for a cut.
        infos:[8]Piece_Info
        count:=min(pieces(view,e,infos[:]),len(infos))
        pose,_:=phys.body_pose(view.physics,target.body)
        point:[3]f32
        held:=0
        for piece in infos[:count] {
            if piece.body!=target.body {continue}
            at:=pose.p+mm.quat_rotate(pose.q,piece.center)
            point=held==0?at:c.cut?at:0.5*(point+at)
            held+=1
        }
        if !testing.expectf(t,held==2,"%s: the body that came off holds %d cubes",c.name,held) {continue}
        if c.cut {slice(&f.destruct_requests,target.entity,point,{1,0,0})} else {damage(&f.destruct_requests,target.entity,point,0.3,1000)}
        destruct_physics_tick(f)
        if c.restate {
            // Played back held where it was split: kinematic and at rest.
            target,_=find(view,e,target.entity)
            state_replay(&f.destruct_requests,e,split)
            poses_replay(&f.destruct_requests,e,recorded[:recorded_count],hold=true)
            destruct_physics_tick(f)
        }
        destruct_physics_tick(f)
        count=min(groups(view,e,out[:]),len(out))
        for group in out[:count] {
            if group.entity==e || group.entity==core.NONE {continue}
            stands,placed:=core.get(&f.transforms,group.entity)
            testing.expectf(t,placed && linalg.length(stands.position-group.center)<1e-3,"%s: group %v stands at %v, not at its center of mass %v",c.name,group.group,stands.position,group.center)
        }
        now,kept:=find(view,e,target.entity)
        testing.expectf(t,kept && linalg.length(now.center-target.center)>0.2,"%s: the body keeps its entity and moves its center from %v to %v",c.name,target.center,now.center)
        testing.expect_value(t,f.physics_host.problems.count,0)
    }
}

@(test)
repeated_slices_preserve_the_dense_visual_surface_and_volume :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-hulls"),hulls=32)) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,destructible(pieces=1),gravity_scale=0)
    test_world_settle(&f.w)
    core.edit(&f.meshes,e).shape=.Sphere
    destruct_test_step(f);destruct_test_step(f)
    view:=destruct_test_view(f)
    entry:=entry_find(&f.cache,e)
    if !testing.expect(t,entry!=nil && pieces(view,e,nil)==1) {return}
    source:=geom.fracture_piece_mesh(&entry.prepared.fracture,0)
    volume:=geom.mesh_volume(source.positions,source.indices)
    for normal,i in ([3][3]f32{{1,0.1,0.2},{0,1,0.1},{0,0,1}}) {
        slice(&f.requests,e,{},normal)
        destruct_test_step(f)
        infos:[32]Piece_Info
        count:=pieces(view,e,infos[:])
        if !testing.expect(t,count>1 && count<=len(infos)) {return}
        live,triangles:=0,0
        total:f32
        for piece in infos[:count] {
            if piece.body=={} {continue}
            live+=1
            visual,_:=visual_find(&f.cache,entry,piece.id)
            if !testing.expect(t,visual!=nil) {return}
            mesh:=visual_mesh(entry,visual)
            capped:=false
            for material in mesh.materials {capped ||= material==entry.slots-1}
            testing.expect(t,capped && geom.mesh_is_closed(mesh.positions,mesh.indices))
            total+=geom.mesh_volume(mesh.positions,mesh.indices)
            triangles+=len(mesh.indices)/3
        }
        testing.expect(t,abs(total-volume)<1e-5 && triangles>len(source.indices)/3)
        testing.expect_value(t,live,2<<uint(i))
    }
    testing.expect_value(t,f.problems.count,0)
}

@(test)
authored_pieces_must_be_convex_and_procedural_setup_splits_reflex_faces :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-concavity"))) {return}
    defer destruct_test_destroy(f)
    for hollow in ([2]bool{false,true}) {
        mesh:geom.Mesh_Buffer
        geom.mesh_buffer_init(&mesh)
        defer geom.mesh_buffer_destroy(&mesh)
        if hollow {
            testing.expect(t,geom.torus_build(&mesh,0.75,0.25,16,8))
        } else {
            testing.expect(t,geom.extrude_build(&mesh,{{0,0},{2,0},{2,1},{1,1},{1,2},{0,2}},1))
        }
        source:=geom.mesh_buffer_view(&mesh)
        if !testing.expect(t,geom.mesh_is_closed(source.positions,source.indices)) {return}
        builder:Fracture_Builder
        fracture_builder_init(&builder)
        defer fracture_builder_destroy(&builder)
        _,error:=fracture_piece_add(&builder,source)
        testing.expect_value(t,error,asset.Error.Invalid)
        testing.expect_value(t,len(builder.pieces),0)
        vertices:=make([]asset.Vertex,len(source.positions))
        defer delete(vertices)
        for &v,i in vertices {v.position=source.positions[i]}
        info:Fracture_Info
        part:=Fracture_Piece{vertex_count=u32(len(vertices)),index_count=u32(len(source.indices))}
        testing.expect(t,!fracture_check({info=&info,vertices=vertices,indices=source.indices,pieces={part}}))
        desc:=phys.BREAKABLE_DESC_DEFAULT
        sites:=[1][3]f32{{}}
        desc.mesh,desc.sites=source,sites[:]
        _,problem:=phys.breakable_create(&f.physics,desc)
        testing.expect_value(t,problem,hollow?phys.Breakable_Error.Invalid_Mesh:phys.Breakable_Error.None)
    }
}

@(test)
replay_without_hull_room_keeps_the_previous_breakable :: proc(t:^testing.T) {
    a,b:=new(Destruct_Test),new(Destruct_Test)
    defer free(a)
    defer free(b)
    if !testing.expect(t,destruct_test_init(t,a,base.test_folder(t,"destruct-room-src"))) {return}
    defer destruct_test_destroy(a)
    if !testing.expect(t,destruct_test_init(t,b,base.test_folder(t,"destruct-room-dst"),hulls=2)) {return}
    defer destruct_test_destroy(b)
    src,dst:=destruct_test_entity(a,authored()),destruct_test_entity(b,authored())
    for f in ([2]^Destruct_Test{a,b}) {destruct_test_step(f);destruct_test_step(f)}
    slice(&a.requests,src,{},{0,1,0})
    damage(&b.requests,dst,{},4,1000)
    destruct_test_step(a);destruct_test_step(b)
    view:=destruct_test_view(a)
    data:=make([]u8,state_size(view,src))
    defer delete(data)
    testing.expect_value(t,state_write(view,src,data),len(data))
    handle:=destruct_test_handle(b,dst)
    state_replay(&b.requests,dst,data)
    destruct_test_step(b)
    testing.expect(t,core.problem_find(&b.problems,dst,"destruct.capacity")!=nil)
    testing.expect(t,destruct_test_handle(b,dst)==handle && groups_alive(b,dst)==1)
    testing.expect(t,len(b.events.replayed.items)==1 && b.events.replayed.items[0].failed)
    b.authority.role=.Client
    destruct_test_step(b);destruct_test_step(b)
    handle=destruct_test_handle(b,dst)
    state_replay(&b.requests,dst,data)
    destruct_test_step(b)
    if !testing.expect_value(t,len(b.events.replayed.items),1) {return}
    replay:=b.events.replayed.items[0]
    testing.expect(t,!replay.done && !replay.failed && destruct_test_handle(b,dst)==handle)
}

@(test)
prepared_geometry_follows_only_its_files :: proc(t:^testing.T) {
    f:=new(Destruct_Test);defer free(f)
    folder:=base.test_folder(t,"cut-reload")
    if !destruct_test_init(t,f,folder) {return}
    defer destruct_test_destroy(f)
    e:=destruct_test_entity(f,authored(),core.Transform{{0,2,0},1,{1,1,1}})
    destruct_test_step(f);destruct_test_step(f)
    old:=entry_find(&f.cache,e).prepared
    gen:=host.content_generation(&f.app)
    f.assets.registry.revision+=1
    f.physics.epoch+=1
    destruct_test_step(f)
    testing.expect(t,entry_find(&f.cache,e).prepared==old && len(f.cache.cuts)==1)
    testing.expect(t,!host.content_reloaded_after(&f.app,gen))
    testing.expect(t,fracture_test_save(folder,false,4,false))
    testing.expect(t,host.assets_refresh(&f.assets,{"source.fracture"}))
    destruct_test_step(f);destruct_test_step(f)
    testing.expect(t,entry_find(&f.cache,e).prepared!=old && host.content_reloaded_after(&f.app,gen))
}

// The simulation of a world is asked for the pieces and the bonds its .fracture assets were baked with, and
// for those a mesh may be cut into; counted again only when they change, and not once the game plays.
@(test)
destructibles_ask_the_simulation_for_their_pieces :: proc(t:^testing.T) {
    f:=new(Destruct_Test)
    defer free(f)
    if !testing.expect(t,destruct_test_init(t,f,base.test_folder(t,"destruct-demand"),pieces=5)) {return}
    defer destruct_test_destroy(f)
    demand:phys.Physics_Demand
    counted:Destruct_Counted
    count :: proc(f:^Destruct_Test,demand:^phys.Physics_Demand,counted:^Destruct_Counted,time:core.Time) {
        test_world_settle(&f.w)
        destruct_demand(demand,counted,core.ref(&f.physics),core.read(&f.configs),&f.app,time)
    }
    destruct_test_entity(f,authored());destruct_test_entity(f,authored())
    count(f,&demand,&counted,{})
    testing.expect_value(t,demand,phys.Physics_Demand{2,10,8})
    loads:=f.assets.stats.loads
    count(f,&demand,&counted,{})
    testing.expect_value(t,f.assets.stats.loads,loads)
    destruct_test_entity(f,destructible(pieces=16))
    count(f,&demand,&counted,{playing=true,dt=1.0/60})
    testing.expect_value(t,demand.breakables,i32(2))
    count(f,&demand,&counted,{})
    testing.expect_value(t,demand,phys.Physics_Demand{3,26,8+16*CUT_BONDS})
}
