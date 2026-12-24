package mirai_net

import "core:testing"
import "core:mem"
import "mirai:std/serial"

@(private="file")
Big :: struct {a,b,c,d,e,f,g,h,i,j:[100]u32}
@(private="file")
Small :: struct {x,y:u32}

// A state of 4 KB at most, five datagrams, arrives as a single creation, with loss, while small
// objects created with it arrive as fast as they would alone.
@(test)
a_state_larger_than_a_datagram_arrives_whole_without_holding_back_small_ones :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    protocol:Protocol
    protocol_init(&protocol);defer protocol_destroy(&protocol)
    big_index,_:=serial.schema_add(&schema,Big)
    small_index,_:=serial.schema_add(&schema,Small)
    big_type,big_ok:=type_register(&protocol,"Big",{{schema=&schema,type=big_index}})
    small_type,small_ok:=type_register(&protocol,"Small",{{schema=&schema,type=small_index}})
    testing.expect(t,big_ok && small_ok && protocol.types[big_type].large && !protocol.types[small_type].large)
    protocol_seal(&protocol)

    for loss in ([2]f32{0,0.2}) {
        w:Test_World;test_world_init(&w,2,seed=3)
        server:=test_host(&w,{mode=.Server,protocol=&protocol,replication={max_objects=64}})
        client:=test_host(&w,{mode=.Client,protocol=&protocol,replication={max_objects=64}})
        on_server,on_client:=test_connect(&w,server,client)
        testing.expect(t,on_server!=0 && on_client!=0)
        test_line(&w.sim,0,{latency=0.02,loss=loss})
        big:Big
        for &v,i in big.a {v=u32(i*2654435761)}
        big.b,big.c,big.d,big.e,big.f,big.g,big.h,big.i,big.j=big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a
        smalls:[20]Small
        heavy,_:=object_create(server,{type=big_type,sources={0=&big}})
        light:[20]Object
        for &s,i in smalls {
            s={u32(i+1),u32(i*7+1)}
            light[i],_=object_create(server,{type=small_type,sources={0=&s}})
        }
        tick:=u32(0)
        step :: proc(w:^Test_World,server,client:^Host,tick:^u32) {
            tick^+=1
            host_publish(server,tick^)
            host_publish(client,tick^)
            test_step(w)
            host_poll(server)
            host_poll(client)
        }
        all_light :: proc(server,client:^Host,light:[]Object) -> bool {
            for o in light {
                if !test_replica_matches(server,client,o,false) {return false}
            }
            return true
        }
        // The small ones as fast as without the large one: within a few round trips.
        small_ticks,big_ticks:=-1,-1
        for i in 0..<600 {
            step(&w,server,client,&tick)
            if small_ticks<0 && all_light(server,client,light[:]) {small_ticks=i}
            if big_ticks<0 && test_replica_matches(server,client,heavy,false) {big_ticks=i}
            if small_ticks>=0 && big_ticks>=0 {break}
        }
        testing.expectf(t,small_ticks>=0 && small_ticks<(loss>0?60:4),"loss %v: the small objects took %d ticks",loss,small_ticks)
        testing.expectf(t,loss>0 || big_ticks>small_ticks,"the large state (%d ticks) went before the small ones (%d)",big_ticks,small_ticks)
        testing.expectf(t,big_ticks>=0,"loss %v: the large state never arrived whole",loss)
        // A change follows in parts, and only the changed fields go.
        for &v in big.c {v+=1}
        for &v in big.f {v~=0xffff}
        object_mark_dirty(server,heavy)
        matched:=false
        for _ in 0..<600 {
            step(&w,server,client,&tick)
            if test_replica_matches(server,client,heavy,false) {matched=true;break}
        }
        testing.expectf(t,matched,"loss %v: the change never arrived whole",loss)
        stats,_:=connection_stats(server,on_server)
        testing.expect(t,stats.objects_sent>21)
        test_world_destroy(&w)
    }
}

