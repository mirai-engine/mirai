package anim

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

@(private="file")
CROWD_BONES :: 64
@(private="file")
CROWD_MESH :: base.Asset_Id{0xf15,2}
@(private="file")
CROWD_SWIM :: base.Asset_Id{0xf15,3}

// Fish of one species that swim one clip, each from a phase of its own, in front of the camera.
// The spine is a chain every bone of which turns, but for the first, where every joint of the
// mesh is: their palettes stay at bind, so the presentation runs whole without a device.
@(private="file")
Crowd :: struct {
    app:host.App,
    f:Clip_Test,
    rigs:[]core.Entity,
    cache:Skin_Runtime,
    state:Skin_Instances,
    budget:Budget_Runtime,
    view:core.View,
    // Tables the presentation reads that hold nothing here.
    hidden:core.Table(erender.Hidden),elsewhere:core.Table(erender.Drawn_Elsewhere),cameras:core.Table(erender.Camera),
}

@(private="file")
crowd_init :: proc(t:^testing.T,c:^Crowd,name:string,count:int) -> bool {
    directory:=base.test_folder(t,name)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    KEYS :: 16
    bones:[CROWD_BONES]asset.Skeleton_Bone
    joints:[CROWD_BONES]asset.Rig_Joint
    keys:[CROWD_BONES][KEYS]lib.Keyframe
    tracks:[CROWD_BONES-1]asset.Animation_Track_Desc
    for &bone,i in bones {
        path:=fmt.tprintf("spine%d",i)
        bone={parent=i32(i)-1,translation={0,0,.02},rotation=1,scale={1,1,1},target=base.name_hash(path)}
        base.text_set(bone.path[:],path);base.text_set(bone.name[:],path)
        joints[i]={node=0,inverse_bind=mm.MAT4_IDENTITY}
        joints[i].inverse_bind[2,3]=-.02
        if i==0 {continue}
        for &key,k in keys[i] {
            at:=f32(k)/(KEYS-1)
            key={time=at,value=lib.quat_vec4(mm.quat_axis_angle({0,1,0},.05*mm.sin_det(mm.TAU*(at+f32(i)/CROWD_BONES))))}
        }
        tracks[i-1]={target=path,property=.Rotation,keys=keys[i][:]}
    }
    skeleton:=base.Asset_Id{0xf15,1}
    vertices:=[3]asset.Vertex{{position={-1,0,0},color=0xffffffff},{position={1,0,0},color=0xffffffff},{position={0,1,0},color=0xffffffff}}
    influences:[3]asset.Skin_Vertex
    for &influence in influences {influence.weights[0]=255}
    marker:=asset.Animation_Marker_Desc{time=.5,name="beat"}
    clip:=asset.Animation_Clip_Desc{name="swim",tracks=tracks[:],markers={marker}}
    if !testing.expect_value(t,asset.skeleton_save(fmt.tprintf("%s/fish.skeleton",directory),&types,{id=skeleton,bones=bones[:]}),asset.Error.None) ||
        !testing.expect_value(t,rig_mesh_save(fmt.tprintf("%s/fish.mesh",directory),&types,{id=CROWD_MESH,skeleton=skeleton,joints=joints[:]},vertices[:],{0,1,2},influences[:]),asset.Error.None) ||
        !testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/swim.anim",directory),&types,{id=CROWD_SWIM,clips={clip}}),asset.Error.None) {return false}
    c.app={assets=new(host.Assets),renderer=new(erender.Renderer),allocator=context.allocator}
    if !testing.expect(t,host.assets_init(c.app.assets,{root=directory})) || !testing.expect(t,host.content_animation_wait(&c.app,CROWD_SWIM)!=nil) {return false}
    c.app.assets.index[CROWD_MESH]={kind=.Mesh,index=u32(len(c.app.assets.meshes))}
    if !testing.expect(t,base.region_grow(&c.app.assets.regions[0],&c.app.assets.meshes)) {return false}
    append(&c.app.assets.meshes,host.Assets_Mesh{handle=1,bounds_min=-1,bounds_max=1,skeleton=skeleton})
    if !clip_test_init(t,&c.f,&c.app) {return false}
    c.view=core.VIEW_DEFAULT;c.view.position={};c.view.size={1920,1080}
    c.f.simulation.items[0]={position={0,0,-10},ahead={0,0,-10}};c.f.simulation.count=1
    c.rigs=make([]core.Entity,count)
    for &rig,i in c.rigs {
        rig=core.create(&c.f.entities)
        place:=core.TRANSFORM_IDENTITY;place.position={f32(i%10)-4.5,f32(i/10%5)-2,-8-f32(i/50)*.8}
        core.add(&c.f.transforms,rig,place)
        core.add(&c.f.worlds,rig,core.World_Transform{core.to_math(place),core.to_math(place)})
        core.add(&c.f.meshes,rig,{mesh=CROWD_MESH})
        animation:=ANIMATION_DEFAULT;animation.asset=CROWD_SWIM;animation.fade=0
        core.add(&c.f.animations,rig,animation)
    }
    test_world_settle(&c.f.w)
    crowd_tick(c)
    for rig,i in c.rigs {
        state:=constraint_playing(core.ref(&c.f.playback),rig)
        if !testing.expectf(t,state!=nil && state.pose_count==CROWD_BONES+1,"%v",core.problems_list(c.f.problems)) {return false}
        state.fader.current.time=f32((i*7919)%5003)/5003
    }
    crowd_tick(c)
    return true
}

