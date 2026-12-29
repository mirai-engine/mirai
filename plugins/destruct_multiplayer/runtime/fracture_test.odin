package destruct_multiplayer

import "core:slice"
import "base:runtime"
import wire "mirai:net"
import "core:fmt"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:transport"
import destruct "plugins:destruct/runtime"
import multiplayer "plugins:multiplayer/runtime"
import render "mirai:engine/render"
import "mirai:engine/scene"
import "mirai:host"
import physics "plugins:physics/runtime"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"

// One end of a session with one destructible: its tables, its simulation and
// what this library keeps, stepped as the fixed loop does.
@(private)
@(test_world)
End_World :: struct {
    using world:Test_World,
    using rows:destruct.Test_Destruct,
    objects:core.Table(multiplayer.Replicate),
    links:core.Table(multiplayer.Net_Link),
    remotes:core.Table(core.Remote),
    targets:core.Table(core.Pose_Target),
    motions:core.Table(core.Motion),
    worlds:core.Table(core.World_Transform),
    disabled:core.Table(core.Disabled),
    predicted:core.Table(multiplayer.Predicted_Spawn),
    instances:core.Table(scene.Prefab_Instance),
    pendings:core.Table(scene.Prefab_Pending),
    names:core.Table(core.Name),
    hierarchy:core.Hierarchy,
    messages:core.Net_Messages,
    inputs:multiplayer.Remote_Inputs,
    rewinds:multiplayer.Net_Rewinds,
    places:core.Pose_Target_Places,
    time:core.Time,
    spawns:multiplayer.Net_Spawns,
    outbox:multiplayer.Net_Outbox,
    pending:multiplayer.Net_Pending,
    connections:multiplayer.Net_Connections,
    root:scene.Scene_Root,
}

@(private="file")
End :: struct {
    using w:End_World,
    using application:destruct.Test_Destruct_Host,
    net:Destruct_Net,
    session:multiplayer.Net_Session,
    tick:u64,
}

@(private="file")
end_init :: proc(t:^testing.T,f:^End,name:string,role:core.Network_Role,large:=false) -> bool {
    folder:=base.test_folder(t,fmt.tprintf("destruct-net-%s",name))
    if folder=="" {return false}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    b:destruct.Fracture_Builder;destruct.fracture_builder_init(&b);defer destruct.fracture_builder_destroy(&b)
    cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube);geom.cube_build(&cube)
    width:=large?16:2
    height:=large?12:1
    for y in 0..<height {
        for x in 0..<width {
            at:=[3]f32{f32(x)*1.02-.51,f32(y)*1.02,0}
            destruct.fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{at,1,{1,1,1}},anchor=x==0)
        }
    }
    if large {
        wall:asset.Scene
        asset.scene_init(&wall,&types,WALL)
        defer asset.scene_destroy(&wall)
        asset.scene_entity_add(&wall,1,0,"Wall")
        wall.doc.kind=asset.KIND_PREFAB
        config:=destruct.destructible()
        config.fracture={1,2}
        asset.scene_set(&wall,1,"Destructible",&config)
        asset.scene_set(&wall,1,"Mesh_Renderer",&render.Mesh_Renderer{shape=.Cube})
        if asset.scene_save(&wall,fmt.tprintf("%s/wall.prefab",folder))!=.None {return false}
    }
    if destruct.fracture_connect_proximity(&b,.03)!=.None {return false}
    if destruct.fracture_save(fmt.tprintf("%s/source.fracture",folder),&types,destruct.fracture_builder_desc(&b,{1,2}))!=.None {return false}
    if !test_world_init(t,&f.w) {return false}
    f.app.assets,f.app.allocator=&f.assets,context.allocator
    if !jobs.system_init(&f.app.jobs,{threads=0}) {return false}
    if !host.assets_init(&f.assets,{root=folder,capacity=large?512:32}) {return false}
    settings:=physics.Physics_Settings{bodies=16,shapes=32,contacts=64,joints=4,hulls=8,breakables=2,pieces=32,bonds=64}
    if large {settings.bodies,settings.shapes,settings.hulls,settings.pieces,settings.bonds=128,256,256,256,512}
    if !physics.test_state_make(&f.physics,settings) {return false}
    f.authority.role=role
    return true
}

