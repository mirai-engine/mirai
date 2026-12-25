package animation_multiplayer

import "core:testing"
import "mirai:core"
import "mirai:engine/scene"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:transport"
import anim "plugins:animation/runtime"
import multiplayer "plugins:multiplayer/runtime"

@(private)
@(test_world)
Clip_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    transforms:core.Table(core.Transform),
    worlds:core.Table(core.World_Transform),
    targets:core.Table(core.Pose_Target),
    motions:core.Table(core.Motion),
    parents:core.Table(core.Parent),
    disabled:core.Table(core.Disabled),
    instances:core.Table(scene.Prefab_Instance),
    pendings:core.Table(scene.Prefab_Pending),
    objects:core.Table(multiplayer.Replicate),
    predicted:core.Table(multiplayer.Predicted_Spawn),
    links:core.Table(multiplayer.Net_Link),
    remotes:core.Table(core.Remote),
    clips:core.Table(anim.Clip_Played),
    pose_sources:core.Table(anim.Pose_Source),
    attachments:core.Table(anim.Bone_Attachment),
    inputs:multiplayer.Remote_Inputs,
    spawns:multiplayer.Net_Spawns,
    outbox:multiplayer.Net_Outbox,
    hierarchy:core.Hierarchy,
    time:core.Time,
}

// A stationary prop can gain its first clock after its object is already on the client.
@(test)
a_replicated_prop_gains_a_clip_and_changes_its_clock_over_the_wire :: proc(t:^testing.T) {
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2)) {return}
    defer transport.sim_destroy(&network)
    ends:[2]Clip_World
    sessions:=make([]multiplayer.Net_Session,2)
    defer delete(sessions)
    problems:[2]core.Problems
    app:=host.App{allocator=context.allocator,tick_dt=1.0/60}
    for &w,i in ends {
        if !test_world_init(t,&w) {return}
        sessions[i].opened=true
        if !testing.expect(t,multiplayer.net_test_session(&sessions[i],&w,&w.made_of,&app,
            &network,i,.Server if i==0 else .Client)) {return}
    }
    defer for &w,i in ends {
        multiplayer.net_session_free(&sessions[i])
        test_world_destroy(&w)
    }
    server,client:=&ends[0],&ends[1]
    door:=core.create(&server.entities)
    core.add(&server.ids,door,core.Id{9})
    core.add(&server.transforms,door,core.TRANSFORM_IDENTITY)
    core.add(&server.objects,door,multiplayer.Replicate{audience=.Always,priority=1,radius=1})
    test_world_settle(server)
    if !testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),
        wire.Error.None) {return}
    row:=anim.Clip_Played{asset={7,9},clip=base.name_hash("open"),next_clip=base.name_hash("close"),
        start_tick=40,start_time=.75,speed=-1,fade=.125,serial=1,flags={.Playing}}
    for tick in 1..=120 {
        network.now=f64(tick)/60
        for &s in sessions {wire.host_update(&s.host,network.now)}
        if tick==40 {
            testing.expect(t,core.count(&client.remotes)==1 && core.count(&client.clips)==0)
            core.add(&server.clips,door,row)
        }
        if tick==80 || tick==120 {
            if !testing.expect_value(t,core.count(&client.clips),1) {return}
            testing.expect_value(t,core.at(&client.clips,0),row)
            testing.expect(t,core.has(&client.remotes,core.entity_at(&client.clips,0)))
            if tick==80 {
                row.serial,row.start_tick,row.flags=2,80,{.Stop}
                row.start_time,row.next_clip=0,0
                core.edit(&server.clips,door)^=row
            }
        }
        for &w,i in ends {
            ref:=test_world_ref(&w)
            w.time={tick=u64(tick),dt=1.0/60,playing=true}
            app.info=&w.made_of
            s:=&sessions[i]
            s.now=network.now
            multiplayer.net_test_poll(s,ref,&app,&w.inputs)
            test_world_settle(&w)
            multiplayer.net_tick_head(ref,&app,s,&w.inputs,nil,nil,&problems[i])
            test_world_settle(&w)
            multiplayer.net_tick_tail(ref,s,&w.outbox,&w.spawns,&problems[i])
            test_world_settle(&w)
        }
    }
    testing.expect(t,problems[0].count==0 && problems[1].count==0)
}