@(test)
bundles_each_and_retypes_publish_whole_before_targeted_events_without_allocations :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    context.allocator=mem.tracking_allocator(&track)
    schema:serial.Schema
    serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    proto:Protocol
    protocol_init(&proto);defer protocol_destroy(&proto)
    large,_:=serial.schema_add(&schema,Big)
    little,_:=serial.schema_add(&schema,Small)
    big_type,_:=type_register(&proto,"Big",{{schema=&schema,type=large}})
    small_type,_:=type_register(&proto,"Small",{{schema=&schema,type=little}})
    event,_:=event_register(&proto,"Impact",&schema,little,{.Reliable})
    protocol_seal(&proto)
    w:Test_World;test_world_init(&w,2,seed=11);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,protocol=&proto,replication={max_objects=8,max_updates=1}})
    client:=test_host(&w,{mode=.Client,protocol=&proto,replication={max_objects=8}})
    on,_:=test_connect(&w,server,client)
    if !testing.expect(t,on!=0) {return}
    for endpoint in 0..<2 {
        test_line(&w.sim,endpoint,{latency=0.02,loss=0.15,duplicate=0.3,reorder=0.25,reorder_delay=0.03})
    }
    big:Big
    for &v,i in big.a {v=u32((i+1)*2654435761)}
    big.b,big.c,big.d,big.e,big.f,big.g,big.h,big.i,big.j=big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a
    small:=Small{42,19}
    // The first that are as large make the buffers of the streams grow.
    WARM :: 240
    grown:[3]Object
    for &object in grown {
        object,_=object_create(server,{type=big_type,sources={0=&big}})
        event_send(server,event,object,&small)
    }
    for tick in u32(1)..=WARM {
        if tick==WARM/2 {for object in grown {object_destroy(server,object)}}
        host_publish(server,tick)
        host_publish(client,tick)
        test_step(&w)
        host_poll(server);host_poll(client)
    }
    for object in grown {testing.expect(t,!object_valid(client,object))}
    allocated:=track.total_memory_allocated
    parent,_:=object_create(server,{type=small_type,sources={0=&small}})
    child,_:=object_create(server,{type=big_type,sources={0=&big},parent=parent})
    leaf,_:=object_create(server,{type=small_type,parent=child})
    each,_:=object_create(server,{type=big_type,sources={0=&big},simulation=.Each})
    object_destroy(server,each)
    event_send(server,event,child,&small)
    created,heard,retyped,once:=0,0,false,0
    for tick in u32(1)..=600 {
        if tick==250 {
            testing.expect_value(t,object_retype(server,parent,big_type,{0=&big}),Error.None)
            testing.expect_value(t,event_send(server,event,parent,&small),Error.None)
        }
        host_publish(server,WARM+tick)
        host_publish(client,WARM+tick)
        test_step(&w)
        host_poll(server)
        before:=created
        for &command in host_poll(client) {
            #partial switch command.kind {
            case .Object_Created:
                if command.type==big_type {
                    result:Big
                    testing.expect(t,object_read(client,&command,0,&result) && result==big)
                    testing.expect_value(t,command.mask,proto.types[big_type].all)
                }
                if command.object==each {
                    testing.expect(t,command.simulation==.Each && command.type==big_type)
                    once+=1
                } else if command.retyped {
                    testing.expect(t,!retyped && command.object==parent && command.type==big_type)
                    retyped=true
                } else {
                    testing.expect(t,created<3 && command.object==([3]Object{parent,child,leaf})[created])
                    created+=1
                }
            case .Event:
                testing.expect(t,created==3 && (command.object==child || command.object==parent && retyped))
                heard+=1
            case .Disconnected,.Object_Updated,.Object_Destroyed:
                testing.expect(t,false,"unexpected command for an immutable snapshot")
            }
        }
        testing.expect(t,created==before || created-before==3)
        testing.expect(t,object_valid(client,parent)==object_valid(client,leaf))
        if tick>=250 && !retyped {testing.expect_value(t,object_type(client,parent),small_type)}
    }
    testing.expect(t,created==3 && retyped && heard==2 && once==1)
    testing.expect(t,test_replica_matches(server,client,parent,false))
    // A loss where there was none yet makes a list of what is missing, of 128 bytes, and more records in
    // flight than ever before make theirs grow.
    testing.expectf(t,track.total_memory_allocated-allocated<4<<10,"%d bytes allocated",track.total_memory_allocated-allocated)
}