@(private="file")
end_destroy :: proc(f:^End) {
    destruct.cache_destroy(f.app.assets,&f.app.jobs,&f.cache);host.app_content_destroy(&f.app);jobs.system_destroy(&f.app.jobs)
    parts_forget(&f.session);delete(f.session.parts);f.session.parts=nil
    outbox_forget(f);delete(f.outbox.parts);f.outbox.parts=nil
    test_world_destroy(&f.w)
    host.assets_destroy(&f.assets)
    destruct_net_free(&f.net)
}

// A tick: the simulation, what this library asks of destruct, destruct, and what it sends.
@(private="file")
end_tick :: proc(f:^End,resimulating:=false) {
    physics.simulate(&f.physics,nil,&f.app.jobs,1.0/60)
    test_world_settle(&f.w)
    f.tick+=1
    time:=core.Time{dt=1.0/60,playing=true,tick=f.tick,resimulating=resimulating}
    f.outbox.replaying=resimulating // as a correction of the network leaves it
    commands:=core.commands_of(test_world_ref(&f.w))
    destruct_net_spawn(core.ref(&f.authority),commands,core.read(&f.objects),
        core.read(&f.configs),core.read(&f.ids),time)
    test_world_settle(&f.w)
    destruct_net_follow(core.ref(&f.authority),&f.net,time,&f.requests,core.ref(&f.physics),core.read(&f.configs),core.read(&f.states),core.read(&f.ids),core.ref(&f.root))
    // The logs of a tick, as their readers are handed them.
    clear(&f.events.fractured.items);clear(&f.events.applied.items);clear(&f.events.replayed.items);clear(&f.events.grouped.items)
    destruct.test_step(&f.rows,&f.application,commands,time)
    test_world_settle(&f.w)
    destruct_net_send(core.ref(&f.authority),&f.net,time,&f.outbox,&f.spawns,core.ref(&f.session),core.ref(&f.connections),core.ref(&f.events),core.ref(&f.physics),commands,
        core.read(&f.states),core.read(&f.ids),core.read(&f.objects),core.ref(&f.entities),core.ref(&f.root),&f.problems)
    test_world_settle(&f.w)
}

// What a correction brings back of an end: its World, at the tick it was saved.
@(private="file")
Saved :: struct {
    w:End_World,
    tick:u64,
}

@(private="file")
end_save :: proc(t:^testing.T,saved:^Saved,f:^End) -> bool {
    if !test_world_init(t,&saved.w) {return false}
    test_world_settle(&f.w)
    saved.tick=f.tick
    return test_world_copy(&saved.w,&f.w)
}

@(private="file")
end_restore :: proc(f:^End,saved:^Saved) -> bool {
    f.tick=saved.tick
    return test_world_copy(&f.w,&saved.w)
}

@(private="file")
saved_destroy :: proc(saved:^Saved) {test_world_destroy(&saved.w)}

// The destructible of an end, whole, with the Id both ends give it.
@(private="file")
end_whole :: proc(f:^End) -> core.Entity {
    config:=destruct.destructible();config.fracture={1,2}
    e:=core.create(&f.entities)
    core.add(&f.configs,e,config);core.add(&f.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&f.meshes,e,render.Mesh_Renderer{shape=.Cube});core.add(&f.ids,e,core.Id{42})
    return e
}

// A server and a client of one destructible that falls apart when the server strains it at tick 3.
@(private="file")
end_pair :: proc(t:^testing.T,a,b:^End,name:string) -> (server,client:core.Entity,ok:bool) {
    if !testing.expect(t,end_init(t,a,fmt.tprintf("%s-server",name),.Server)) {return}
    if !testing.expect(t,end_init(t,b,fmt.tprintf("%s-client",name),.Client)) {return}
    server,client=end_whole(a),end_whole(b)
    for _ in 0..<2 {end_tick(a);end_tick(b)}
    destruct.damage(&a.requests,server,{},4,1000)
    end_tick(a)
    return server,client,true
}