@(private="file")
crowd_destroy :: proc(c:^Crowd) {
    skin_instances_free(&c.state);skin_runtime_free(&c.cache);budget_runtime_free(&c.budget)
    delete(c.rigs)
    if c.f.app!=nil {clip_test_destroy(&c.f)}
    host.app_content_destroy(&c.app)
    if c.app.assets!=nil {host.assets_destroy(c.app.assets);free(c.app.assets)}
    free(c.app.renderer)
}

@(private="file")
crowd_tick :: proc(c:^Crowd) {
    clear(&c.f.events.items)
    clip_tick(&c.f,1.0/60)
}

@(private="file")
crowd_draw :: proc(c:^Crowd,alpha:f32) {
    f:=&c.f
    animation_skin(core.read(&f.meshes),core.read(&f.sources),core.read(&f.parents),core.read(&f.worlds),&f.lives,
        core.read(&c.hidden),core.read(&c.elsewhere),&c.cache,&c.state,c.app.assets,c.app.renderer,nil,nil,context.allocator,
        f.time,{dt=1.0/60,alpha=alpha},core.ref(&f.playback),{},f.problems,nil,&c.budget,f.budget,nil,
        {},core.ref(&c.view),&c.app,{},{},nil,nil,core.read(&c.cameras),nil,{})
}

// The poses the rigs of c show in its last tick, each once.
@(private="file")
crowd_poses :: proc(c:^Crowd) -> int {
    seen:map[u64]bool;defer delete(seen)
    for &state in c.f.playback.states {seen[state.posed[0]]=true}
    return len(seen)
}