@(test)
pose_source_and_bone_attachment_remap_rig_over_the_wire :: proc(t:^testing.T) {
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2)) {return}
    defer transport.sim_destroy(&network)
    ends:[2]Clip_World
    sessions:=make([]multiplayer.Net_Session,2)
    defer delete(sessions)
    problems:[2]core.Problems
    app:=host.App{allocator=context.allocator,tick_dt=1.0/60}
    for &w,i in ends {
        if !test_world_init(t,&w) {return}
        sessions[i].opened=true
        if !testing.expect(t,multiplayer.net_test_session(&sessions[i],&w,&w.made_of,&app,
            &network,i,.Server if i==0 else .Client)) {return}
    }
    defer for &w,i in ends {
        multiplayer.net_session_free(&sessions[i])
        test_world_destroy(&w)
    }
    server,client:=&ends[0],&ends[1]
    // Burn an entity slot on the client so replica handles differ from server handles.
    _ = core.create(&client.entities)
    test_world_settle(client)
    rig:=core.create(&server.entities)
    head:=core.create(&server.entities)
    hatch:=core.create(&server.entities)
    core.add(&server.transforms,rig,core.TRANSFORM_IDENTITY)
    core.add(&server.transforms,head,core.TRANSFORM_IDENTITY)
    core.add(&server.transforms,hatch,core.TRANSFORM_IDENTITY)
    core.add(&server.parents,head,core.Parent{entity=rig})
    core.add(&server.parents,hatch,core.Parent{entity=rig})
    core.add(&server.objects,rig,multiplayer.Replicate{audience=.Always,priority=1,radius=1})
    core.add(&server.objects,head,multiplayer.Replicate{audience=.Always,priority=1,radius=1})
    core.add(&server.objects,hatch,multiplayer.Replicate{audience=.Always,priority=1,radius=1})
    core.add(&server.pose_sources,head,anim.Pose_Source{rig=rig})
    mount:=anim.BONE_ATTACHMENT_DEFAULT
    mount.rig=rig
    mount.bone=anim.bone_ref("tag_attach_hatch_le")
    core.add(&server.attachments,hatch,mount)
    test_world_settle(server)
    if !testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),
        wire.Error.None) {return}
    for tick in 1..=60 {
        network.now=f64(tick)/60
        for &s in sessions {wire.host_update(&s.host,network.now)}
        for &w,i in ends {
            ref:=test_world_ref(&w)
            w.time={tick=u64(tick),dt=1.0/60,playing=true}
            app.info=&w.made_of
            s:=&sessions[i]
            s.now=network.now
            multiplayer.net_test_poll(s,ref,&app,&w.inputs)
            test_world_settle(&w)
            multiplayer.net_tick_head(ref,&app,s,&w.inputs,nil,nil,&problems[i])
            test_world_settle(&w)
            multiplayer.net_tick_tail(ref,s,&w.outbox,&w.spawns,&problems[i])
            test_world_settle(&w)
        }
    }
    if !testing.expect_value(t,core.count(&client.pose_sources),1) {return}
    if !testing.expect_value(t,core.count(&client.attachments),1) {return}
    client_head:=core.entity_at(&client.pose_sources,0)
    client_hatch:=core.entity_at(&client.attachments,0)
    client_rig:=core.at(&client.pose_sources,0).rig
    testing.expect(t,client_rig!=core.NONE && client_rig!=rig)
    testing.expect(t,core.has(&client.remotes,client_rig))
    replicated_attach:=core.at(&client.attachments,0)
    testing.expect_value(t,replicated_attach.rig,client_rig)
    testing.expect_value(t,base.text_get(replicated_attach.bone.path[:]),"tag_attach_hatch_le")
    parent_head,_:=core.get(&client.parents,client_head)
    parent_hatch,_:=core.get(&client.parents,client_hatch)
    testing.expect_value(t,parent_head.entity,client_rig)
    testing.expect_value(t,parent_hatch.entity,client_rig)
    testing.expect(t,problems[0].count==0 && problems[1].count==0)
}