@(test)
an_uncommitted_large_snapshot_can_be_replaced_or_cancelled :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    proto:Protocol
    protocol_init(&proto);defer protocol_destroy(&proto)
    large,_:=serial.schema_add(&schema,Big)
    type,_:=type_register(&proto,"Big",{{schema=&schema,type=large}})
    little,_:=serial.schema_add(&schema,Small)
    event,_:=event_register(&proto,"Notice",&schema,little,{.Reliable})
    protocol_seal(&proto)
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,protocol=&proto,replication={max_objects=1}})
    client:=test_host(&w,{mode=.Client,protocol=&proto,replication={max_objects=1}})
    on,_:=test_connect(&w,server,client)
    test_line(&w.sim,0,{latency=0.05})
    old,_:=object_create(server,{type=type})
    fresh:Object
    notice:=Small{12,34}
    count:=0
    for tick in u32(1)..=120 {
        switch tick {
        case 2: object_destroy(server,old)
        case 4:
            fresh,_=object_create(server,{type=type,simulation=.Lent})
            testing.expect(t,fresh!=0 && fresh!=old)
            testing.expect_value(t,event_send(server,event,fresh,&notice),Error.None)
        case 5: object_set_filter(server,fresh,.None)
        case 30: object_set_filter(server,fresh,.Always)
        case 31: authority_grant(server,fresh,on)
        }
        host_publish(server,tick)
        host_publish(client,tick)
        test_step(&w)
        host_poll(server)
        for command in host_poll(client) {
            testing.expect(t,command.kind!=.Event,"an event for a cancelled snapshot reached a later scope")
            if command.kind==.Object_Created {
                testing.expect(t,command.object==fresh && command.role==.Held && tick>31)
                count+=1
            }
        }
    }
    testing.expect_value(t,count,1)
}

@(test)
ready_families_share_a_snapshot_and_overflow_waits_for_its_parent :: proc(t:^testing.T) {
    s:=new(Scene);defer free(s)
    scene_init(s,1,{max_objects=256})
    defer scene_destroy(s)
    first,_:=object_create(s.server,{type=s.tp.prop})
    object_create(s.server,{type=s.tp.prop,parent=first})
    root,_:=object_create(s.server,{type=s.tp.prop})
    children:[150]Object
    for &child in children {child,_=object_create(s.server,{type=s.tp.prop,parent=root})}
    tick:=u32(0)
    scene_tick(s,&tick)
    pr:=&s.server.back.peers[0].repl
    testing.expect(t,pr.bundle.count==CREATE_MEMBERS && pr.link[2]==.Staging)
    for _ in 0..<40 {scene_tick(s,&tick)}
    for child in children {testing.expect(t,object_valid(s.clients[0],child))}
    testing.expect(t,object_valid(s.clients[0],first) && object_valid(s.clients[0],root))
}

@(test)
a_family_larger_than_the_reliable_byte_limit_commits_in_order :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    proto:Protocol
    protocol_init(&proto);defer protocol_destroy(&proto)
    index,_:=serial.schema_add(&schema,Big)
    type,_:=type_register(&proto,"Big",{{schema=&schema,type=index}})
    protocol_seal(&proto)
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,protocol=&proto,replication={max_objects=32}})
    client:=test_host(&w,{mode=.Client,protocol=&proto,replication={max_objects=32}})
    on,_:=test_connect(&w,server,client)
    if !testing.expect(t,on!=0) {return}
    big:Big
    for &v,i in big.a {v=u32((i+1)*2654435761)}
    big.b,big.c,big.d,big.e,big.f,big.g,big.h,big.i,big.j=big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a,big.a
    chain:[24]Object
    parent:Object
    for &object in chain {
        object,_=object_create(server,{type=type,sources={0=&big},parent=parent})
        parent=object
    }
    count:=0
    for tick in u32(1)..=600 {
        host_publish(server,tick)
        host_publish(client,tick)
        test_step(&w)
        host_poll(server)
        for &cmd in host_poll(client) {
            testing.expect(t,cmd.kind!=.Disconnected)
            if cmd.kind!=.Object_Created {continue}
            testing.expect(t,count<len(chain) && chain[count]==cmd.object)
            received:Big
            testing.expect(t,object_read(client,&cmd,0,&received) && received==big)
            count+=1
        }
        if count==len(chain) {break}
    }
    testing.expect(t,count==len(chain) && server.back.peers[0].repl.bundle.id>1)
}