// More fish than the phases of their clip show the pose of the nearest phase to their clock, each
// always the same one, and a palette a phase; everything but the pose is as if each were alone.
@(test)
a_crowd_shares_the_poses_of_the_phases_of_its_clip :: proc(t:^testing.T) {
    FISH :: 60
    c,alone:=new(Crowd),new(Crowd)
    defer {crowd_destroy(c);crowd_destroy(alone);free(c);free(alone)}
    if !crowd_init(t,c,"crowd-shared",FISH) || !crowd_init(t,alone,"crowd-alone",FISH) {return}
    c.f.budget,alone.f.budget=ANIMATION_BUDGET_CONFIG_DEFAULT,ANIMATION_BUDGET_CONFIG_DEFAULT
    alone.f.budget.crowd_phases=0
    // Fish of every size, one that gameplay reads and one a step edits.
    READ,EDITED :: 7,11
    for w in ([2]^Crowd{c,alone}) {
        for rig,i in w.rigs {
            place:=core.edit(&w.f.worlds,rig);place.scale=1+f32(i%4)*.25;place.previous=place.transform
        }
        core.add(&w.f.reads,w.rigs[READ],Pose_Read{})
        test_world_settle(&w.f.w)
    }
    for phases in ([2]u16{16,32}) {
        c.f.budget.crowd_phases=phases
        held:[FISH]u32
        // The spine turns .05 at most, TAU times a second, and the clip keeps it within 4e-3 of that.
        limit:=f32(.05)*mm.TAU*CROWD_HOLD/f32(phases)+2*4e-3
        for tick in 0..<130 {
            stable:=tick>=4
            saved:=context
            if stable {context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()}
            crowd_tick(c);crowd_tick(alone)
            crowd_draw(c,.5)
            context=saved
            crowd_draw(alone,.5)
            if !testing.expectf(t,crowd_poses(c)<=int(phases)+1 && crowd_poses(alone)==FISH,"tick %d: %d poses",tick,crowd_poses(c)) {return}
            testing.expect_value(t,len(c.f.events.items),len(alone.f.events.items))
            heads,far:=FISH,f32(0)
            for &work in c.state.work {if work.next!=0 {heads-=1}}
            for rig,i in c.rigs {
                state,own:=constraint_playing(core.ref(&c.f.playback),rig),constraint_playing(core.ref(&alone.f.playback),alone.rigs[i])
                testing.expect(t,state.time==own.time)
                for bone,b in playing_pose(state,.Local) {far=max(far,mm.quat_angle(bone.rotation,playing_pose(own,.Local)[b].rotation))}
                if i==READ {testing.expect(t,state.phase==0 && slice.equal(playing_pose(state,.Local),playing_pose(own,.Local)))} else {
                    if tick>0 {testing.expectf(t,state.phase==held[i],"tick %d, fish %d: phase %d after %d",tick,i,state.phase,held[i])}
                    held[i]=state.phase
                    first:=constraint_playing(core.ref(&c.f.playback),c.rigs[0])
                    place:=(state.time-first.time)*f32(phases)
                    if place<0 {place+=f32(phases)}
                    away:=abs(place-f32(state.phase-1))
                    testing.expect(t,state.phase>0 && min(away,f32(phases)-away)<=CROWD_HOLD+1e-3)
                }
                // What it is drawn with is its own pose, at its own place and size.
                instance:=core.entity_map_get(&c.state.instances,rig)
                direct:[CROWD_BONES+1]mm.Transform
                testing.expect(t,instance!=nil && rig_draw_bones(state,instance.drawn,.5,direct[:]))
                for bone,b in direct {
                    got:=instance.world[b]
                    if linalg.length(got.position-bone.position)>1e-5 || mm.quat_angle(got.rotation,bone.rotation)>1e-5 || linalg.length(got.scale-bone.scale)>1e-5 {
                        testing.expectf(t,false,"tick %d, fish %d, bone %d: %v, alone %v",tick,i,b,got,bone)
                        return
                    }
                }
            }
            testing.expectf(t,far>0 && far<=limit,"tick %d: %v radians from its clock, limit %v",tick,far,limit)
            // Its palettes are built once a pose, but in the first frame, whose previous poses were apart.
            if tick>0 {testing.expectf(t,heads<=int(phases)+1,"tick %d: %d palettes",tick,heads)}
        }
    }
    // An edited pose is of its rig alone, and fewer fish than phases keep their clocks.
    edited:=constraint_playing(core.ref(&c.f.playback),c.rigs[EDITED])
    edited.finished=0
    testing.expect(t,len(rig_local_pose(&c.f.playback,c.rigs[EDITED]))>0 && edited.posed[0]==0)
    c.f.budget.crowd_phases=FISH
    crowd_tick(c);crowd_tick(alone)
    for rig,i in c.rigs {
        state,own:=constraint_playing(core.ref(&c.f.playback),rig),constraint_playing(core.ref(&alone.f.playback),alone.rigs[i])
        testing.expect(t,state.phase==0 && slice.equal(playing_pose(state,.Local)[1:],playing_pose(own,.Local)[1:]))
    }
    testing.expect_value(t,c.f.problems.count,0)
}