// What the server sent, as the client receives it: its parts in the session of the client.
@(private="file")
end_received :: proc(a,b:^End) -> multiplayer.Journal_Inbox {
    ops:=make([dynamic]core.Message(multiplayer.Net_Journal_Op),context.temp_allocator)
    parts:=make([dynamic]core.Message(multiplayer.Net_Journal_Part),context.temp_allocator)
    for item in core.take(&a.outbox.queue) {heard(&ops,&a.outbox,item);heard(&parts,&a.outbox,item)}
    clear(&a.outbox.bytes)
    parts_forget(&b.session)
    HEAD :: size_of(multiplayer.Journal_Part_Head)
    for part in a.outbox.parts {
        arrived:=multiplayer.Journal_Arrived{bytes=make([]u8,len(part.bytes)-HEAD)}
        mem.copy(&arrived.head,raw_data(part.bytes),HEAD)
        copy(arrived.bytes,part.bytes[HEAD:])
        append(&b.session.parts,arrived)
    }
    outbox_forget(a)
    return {ops={ops[:]},parts={parts[:]},session=core.ref(&b.session)}
}

// The parts a client held for its tick.
@(private="file")
parts_forget :: proc(s:^multiplayer.Net_Session) {
    for part in s.parts {delete(part.bytes)}
    clear(&s.parts)
}

// What a server sent, gone.
@(private="file")
outbox_forget :: proc(a:^End) {
    clear(&a.outbox.queue.items)
    for part in a.outbox.parts {delete(part.bytes)}
    clear(&a.outbox.parts)
}

// A message an outbox queued, when it is a T.
@(private="file")
heard :: proc(list:^[dynamic]core.Message($T),outbox:^multiplayer.Net_Outbox,item:multiplayer.Outgoing) {
    if item.type!=T {return}
    m:core.Message(T)
    mem.copy(&m.value,&outbox.bytes[item.at],size_of(T))
    append(list,m)
}

@(test)
a_fracture_of_the_server_breaks_the_client_alike :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    server,client,ok:=end_pair(t,a,b,"alike")
    if !ok {return}
    events:=end_received(a,b)
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    destruct_net_receive(events,core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    testing.expect_value(t,len(rewinds.queue.items),0)
    end_tick(b)
    testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,client)).sequence,u32(1))
    testing.expect_value(t,physics.breakable_check(core.ref(&b.physics),core.at(&b.states,core.row_of(&b.states,client)).handle),physics.breakable_check(core.ref(&a.physics),core.at(&a.states,core.row_of(&a.states,server)).handle))
    testing.expect_value(t,b.net.journal.stats.desyncs,u64(0))
    testing.expect_value(t,a.net.journal.stats.sent,u64(1))
}

// Two damages of one tick on a wall already in several bodies: an operation for each body each reached, which
// the client applies at once as the server did. Its check is that of the server, and nothing asks for its state.
@(test)
the_damage_of_a_tick_on_many_bodies_breaks_the_client_alike :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    if !testing.expect(t,end_init(t,a,"many-server",.Server,true) && end_init(t,b,"many-client",.Client,true)) {return}
    server,client:=end_whole(a),end_whole(b)
    for _ in 0..<2 {end_tick(a);end_tick(b)}
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    for pass in 0..<2 {
        if pass==0 {
            // Two cuts leave three bodies, one of them anchored.
            for x in ([2]f32{4.6,9.7}) {destruct.slice(&a.requests,server,{x,0,0},{1,0,0})}
        } else {
            destruct.damage(&a.requests,server,{7,4,0},4,12,{0,0,500})
            destruct.damage(&a.requests,server,{10,6,0},3,12)
        }
        end_tick(a)
        operations:=len(a.events.applied.items)
        testing.expectf(t,operations>=(pass==0?2:4),"%d operations",operations)
        if pass==1 {
            for item in a.events.applied.items {testing.expect_value(t,item.record.batch,a.events.applied.items[0].record.batch)}
        }
        destruct_net_receive(end_received(a,b),core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
        end_tick(b)
        testing.expect_value(t,len(b.events.replayed.items),operations)
        a_state,_:=core.get(&a.states,server)
        b_state,_:=core.get(&b.states,client)
        testing.expect(t,b_state.revision==a_state.revision && b_state.revision>u32(pass)+1)
        testing.expect_value(t,physics.breakable_check(core.ref(&b.physics),b_state.handle),physics.breakable_check(core.ref(&a.physics),a_state.handle))
    }
    testing.expect_value(t,b.net.journal.stats.desyncs,u64(0))
    for f in ([2]^End{a,b}) {for &p in core.problems_list(&f.problems) {testing.expect(t,false,core.problem_text(&p))}}
}

