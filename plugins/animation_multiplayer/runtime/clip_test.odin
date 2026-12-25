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
    sockets:core.Table(anim.Attachment_Socket),
    names:core.Table(core.Name),
    inputs:multiplayer.Remote_Inputs,
    spawns:multiplayer.Net_Spawns,
    outbox:multiplayer.Net_Outbox,
    hierarchy:core.Hierarchy,
    time:core.Time,
}

// A stationary prop can gain its first clock after its object is already on the client.
@(test)
a_replicated_prop_gains_a_clip_and_changes_its_clock_over_the_wire :: proc(t:^testing.T) {
    p:=new(Clip_Pair)
    defer free(p)
    defer clip_pair_free(p)
    if !clip_pair_init(t,p) {return}
    server,client:=&p.ends[0],&p.ends[1]
    door:=clip_pair_entity(server,9,replicated=true)
    if !clip_pair_join(t,p) {return}
    row:=anim.Clip_Played{asset={7,9},clip=base.name_hash("open"),next_clip=base.name_hash("close"),
        start_tick=40,start_time=.75,speed=-1,fade=.125,serial=1,flags={.Playing}}
    clip_pair_run(p,39)
    testing.expect(t,core.count(&client.remotes)==1 && core.count(&client.clips)==0)
    core.add(&server.clips,door,row)
    for stopped in ([2]bool{false,true}) {
        if stopped {
            row.serial,row.start_tick,row.flags=2,80,{.Stop}
            row.start_time,row.next_clip=0,0
            core.edit(&server.clips,door)^=row
        }
        clip_pair_run(p,40)
        if !testing.expect_value(t,core.count(&client.clips),1) {return}
        testing.expect_value(t,core.at(&client.clips,0),row)
        testing.expect(t,core.has(&client.remotes,core.entity_at(&client.clips,0)))
    }
    testing.expect(t,p.problems[0].count==0 && p.problems[1].count==0)
}

// A server and a client over a simulated link; the client connects with clip_pair_join.
@(private)
Clip_Pair :: struct {
    ends:[2]Clip_World,
    sessions:[2]multiplayer.Net_Session,
    problems:[2]core.Problems,
    app:host.App,
    network:transport.Sim_Network,
    tick:u64,
}

@(private)
clip_pair_init :: proc(t:^testing.T,p:^Clip_Pair) -> bool {
    if !testing.expect(t,transport.sim_init(&p.network,2)) {return false}
    p.app={allocator=context.allocator,tick_dt=1.0/60}
    for &w,i in p.ends {
        test_world_init(t,&w) or_return
        p.sessions[i].opened=true
        if !testing.expect(t,multiplayer.net_test_session(&p.sessions[i],&w,&w.made_of,&p.app,
            &p.network,i,.Server if i==0 else .Client)) {return false}
    }
    return true
}

@(private)
clip_pair_free :: proc(p:^Clip_Pair) {
    for &w,i in p.ends {
        multiplayer.net_session_free(&p.sessions[i])
        test_world_destroy(&w)
    }
    transport.sim_destroy(&p.network)
}

@(private)
clip_pair_join :: proc(t:^testing.T,p:^Clip_Pair) -> bool {
    return testing.expect_value(t,wire.host_connect(&p.sessions[1].host,transport.address_memory(0)),wire.Error.None)
}

@(private)
clip_pair_run :: proc(p:^Clip_Pair,ticks:int) {
    for _ in 0..<ticks {
        p.tick+=1
        p.network.now=f64(p.tick)/60
        for &s in p.sessions {wire.host_update(&s.host,p.network.now)}
        for &w,i in p.ends {
            ref:=test_world_ref(&w)
            w.time={tick=p.tick,dt=1.0/60,playing=true}
            p.app.info=&w.made_of
            s:=&p.sessions[i]
            s.now=p.network.now
            test_world_settle(&w)
            multiplayer.net_test_poll(s,ref,&p.app,&w.inputs)
            test_world_settle(&w)
            multiplayer.net_tick_head(ref,&p.app,s,&w.inputs,nil,nil,&p.problems[i])
            test_world_settle(&w)
            multiplayer.net_tick_tail(ref,s,&w.outbox,&w.spawns,&p.problems[i])
            test_world_settle(&w)
        }
    }
}

// An entity that replicates, or a named part of one that does not.
@(private)
clip_pair_entity :: proc(w:^Clip_World,id:base.Entity_Id,parent:=core.NONE,part:="",replicated:=false) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    if id!=0 {core.add(&w.ids,e,core.Id{id})}
    if parent!=core.NONE {core.add(&w.parents,e,core.Parent{entity=parent})}
    if replicated {core.add(&w.objects,e,multiplayer.Replicate{audience=.Always,priority=1,radius=1})}
    if part!="" {
        name:core.Name
        base.text_set(name.text[:],part)
        core.add(&w.names,e,name)
    }
    test_world_settle(w)
    return e
}

@(test)
pose_source_and_bone_attachment_remap_rig_over_the_wire :: proc(t:^testing.T) {
    p:=new(Clip_Pair)
    defer free(p)
    defer clip_pair_free(p)
    if !clip_pair_init(t,p) {return}
    server,client:=&p.ends[0],&p.ends[1]
    // Burn an entity slot on the client so replica handles differ from server handles.
    core.create(&client.entities)
    rig:=clip_pair_entity(server,0,replicated=true)
    head,hatch:=clip_pair_entity(server,0,rig,replicated=true),clip_pair_entity(server,0,rig,replicated=true)
    core.add(&server.pose_sources,head,anim.Pose_Source{rig=rig})
    mount:=anim.BONE_ATTACHMENT_DEFAULT
    mount.rig=rig
    mount.bone=anim.bone_ref("tag_attach_hatch_le")
    core.add(&server.attachments,hatch,mount)
    test_world_settle(server)
    if !clip_pair_join(t,p) {return}
    clip_pair_run(p,60)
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
    testing.expect(t,p.problems[0].count==0 && p.problems[1].count==0)
}