// A copy of the world taken while a crowd swims, some of it far and posed on its cadence, replays
// the same poses.
@(test)
a_crowd_replays_the_phases_it_played :: proc(t:^testing.T) {
    FISH,TICKS :: 40,10
    c:=new(Crowd);defer {crowd_destroy(c);free(c)}
    if !crowd_init(t,c,"crowd-replay",FISH) {return}
    c.f.budget=ANIMATION_BUDGET_CONFIG_DEFAULT;c.f.budget.crowd_phases=16
    for rig,i in c.rigs {if i%2==0 {core.edit(&c.f.transforms,rig).position.z-=60}}
    for _ in 0..<7 {crowd_tick(c)}
    snapshot:Clip_Test
    if !clip_test_init(t,&snapshot,&c.app) {return}
    defer clip_test_destroy(&snapshot)
    if !testing.expect(t,test_world_copy(&snapshot.w,&c.f.w)) {return}
    played:[TICKS][FISH]struct {last:mm.Transform,posed:[2]u64,phase:u32}
    skipped:=false
    for replay in 0..<2 {
        for &tick in played {
            crowd_tick(c)
            for &state,i in c.f.playback.states {
                now:=type_of(tick[0]){playing_pose(&state,.Local)[CROWD_BONES],state.posed,state.phase}
                skipped||=state.lod.skip
                if replay==0 {tick[i]=now} else {testing.expect_value(t,tick[i],now)}
            }
        }
        if replay==0 && !testing.expect(t,test_world_copy(&c.f.w,&snapshot.w)) {return}
    }
    testing.expect(t,skipped)
}

@(test)
a_phase_is_the_nearest_around_the_loop_and_holds_between_two :: proc(t:^testing.T) {
    cases:=[?]struct {place:f32,held,want:i32}{
        {0,-1,0},{3.4,-1,3},{3.6,-1,4},{-.4,-1,0},{-.6,-1,15},{15.6,-1,0},{-15.9,-1,0},
        {3.6,3,3},{3.8,3,4},{3.4,4,4},{15.6,15,15},{15.4,0,0},{-.7,0,0},{-.8,0,15},{2,99,2},
    }
    for c in cases {testing.expectf(t,crowd_phase(c.place,16,c.held)==c.want,"%v: %d",c,crowd_phase(c.place,16,c.held))}
}

when #config(MIRAI_BENCH,false) {
// One thread: 500 fish in view, a tick of their animation and a frame of their skins.
@(test)
bench_crowd_of_one_clip :: proc(t:^testing.T) {
    FISH :: 500
    FRAMES :: 60
    c:=new(Crowd);defer free(c)
    defer crowd_destroy(c)
    if !crowd_init(t,c,"crowd-bench",FISH) {return}
    for phases in ([3]u16{0,16,32}) {
        c.f.budget=ANIMATION_BUDGET_CONFIG_DEFAULT
        c.f.budget.job_grain,c.f.budget.crowd_phases=max(u16),phases
        for _ in 0..<4 {crowd_tick(c);crowd_draw(c,.5)}
        saved:=context
        context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
        ticks,frames:=max(time.Duration),max(time.Duration)
        palettes:=0
        for _ in 0..<5 {
            tick,frame:time.Duration
            for _ in 0..<FRAMES {
                start:=time.tick_now()
                crowd_tick(c)
                tick+=time.tick_since(start)
                start=time.tick_now()
                crowd_draw(c,.5)
                frame+=time.tick_since(start)
                palettes+=len(c.state.work)
            }
            ticks,frames=min(ticks,tick),min(frames,frame)
        }
        context=saved
        log.infof("crowd of %d x %d bones, %d phases: tick %.3f ms, skin %.3f ms, %d palettes a frame",
            FISH,CROWD_BONES,phases,time.duration_milliseconds(ticks)/FRAMES,time.duration_milliseconds(frames)/FRAMES,palettes/(5*FRAMES))
        testing.expect_value(t,palettes,5*FRAMES*FISH)
    }
    testing.expect_value(t,c.f.problems.count,0)
}
}