@(test)
a_correction_that_goes_back_before_a_fracture_applies_it_where_it_was_first_applied :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    _,client,ok:=end_pair(t,a,b,"present")
    if !ok {return}
    saved:Saved
    defer saved_destroy(&saved)
    testing.expect(t,end_save(t,&saved,b))
    for _ in 3..=7 {end_tick(b)}
    events:=end_received(a,b)
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    destruct_net_receive(events,core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    for _ in 8..=12 {end_tick(b)}
    testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,client)).sequence,u32(1))
    hash:=physics.state_hash(core.ref(&b.physics))
    testing.expect(t,end_restore(b,&saved))
    for _ in 3..=12 {end_tick(b,true)}
    testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,client)).sequence,u32(1))
    testing.expect_value(t,physics.state_hash(core.ref(&b.physics)),hash)
}

@(test)
a_fracture_of_a_tick_the_client_simulated_asks_to_go_back_and_is_applied_at_its_tick :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    _,client,ok:=end_pair(t,a,b,"rewind")
    if !ok {return}
    saved:Saved
    defer saved_destroy(&saved)
    testing.expect(t,end_save(t,&saved,b))
    for _ in 3..=7 {end_tick(b)}
    events:=end_received(a,b)
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    destruct_net_receive(events,core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    asked:=core.take(&rewinds.queue)
    if !testing.expect_value(t,len(asked),1) || !testing.expect_value(t,asked[0],u32(3)) {return}
    // The correction it asked for: from the world as tick 3 found it.
    testing.expect(t,end_restore(b,&saved))
    end_tick(b,true)
    testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,client)).sequence,u32(1))
    for _ in 4..=7 {end_tick(b,true)}
    for _ in 8..=12 {end_tick(b)}
    hash:=physics.state_hash(core.ref(&b.physics))
    testing.expect(t,end_restore(b,&saved))
    for _ in 3..=12 {end_tick(b,true)}
    testing.expect_value(t,physics.state_hash(core.ref(&b.physics)),hash)
}

// A connection that enters the world of the server, as the fixed functions
// read it in the tick, gets the state of the broken destructibles.
@(test)
a_connection_that_enters_the_world_gets_the_state_of_what_is_broken :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    _,_,ok:=end_pair(t,a,b,"arrives")
    if !ok {return}
    outbox_forget(a)
    connection:=multiplayer.Connection(7)
    core.push(&a.connections.queue,multiplayer.Connection_Event{kind=.Connected,connection=connection})
    end_tick(a)
    testing.expect(t,len(a.outbox.queue.items)==0 && len(a.outbox.parts)==0)
    clear(&a.connections.items)
    core.push(&a.connections.queue,multiplayer.Connection_Event{kind=.Entered,connection=connection})
    end_tick(a)
    parts:=make([dynamic]core.Message(multiplayer.Net_Journal_Part),context.temp_allocator)
    for item in a.outbox.queue.items {
        if item.to==connection {heard(&parts,&a.outbox,item)}
    }
    for part in parts {testing.expect_value(t,part.value.after,u32(1))}
    for part in a.outbox.parts {testing.expect_value(t,part.to,connection)}
    testing.expect(t,len(parts)>0 && len(parts)==len(a.outbox.parts),"the state of what is broken goes to the connection that entered the world")
    outbox_forget(a)
    clear(&a.connections.items)
    end_tick(a)
    testing.expect(t,len(a.outbox.queue.items)==0 && len(a.outbox.parts)==0)
}