// The rig of a modular head and of a weapon is the mesh below the body, which does not replicate:
// each end names its own, what the prefab of the client brought stays, also while the server names
// a mesh the client cannot find, and the rest of the row follows the server.
@(test)
rigs_that_are_parts_of_a_body_keep_their_attachments_on_every_end :: proc(t:^testing.T) {
    p:=new(Clip_Pair)
    defer free(p)
    defer clip_pair_free(p)
    if !clip_pair_init(t,p) {return}
    server,client:=&p.ends[0],&p.ends[1]
    for _ in 0..<4 {core.create(&client.entities)}
    Rigged :: struct {body,mesh,arms,head,weapon:core.Entity}
    make_rigged :: proc(w:^Clip_World,server:bool) -> (r:Rigged) {
        r.body=clip_pair_entity(w,11,replicated=server)
        r.mesh=clip_pair_entity(w,0,r.body,"Mesh")
        r.arms=clip_pair_entity(w,0,r.body,"Arms")
        r.head=clip_pair_entity(w,12,replicated=server)
        r.weapon=clip_pair_entity(w,13,replicated=server)
        core.add(&w.pose_sources,r.head,anim.Pose_Source{rig=r.mesh})
        mount:=anim.BONE_ATTACHMENT_DEFAULT
        mount.rig=r.mesh
        base.text_set(mount.socket[:],"hip")
        core.add(&w.attachments,r.weapon,mount)
        test_world_settle(w)
        return
    }
    ours,theirs:=make_rigged(server,true),make_rigged(client,false)
    expect :: proc(t:^testing.T,p:^Clip_Pair,theirs:Rigged,rig:core.Entity,blend:f32,what:string) {
        source,has_source:=core.get(&p.ends[1].pose_sources,theirs.head)
        mount,has_mount:=core.get(&p.ends[1].attachments,theirs.weapon)
        testing.expectf(t,has_source && source.rig==theirs.mesh,"%s: the head follows %v, not %v",what,source.rig,theirs.mesh)
        testing.expectf(t,has_mount && mount.rig==rig && mount.blend==blend && base.text_get(mount.socket[:])=="hip",
            "%s: the weapon hangs from %v, not %v, with blend %v",what,mount.rig,rig,mount.blend)
    }
    if !clip_pair_join(t,p) {return}
    clip_pair_run(p,60)
    testing.expect(t,core.has(&client.links,theirs.weapon) && core.has(&client.links,theirs.head))
    expect(t,p,theirs,theirs.mesh,0,"as authored")
    row:=core.edit(&server.attachments,ours.weapon)
    row.rig,row.blend=ours.arms,.125
    clip_pair_run(p,30)
    expect(t,p,theirs,theirs.arms,.125,"moved to the arms")
    // A mesh only the server has.
    our_cape:=clip_pair_entity(server,0,ours.body,"Cape")
    row=core.edit(&server.attachments,ours.weapon)
    row.rig,row.blend=our_cape,.0625
    clip_pair_run(p,30)
    expect(t,p,theirs,theirs.arms,.0625,"moved to a part the client lacks")
    cape:=clip_pair_entity(client,0,theirs.body,"Cape")
    clip_pair_run(p,30)
    expect(t,p,theirs,cape,.0625,"once it has it")
    testing.expect(t,p.problems[0].count==0 && p.problems[1].count==0)
}

// The socket attach asked is in the state of the entity: a client that joins later sees the weapon
// drawn, and hears it holstered.
@(test)
the_socket_of_a_drawn_weapon_reaches_who_joins_later :: proc(t:^testing.T) {
    p:=new(Clip_Pair)
    defer free(p)
    defer clip_pair_free(p)
    if !clip_pair_init(t,p) {return}
    server,client:=&p.ends[0],&p.ends[1]
    core.create(&client.entities)
    body:=clip_pair_entity(server,11,replicated=true)
    weapon:=clip_pair_entity(server,13,replicated=true)
    mount:=anim.BONE_ATTACHMENT_DEFAULT
    mount.rig=body
    base.text_set(mount.socket[:],"hip")
    core.add(&server.attachments,weapon,mount)
    drawn:=anim.Attachment_Socket{blend=.125}
    base.text_set(drawn.socket[:],"hand")
    core.add(&server.sockets,weapon,drawn)
    clip_pair_run(p,30)
    if !clip_pair_join(t,p) {return}
    clip_pair_run(p,60)
    if !testing.expect_value(t,core.count(&client.sockets),1) {return}
    testing.expect_value(t,core.at(&client.sockets,0),drawn)
    replica:=core.entity_at(&client.sockets,0)
    testing.expect(t,core.has(&client.attachments,replica) && core.has(&client.remotes,replica))
    core.edit(&server.sockets,weapon)^={blend=.0625}
    clip_pair_run(p,30)
    testing.expect_value(t,core.at(&client.sockets,0),anim.Attachment_Socket{blend=.0625})
    // One that only comes to be drawn once the client has it widens its type.
    core.remove(&server.sockets,weapon)
    clip_pair_run(p,30)
    testing.expect_value(t,core.count(&client.sockets),0)
    core.add(&server.sockets,weapon,drawn)
    clip_pair_run(p,30)
    testing.expect(t,core.count(&client.sockets)==1 && core.at(&client.sockets,0)==drawn)
    testing.expect(t,p.problems[0].count==0 && p.problems[1].count==0)
}