// A scene that replaces the world of a client takes what this library knew of
// the world before: the log of a destructible does not break the one of the
// new world with its Id. A server that loads a game where it is broken sends
// its state to each connection that enters its world.
@(test)
a_scene_that_replaces_the_world_forgets_its_logs_and_the_server_sends_what_is_broken :: proc(t:^testing.T) {
    a,b,c:=new(End),new(End),new(End)
    defer free(a);defer free(b);defer free(c)
    defer end_destroy(a)
    defer end_destroy(b)
    defer end_destroy(c)
    server,client,ok:=end_pair(t,a,b,"scene")
    if !ok {return}
    events:=end_received(a,b)
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    destruct_net_receive(events,core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    end_tick(b)
    if !testing.expect_value(t,core.at(&b.states,core.row_of(&b.states,client)).sequence,u32(1)) {return}

    // The same scene again on the client: a new World, and what the application keeps for it goes on.
    if !testing.expect(t,end_init(t,c,"scene-again",.Client)) {return}
    again:=end_whole(c)
    c.net,b.net=b.net,{}
    c.root.changes=b.root.changes+1
    c.tick=b.tick
    for _ in 0..<4 {end_tick(c)}
    testing.expect_value(t,core.at(&c.states,core.row_of(&c.states,again)).sequence,u32(0))
    testing.expect_value(t,len(c.net.journal.streams),0)

    // The server loads a game where it is broken: a scene that replaces its world.
    a.root.changes+=1
    outbox_forget(a)
    connection:=multiplayer.Connection(7)
    core.push(&a.connections.queue,multiplayer.Connection_Event{kind=.Entered,connection=connection})
    end_tick(a)
    clear(&a.connections.items)
    for item in a.outbox.queue.items {testing.expect_value(t,item.to,connection)}
    for part in a.outbox.parts {testing.expect_value(t,part.to,connection)}
    chunks:=end_received(a,c)
    destruct_net_receive(chunks,core.ref(&c.authority),&c.net,{tick=c.tick+1},&rewinds,core.ref(&c.root),&c.problems)
    for _ in 0..<2 {end_tick(c)}
    testing.expect_value(t,core.at(&c.states,core.row_of(&c.states,again)).sequence,u32(1))
    testing.expect_value(t,physics.breakable_check(core.ref(&c.physics),core.at(&c.states,core.row_of(&c.states,again)).handle),physics.breakable_check(core.ref(&a.physics),core.at(&a.states,core.row_of(&a.states,server)).handle))
}

// A broken client whose pieces stopped matching takes the state of the
// server in place, in the tick it arrives: the group both have keeps its
// entity, and with it its Id and its binding on the network.
@(test)
a_broken_client_that_differs_takes_the_state_of_the_server_in_place :: proc(t:^testing.T) {
    a,b:=new(End),new(End)
    defer free(a);defer free(b)
    defer end_destroy(a)
    defer end_destroy(b)
    server,client,ok:=end_pair(t,a,b,"differs")
    if !ok {return}
    rewinds:multiplayer.Net_Rewinds
    defer delete(rewinds.queue.items)
    destruct_net_receive(end_received(a,b),core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    end_tick(b)
    kept:core.Entity
    for row in 0..<core.count(&b.groups) {
        if group:=b.groups.values[row];group.owner==client && group.group!=0 {kept=b.groups.entities[row]}
    }
    if !testing.expect(t,kept!=core.NONE,"the client broke alike") {return}
    id:=core.id_of(&b.ids,kept)
    // The client cuts what the server did not.
    handle:=core.at(&b.states,core.row_of(&b.states,client)).handle
    _,cut,_:=physics.break_apply(&b.physics,{breakable=handle,piece=-1,region={point={-0.51,0,0}},vector={0,1,0},kind=.Slice})
    end_tick(b)
    server_handle:=core.at(&a.states,core.row_of(&a.states,server)).handle
    if !testing.expect(t,cut && physics.breakable_check(core.ref(&b.physics),handle)!=physics.breakable_check(core.ref(&a.physics),server_handle)) {return}
    // The server gives it its state, as to a connection that enters its world.
    outbox_forget(a)
    core.push(&a.connections.queue,multiplayer.Connection_Event{kind=.Entered,connection=multiplayer.Connection(7)})
    end_tick(a)
    clear(&a.connections.items)
    destruct_net_receive(end_received(a,b),core.ref(&b.authority),&b.net,{tick=b.tick+1},&rewinds,core.ref(&b.root),&b.problems)
    end_tick(b)
    replayed:=false
    for item in b.events.replayed.items {
        if item.state {replayed=true;testing.expect(t,item.done,"the state applies in the tick it arrives")}
    }
    testing.expect(t,replayed)
    testing.expect_value(t,physics.breakable_check(core.ref(&b.physics),core.at(&b.states,core.row_of(&b.states,client)).handle),physics.breakable_check(core.ref(&a.physics),server_handle))
    testing.expect(t,core.alive(&b.entities,kept) && core.id_of(&b.ids,kept)==id,"the group both have keeps its entity")
}

@(private="file") WALL :: base.Asset_Id{7,8}

@(private="file")
wall_bytes :: proc(f:^End,e:core.Entity) -> []u8 {
    state,found:=core.get(&f.states,e)
    if !found {return nil}
    view:=core.ref(&f.physics)
    size:=physics.breakable_state_size(view,state.handle)
    data:=make([]u8,size,context.temp_allocator)
    return data[:physics.breakable_state_write(view,state.handle,data)]
}

@(test)
a_lost_strain_reaches_a_moving_prefab_and_a_late_joiner_over_the_network :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,3,27)) {return}
    defer transport.sim_destroy(&network)
    ends:=new([3]End)
    defer free(ends)
    made:=0
    defer for &f in ends[:made] {
        multiplayer.net_session_free(&f.session)
        host.app_world_scratch_free(&f.app)
        delete(f.app.worlds)
        end_destroy(&f)
    }
    messages:=[]core.Message_Info{
        {name="Net_Journal_Op",type=multiplayer.Net_Journal_Op,info=type_info_of(multiplayer.Net_Journal_Op),from=.Server,reliable=true},
        {name="Net_Journal_Part",type=multiplayer.Net_Journal_Part,info=type_info_of(multiplayer.Net_Journal_Part),from=.Server,reliable=true},
        {name="Net_Journal_Resync",type=multiplayer.Net_Journal_Resync,info=type_info_of(multiplayer.Net_Journal_Resync),from=.Client,reliable=true},
    }
    for &f,i in ends {
        if !testing.expect(t,end_init(t,&f,fmt.tprintf("wall-%d",i),i==0?.Server:.Client,true)) {return}
        made+=1
        if !testing.expect(t,host.assets_scene(&f.assets,WALL)!=nil) {return}
        f.app.info,f.app.tick_dt=&f.made_of,1.0/60
        f.made_of.messages=messages
        f.session.opened=true
        f.session.problems=&f.problems
        if !testing.expect(t,multiplayer.net_test_session(&f.session,&f.w,&f.made_of,&f.app,
            &network,i,i==0?.Server:.Client)) {return}
        network.endpoints[i].line.conditions={latency=.075,loss=.05}
    }
    server:=&ends[0]
    ref:=test_world_ref(&server.w)
    parent:=core.create(&server.entities)
    core.add(&server.transforms,parent,core.TRANSFORM_IDENTITY)
    core.add(&server.ids,parent,core.Id{42})
    config:=multiplayer.Replicate{audience=.Always,priority=1}
    core.add(&server.objects,parent,config)
    wall:=scene.spawn({core.commands_of(ref),&server.assets,&server.problems},WALL,
        core.TRANSFORM_IDENTITY,transient=true)
    test_world_settle(&server.w)
    if !testing.expect(t,core.has(&server.configs,wall) && core.id_of(&server.ids,wall)==0) {return}
    core.add(&server.objects,wall,config)
    core.add(&server.parents,wall,core.Parent{entity=parent})
    test_world_settle(&server.w)
    bases:[3]int
    for tick in 1..=300 {
        if tick==1 || tick==170 {
            peer:=&ends[tick==1?1:2]
            testing.expect_value(t,wire.host_connect(&peer.session.host,transport.address_memory(0)),wire.Error.None)
        }
        now:=f64(tick)/60
        network.now=now
        for &f in ends {wire.host_update(&f.session.host,now)}
        for &f,i in ends {
            w:=test_world_ref(&f.w)
            f.time={tick=u64(tick),dt=1.0/60,playing=true}
            f.session.now=now
            multiplayer.net_test_poll(&f.session,w,&f.app,&f.inputs)
            test_world_settle(&f.w)
            clear(&f.connections.items)
            multiplayer.net_tick_head(w,&f.app,&f.session,&f.inputs,&f.connections,&f.messages,&f.problems)
            test_world_settle(&f.w)
            core.pose_targets_place(core.read(&f.targets),&f.transforms,&f.places,nil)
            core.hierarchy_settle(&f.hierarchy,core.read(&f.parents),&f.entities)
            inbox:=multiplayer.Journal_Inbox{
                ops=core.inbox(&f.messages,0,multiplayer.Net_Journal_Op),
                parts=core.inbox(&f.messages,1,multiplayer.Net_Journal_Part),
                session=core.ref(&f.session),
                resyncs=core.inbox(&f.messages,2,multiplayer.Net_Journal_Resync),
            }
            destruct_net_receive(inbox,core.ref(&f.authority),&f.net,f.time,&f.rewinds,
                core.ref(&f.root),&f.problems)
            if i==0 {core.edit(&f.transforms,parent).position.x=f32(tick)/60}
            if i==0 && tick==240 {
                id:=core.id_of(&server.ids,wall)
                for &peer in ends[1:] {
                    e:=core.entity_of(&peer.entities,id)
                    testing.expect(t,slice.equal(wall_bytes(&peer,e),wall_bytes(server,wall)))
                }
                st,_:=core.get(&f.states,wall)
                view:=core.ref(&f.physics)
                pose,_:=physics.body_pose(view,physics.breakable_body(view,st.handle))
                destruct.slice(&f.requests,wall,pose.p+{7.14,0,0},{1,0,0})
            }
            if i==0 && tick==100 {
                before:=wall_bytes(server,wall)
                if !testing.expect(t,len(before)>8192 && len(f.net.journal.entered)==1) {return}
                saved:=f.events.applied.items
                f.events.applied.items=make([dynamic]destruct.Applied,runtime.nil_allocator())
                destruct.damage(&f.requests,wall,{2,1,0},4,0.25)
                end_tick(&f)
                f.events.applied.items=saved
                st,_:=core.get(&f.states,wall)
                testing.expect(t,destruct.resync_version(core.ref(&f.physics),st)>0 && st.revision==0)
                testing.expect(t,!slice.equal(before,wall_bytes(server,wall)))
            } else {end_tick(&f)}
            for replay in f.events.replayed.items {bases[i]+=int(replay.state && replay.done)}
            multiplayer.net_tick_tail(w,&f.session,&f.outbox,&f.spawns,&f.problems)
            test_world_settle(&f.w)
        }
        for &f in ends {wire.host_update(&f.session.host,now)}
    }
    id:=core.id_of(&server.ids,wall)
    testing.expect(t,id!=0)
    if !testing.expect_value(t,core.count(&server.groups),1) {return}
    group:=core.id_of(&server.ids,core.entity_at(&server.groups,0))
    testing.expect(t,group!=0)
    for &f,i in ends {
        for &p in core.problems_list(&f.problems) {
            if i==0 && core.problem_code(&p)=="destruct.events" {continue}
            testing.expect(t,false,core.problem_text(&p))
        }
        if i==0 {continue}
        e:=core.entity_of(&f.entities,id)
        deck:=core.entity_of(&f.entities,42)
        pose,_:=core.get(&f.transforms,deck)
        testing.expect(t,deck!=core.NONE && core.parent_of(core.ref(&f.hierarchy),e)==deck && pose.position.x>4)
        testing.expect_value(t,bases[i],1)
        piece:=core.entity_of(&f.entities,group)
        testing.expectf(t,core.has(&f.groups,piece) && core.has(&f.links,piece),
            "piece %v, groups %v, ids %v, server %v",piece,f.groups.entities,f.ids.values,group)
        testing.expect(t,slice.equal(wall_bytes(&f,e),wall_bytes(server,wall)))
    }
}

@(test)
end_stage_assigns_journal_ids_to_late_spawns_before_publication :: proc(t:^testing.T) {
    f:=new(End);defer free(f)
    if !testing.expect(t,end_init(t,f,"destruct-end-spawn",.Server)) {return}
    defer end_destroy(f)
    e:=core.create(&f.entities)
    core.add(&f.configs,e,destruct.destructible())
    core.add(&f.objects,e,multiplayer.REPLICATE_DEFAULT)
    test_world_settle(&f.w)
    for replay in ([2]bool{true,false}) {
        destruct_net_publish_ids(core.ref(&f.authority),core.commands_of(test_world_ref(&f.w)),
            core.read(&f.objects),core.read(&f.configs),core.read(&f.ids),{tick=1,resimulating=replay})
        test_world_settle(&f.w)
        testing.expect(t,(core.id_of(&f.ids,e)==0)==replay)
    }
}
