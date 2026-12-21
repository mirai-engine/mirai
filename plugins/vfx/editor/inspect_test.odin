package vfx_editor

import "core:math"
import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import erender "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/serial"
import vfx "plugins:vfx/runtime"
import "plugins:vfx/runtime/effect"

@(test)
rows_name_their_attributes_and_report_the_fields_that_are_not_finite :: proc(t:^testing.T) {
    fields:=[]erender.Program_Attribute{{"heat",.Float,1,0},{"home",.Float,3,4}}
    particles:=[3]vfx.Gpu_Particle{{position={1,2,3},lifetime=4,seed=11},{},{lifetime=2,seed=22}}
    words:=[12]u32{}
    for x,i in ([4]f32{0.5,1,2,3}) {words[i]=transmute(u32)x}
    rows:=Emitter_Rows{pose={origin={10,0,0}},stride=16,particles=particles[:],words=words[:]}
    shown:=gpu_particle(&rows,0,fields)
    value:struct{heat:f32,home:[3]f32}
    testing.expect_value(t,serial.text_decode(string(shown.attributes),&value,context.temp_allocator),"")
    testing.expect(t,value.heat==0.5 && value.home==[3]f32{1,2,3})
    testing.expect(t,shown.position==[3]f32{11,2,3} && shown.seed==11)
    testing.expect_value(t,rows_scan(&rows,fields).particles,0)
    words[0]=transmute(u32)f32(math.nan_f32())
    particles[1].lifetime=math.nan_f32()
    testing.expect(t,particle_live(particles[1]) && !particle_live({}))
    testing.expect_value(t,string(gpu_particle(&rows,0,fields).attributes),`{"heat":null,"home":[1,2,3]}`)
    scan:=rows_scan(&rows,fields)
    testing.expect(t,scan.particles==2 && scan.count==2 && scan.names[0]=="heat" && scan.names[1]=="age")
    problems:core.Problems
    rows_report(&problems,core.Entity(1),scan,"Glitch")
    text:=base.text_get(problems.entries[0].text[:])
    testing.expectf(t,problems.count==1 && base.text_get(problems.entries[0].code[:])=="vfx.nan" && strings.contains(text,"heat") && strings.contains(text,"Glitch") && !strings.contains(text,"home"),"%s",text)
}

@(test)
stateful_inspection_counts_the_whole_emitter_and_samples_its_last_slots :: proc(t:^testing.T) {
    sync:vfx.Particle_Sync
    defer vfx.particle_sync_free(&sync)
    spec:=vfx.Emitter_Info{info=effect.PARTICLE_DEFAULTS,program={attributes=4}}
    d:=vfx.Emitter_Desc{spec=&spec,id=1,capacity=4000}
    if !testing.expect(t,vfx.pool_make(&sync.pool,8192) && vfx.pool_put(&sync.pool,&d)) {return}
    full,found:=vfx.emitter_ranges(&sync.pool,d.id,d.capacity)
    r,ok:=vfx.emitter_ranges(&sync.pool,d.id,WATCH_MAX)
    if !testing.expect(t,found && ok && r.stride>0) {return}
    testing.expect_value(t,r.first,d.capacity-WATCH_MAX)
    testing.expect_value(t,r.particles.size,u64(WATCH_MAX)*size_of(vfx.Gpu_Particle))
    testing.expect_value(t,r.attributes.size,u64(WATCH_MAX)*u64(r.stride))
    testing.expect_value(t,r.particles.offset+r.particles.size,full.particles.offset+full.particles.size)
    testing.expect_value(t,r.attributes.offset+r.attributes.size,full.attributes.offset+full.attributes.size)

    particles:=[WATCH_MAX]vfx.Gpu_Particle{}
    samples:[8]Gpu_Particle
    rows:=Emitter_Rows{pose={first=r.first},particles=particles[:],state={alive=1922,dead=2078}}
    shown:=instance_rows(&rows,nil,samples[:])
    testing.expect(t,shown.alive==1922 && shown.dead==2078 && len(shown.particles)==0)
    testing.expect_value(t,shown.sample_slots,[2]u32{r.first,WATCH_MAX})
    particles[WATCH_MAX-1]={lifetime=1,seed=17}
    shown=instance_rows(&rows,nil,samples[:])
    if !testing.expect(t,shown.alive==1922 && len(shown.particles)==1) {return}
    testing.expect(t,shown.particles[0].slot==3999 && shown.particles[0].seed==17)
}

// particle.instance.inspect names the first link that keeps an emitter from
// being seen, in the order an emitter goes through them, or the pass that
// draws it.
@(test)
why_names_the_first_broken_link :: proc(t:^testing.T) {
    Case :: struct {facts:Why_Facts,why:string}
    cases:=[]Case{
        {{told=true,unresolved=true,program=true},"unresolved"},
        {{},"unresolved"},
        {{told=true,program=true,hidden=true},"invalid_program"},
        {{told=true,hidden=true,culled=true},"hidden"},
        {{told=true,culled=true,pooled=true},"culled"},
        {{told=true,missing=true},"pool_full"},
        {{told=true,pooled=true,missing=true},"missing_resource"},
        {{told=true,pooled=true,gbuffer=true},"zero_alive"},
        {{told=true,pooled=true,alive=3,gbuffer=true},"gbuffer"},
        {{told=true,pooled=true,alive=3},"blend"},
        {{told=true,pooled=true,alive=-1},"blend"},
    }
    for c in cases {testing.expect_value(t,instance_why(c.facts),c.why)}
}

// The particles of an emitter whose particles move with it come back in the
// world, through where it was in the frame they were read; those of the
// world, from the origin they were relative to.
@(test)
particles_read_back_in_the_world :: proc(t:^testing.T) {
    p:=vfx.Gpu_Particle{position={1,0,0},velocity={0,0,2},lifetime=1}
    turned:matrix[4,4]f32=1
    // A quarter turn about +y and two metres up.
    turned[0,0],turned[0,2],turned[2,0],turned[2,2]=0,1,-1,0
    turned[1,3]=2
    local:=Emitter_Pose{local_space=true,transform=turned}
    position,velocity:=pose_world(local,p)
    testing.expectf(t,abs(position.x)<1e-6 && abs(position.y-2)<1e-6 && abs(position.z+1)<1e-6,"%v",position)
    testing.expectf(t,abs(velocity.x-2)<1e-6 && abs(velocity.z)<1e-6,"%v",velocity)
    world:=Emitter_Pose{origin={100,0,-50},transform=turned}
    position,velocity=pose_world(world,p)
    testing.expect_value(t,position,[3]f32{101,0,-50})
    testing.expect_value(t,velocity,[3]f32{0,0,2})
}

// An orthographic camera with ten pixels per metre.
@(private)
audit_test_grid :: proc() -> Audit_Grid {
    view:=core.View{projection=.Orthographic,height=10,rotation=1,size={100,100},near=0.1,far=100}
    depth:=make([]f32,10000,context.temp_allocator)
    for &z in depth {z=10}
    return {image={view,100,100,depth},cells=make([]Audit_Cell,len(depth),context.temp_allocator),row=1}
}

@(test)
audit_coverage_is_the_union_of_live_particles_in_front_of_each_pixel :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info={render=.Billboard,scale={2,1,1}}}
    desc:=vfx.Emitter_Desc{spec=&spec}
    // The GPU look already includes the life curve and the program's scale.
    looks:=[3]Audit_Look{{size=1,scale={0.5,1,1,0}},{size=1,scale={0.5,1,1,0}},{size=20,scale=1}}
    Case :: struct {at:[3]f32,covered:int}
    for c in ([]Case{
        {{0,0,-5},80},{{1,0.5,-5},80},{{0,0,-11},0},{{0,0,5},0},
        {{40,0,-5},0},{{0,9,-5},0},{{5,0,-5},40},{{5.2,0,-5},20},
    }) {
        grids:=[1]Audit_Grid{audit_test_grid()}
        p:=vfx.Gpu_Particle{position=c.at,lifetime=1,size=7}
        rows:=[3]vfx.Gpu_Particle{p,p,{}}
        for _ in 0..<2 {
            testing.expect(t,audit_layer(grids[:],&desc,{},rows[:],looks[:]))
            testing.expectf(t,grids[0].covered==c.covered,"%v: %d",c,grids[0].covered)
        }
    }
    grids:=[1]Audit_Grid{audit_test_grid()}
    for &z,i in grids[0].depth {if i%100<=50 {z=4}}
    rows:=[1]vfx.Gpu_Particle{{position={-10,0,-5},lifetime=1}}
    testing.expect(t,audit_layer(grids[:],&desc,{origin={10,0,0}},rows[:],looks[:1]))
    testing.expect_value(t,grids[0].covered,30)
    grids[0].row,grids[0].covered,grids[0].counts=2,0,{}
    for alpha in ([]f32{0,1}) {
        looks[0].color.a=alpha
        testing.expect(t,audit_layer(grids[:],&desc,{origin={10,0,0}},rows[:],looks[:1],feeds=true))
        testing.expect_value(t,grids[0].covered,int(alpha)*30)
    }
}

@(test)
audit_small_distant_bubbles_do_not_cover_the_emitter_sphere :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info={render=.Billboard}}
    desc:=vfx.Emitter_Desc{spec=&spec}
    rows:[56]vfx.Gpu_Particle
    looks:[56]Audit_Look
    for &p,i in rows {
        p={position={0.13*f32(i%8),0.13*f32(i/8),-10.216},lifetime=1}
        looks[i]={size=0.03+0.065*f32(i)/55,scale=1}
    }
    for distance,i in ([]f32{10.216,2}) {
        view:=core.View{rotation=1,fov=1.2,near=0.1,size={256,144}}
        depth:=make([]f32,256*144,context.temp_allocator)
        for &z in depth {z=max(f32)}
        grids:=[1]Audit_Grid{{image={view,256,144,depth},row=1,
            cells=make([]Audit_Cell,len(depth),context.temp_allocator)}}
        pose:=Emitter_Pose{origin={-0.5,-0.4,10.216-distance}}
        testing.expect(t,audit_layer(grids[:],&desc,pose,rows[:],looks[:]))
        n:=grids[0].covered
        testing.expectf(t,i==0?n<35:n>=64,"at %v m: %d pixels",distance,n)
    }
}

@(test)
audit_separates_distortion_from_color_without_counting_overlap_twice :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info={render=.Billboard}}
    desc:=vfx.Emitter_Desc{spec=&spec}
    rows:=[1]vfx.Gpu_Particle{{position={0,0,-5},lifetime=1}}
    looks:=[1]Audit_Look{{size=1,scale=1}}
    for first in ([]bool{true,false}) {
        grids:=[1]Audit_Grid{audit_test_grid()}
        g:=&grids[0]
        for warp in ([]bool{first,!first,first}) {
            spec.info.blend=.Distort if warp else .Alpha
            looks[0].size=20 if warp else 1
            testing.expect(t,audit_layer(grids[:],&desc,{},rows[:],looks[:]))
        }
        testing.expect_value(t,g.covered,10000)
        testing.expect_value(t,g.counts[.Color],80)
        testing.expect_value(t,g.counts[.Distort],10000)
        spec.info.blend,looks[0].size=.Alpha,20
        testing.expect(t,audit_layer(grids[:],&desc,{origin={0,0,-6}},rows[:],looks[:]))
        testing.expect_value(t,g.counts[.Color],80)
        testing.expect(t,audit_layer(grids[:],&desc,{},rows[:],looks[:]))
        testing.expect_value(t,g.counts[.Color],g.covered)
        g.row,g.covered,g.counts=2,0,{}
        looks[0].size=1
        testing.expect(t,audit_layer(grids[:],&desc,{},rows[:],looks[:]))
        testing.expect_value(t,g.covered,80)
        testing.expect_value(t,g.counts[.Distort],0)
    }
}

@(test)
audit_counts_strips_meshes_and_stretched_sprites :: proc(t:^testing.T) {
    Case :: struct {kind:effect.Particle_Render,joined:bool,minimum:int}
    for c in ([]Case{
        {.Beam,false,100},{.Ribbon,true,100},{.Ribbon,false,0},{.Mesh,false,64},
        {.Velocity,false,64},{.Light,false,0},
    }) {
        spec:=vfx.Emitter_Info{info={render=c.kind,beam_end={4,0,0},beam_arc=0.3,stretch=1}}
        desc:=vfx.Emitter_Desc{spec=&spec,mesh_extent=2}
        rows:=[2]vfx.Gpu_Particle{
            {position={-2,0,-5},velocity={0,4,0},age=1,lifetime=2},
            {position={2,0,-5},lifetime=2,flags=0 if c.joined else 1<<vfx.RIBBON_SHIFT},
        }
        looks:=[2]Audit_Look{{size=0.4,scale=1},{size=0.4,scale=1}}
        grids:=[1]Audit_Grid{audit_test_grid()}
        testing.expect(t,audit_layer(grids[:],&desc,{transform=1},rows[:],looks[:]))
        n:=grids[0].covered
        testing.expectf(t,c.minimum==0?n==0:n>=c.minimum,"%v: %d",c,n)
    }
}

@(test)
audit_horizontal_particle_crossing_the_eye_keeps_its_visible_part :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info={render=.Horizontal}}
    desc:=vfx.Emitter_Desc{spec=&spec}
    rows:=[1]vfx.Gpu_Particle{{position={0,-0.4,-1},lifetime=1}}
    looks:=[1]Audit_Look{{size=4,scale=1}}
    grids:=[1]Audit_Grid{audit_test_grid()}
    g:=&grids[0]
    g.view.projection,g.view.fov=.Perspective,1
    testing.expect(t,audit_layer(grids[:],&desc,{},rows[:],looks[:]))
    testing.expect(t,g.covered>64 && g.covered<5000)
    for cell,i in g.cells {
        if cell.row==g.row {testing.expect(t,i/100>50)}
    }
}

@(test)
stateless_inspection_and_audit_use_the_same_live_instances :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info=effect.PARTICLE_DEFAULTS}
    info:=&spec.info
    info.shape,info.speed,info.rate,info.lifetime,info.size=.Point,{},0,{1,1},{1,1}
    info.bursts={}
    info.bursts[0]={count=2}
    d:=vfx.Emitter_Desc{spec=&spec,id=9,transform=1,stateless=true,age=0.5}
    d.transform[2,3]=-5
    clock:=vfx.Emitter_Clock{emission=vfx.emission_of(nil,info)}
    vfx.emission_step(&clock,&clock.emission,true,false,{},0.5)
    d.spawns=vfx.stateless_spawns_from_clock(info,&clock)
    mode,reason:=asset_layer_mode(info)
    testing.expect(t,mode=="stateless" && reason=="")
    sync:vfx.Particle_Sync
    defer vfx.particle_sync_free(&sync)
    if !testing.expect(t,vfx.pool_make(&sync.pool,32) && vfx.pool_put(&sync.pool,&d)) {return}
    list,_,ok:=pool_overview(nil,&sync)
    testing.expect(t,ok && len(list)==1 && list[0].capacity==0 && list[0].alive==2)
    testing.expect(t,stateless_slot(&sync,d.id))
    samples:[1]Gpu_Particle
    testing.expect_value(t,analytical_particles(&d,2,samples[:]),2)
    testing.expect(t,samples[0].position.z== -5 && samples[0].age==0.5)
    grids:=[2]Audit_Grid{audit_test_grid(),audit_test_grid()}
    for &z in grids[0].depth {z=4}
    for _ in 0..<2 {
        projection:Layer_Projection
        testing.expect(t,audit_layer(grids[:],&d,{},nil,nil,false,2,&projection))
        testing.expect(t,projection.alive==2 && projection.in_view==2 && projection.pixels>0 &&
            projection.pixels==grids[1].covered && grids[0].covered==0)
        cause,_:=zombie_cause(info,nil,projection)
        testing.expect_value(t,cause,"")
    }
    d.transform[2,3]=5
    projection:Layer_Projection
    testing.expect(t,audit_layer(grids[:],&d,{},nil,nil,false,2,&projection))
    testing.expect_value(t,projection,Layer_Projection{alive=2})
    cause,_:=zombie_cause(info,nil,projection)
    testing.expect_value(t,cause,"")
    d.transform[2,3]=-5
    projection={}
    testing.expect(t,audit_layer(grids[:1],&d,{},nil,nil,false,2,&projection))
    testing.expect_value(t,projection,Layer_Projection{alive=2})
    cause,_=zombie_cause(info,nil,projection)
    testing.expect_value(t,cause,"")
    info.size={0.001,0.001}
    projection={}
    testing.expect(t,audit_layer(grids[1:],&d,{},nil,nil,false,2,&projection))
    cause,_=zombie_cause(info,nil,projection)
    testing.expect(t,projection.in_view==2 && strings.contains(cause,"zero projected pixels"))
    d.spawns[0].count=max(u32)
    testing.expect_value(t,analytical_particles(&d,max(u32),nil),WATCH_MAX)
    projection={}
    testing.expect(t,audit_layer(grids[:1],&d,{},nil,nil,false,max(u32),&projection))
    testing.expect_value(t,projection.alive,WATCH_MAX)
    d.stateless,d.stateful_reason=false,.World_Space_Moving
    mode,reason=instance_layer_mode(&d)
    testing.expect(t,mode=="stateful" && reason=="world_space_moving")
    rows:=[1]vfx.Gpu_Particle{{position={0,0,5},lifetime=1}}
    looks:=[1]Audit_Look{{size=1,scale=1}}
    projection={}
    testing.expect(t,audit_layer(grids[:],&d,{},rows[:],looks[:],projection=&projection))
    testing.expect_value(t,projection,Layer_Projection{alive=1})
}

@(test)
zombie_warnings_identify_the_layer_and_exclude_nonvisual_and_external_births :: proc(t:^testing.T) {
    Case :: struct {
        reason:string,
        change:proc(info:^effect.Particle_Info),
    }
    clock:=vfx.Emitter_Clock{time=0.25}
    findings:=make([dynamic]editor.Audit_Finding,context.temp_allocator)
    for c,i in ([]Case{
        {"",proc(m:^effect.Particle_Info) {}},
        {"",proc(m:^effect.Particle_Info) {m.rate=0}},
        {"",proc(m:^effect.Particle_Info) {m.rate=0;m.rate_over_distance=1;m.duration=0.1}},
        {"",proc(m:^effect.Particle_Info) {m.blend=.Distort;m.lit=false;m.intensity=0}},
        {"",proc(m:^effect.Particle_Info) {m.render=.Mesh;for &c in m.colors {c.a=0}}},
        {"",proc(m:^effect.Particle_Info) {m.program[0]='a';m.size={};m.colors={}}},
        {"zero births",proc(m:^effect.Particle_Info) {m.rate=0;m.bursts[0]={count=1,time=2}}},
        {"zero births",proc(m:^effect.Particle_Info) {m.rate=0;m.bursts[0]={count=1}}},
        {"zero births",proc(m:^effect.Particle_Info) {m.duration=0.1}},
        {"",proc(m:^effect.Particle_Info) {m.rate=0;m.bursts[0]={count=1,time=0.5}}},
        {"",proc(m:^effect.Particle_Info) {m.rate=0;m.bursts[0]={count=1,cycles=2,interval=0.5}}},
        {"",proc(m:^effect.Particle_Info) {m.rate=0;m.rate_over_distance=2}},
        {"zero size",proc(m:^effect.Particle_Info) {m.size={}}},
        {"zero size",proc(m:^effect.Particle_Info) {m.size_over_life.values={}}},
        {"zero visible color",proc(m:^effect.Particle_Info) {m.blend=.Alpha;for &c in m.colors {c.a=0}}},
        {"zero visible color",proc(m:^effect.Particle_Info) {m.blend=.Alpha;m.color_over_life.colors={}}},
        {"zero visible color",proc(m:^effect.Particle_Info) {m.blend=.Additive;for &c in m.colors {c={0,0,0,1}}}},
        {"zero intensity",proc(m:^effect.Particle_Info) {m.lit=false;m.intensity=0}},
        {"zero distortion",proc(m:^effect.Particle_Info) {m.blend=.Distort;m.distortion=0}},
    }) {
        info:=effect.PARTICLE_DEFAULTS
        info.duration,info.rate,info.bursts=1,10,{}
        c.change(&info)
        clear(&findings)
        zombie_layer(&findings,context.temp_allocator,core.Entity(42),3,&info,&clock,true,false,false,false,{},false,false)
        if c.reason=="" {testing.expectf(t,len(findings)==0,"case %d",i);continue}
        if !testing.expectf(t,len(findings)==1,"case %d",i) {continue}
        f:=findings[0]
        testing.expectf(t,f.severity==.Warn && f.area==.Render && f.entity==core.Entity(42) &&
            f.code=="render.particle_zombie_layer" && f.fix!="" &&
            strings.contains(f.message,"layer 3") && strings.contains(f.message,c.reason),"%d %s",i,f.message)
    }
    clear(&findings)
    for i in 0..<6 {
        info:effect.Particle_Info
        if i==0 {info.render=.Light}
        clock.culled=i==1
        zombie_layer(&findings,context.temp_allocator,core.Entity(42),1,&info,&clock,
            i!=2,i==3,i==4,i==5,{alive=1},false,false)
    }
    testing.expect_value(t,len(findings),0)
}

@(test)
audit_includes_velocity_aligned_streaks_reaching_the_edge_of_a_view :: proc(t:^testing.T) {
    spec:=vfx.Emitter_Info{info={render=.Billboard,stretch=1}}
    d:=vfx.Emitter_Desc{spec=&spec}
    rows:=[1]vfx.Gpu_Particle{{position={6,0,-5},velocity={4,0,0},lifetime=1}}
    looks:=[1]Audit_Look{{size=1,scale=1}}
    for align in ([]f32{0,1}) {
        spec.info.velocity_align=align
        grids:=[1]Audit_Grid{audit_test_grid()}
        projection:Layer_Projection
        testing.expect(t,audit_layer(grids[:],&d,{},rows[:],looks[:],projection=&projection))
        testing.expect(t,projection.alive==1 && (projection.pixels>0)==(align==1))
    }
}

@(test)
audit_uses_edit_preview_and_waits_for_looping_births :: proc(t:^testing.T) {
    clocks:vfx.Particle_Clocks
    em:=vfx.Particle_Emitter{active=true,preview=false,loop=true}
    testing.expect(t,!audit_emitting(em,&clocks))
    clocks.playing=true
    testing.expect(t,audit_emitting(em,&clocks))
    clock:=vfx.Emitter_Clock{time=1.5}
    info:=effect.PARTICLE_DEFAULTS
    info.rate,info.duration=0.25,1
    cause,_:=zombie_cause(&info,&clock,{},em.loop)
    testing.expect_value(t,cause,"")
    info.rate,info.bursts[0]=0,{count=1,time=0.75}
    cause,_=zombie_cause(&info,&clock,{},em.loop)
    testing.expect_value(t,cause,"")
    info.bursts[0].time=2
    cause,_=zombie_cause(&info,&clock,{},em.loop)
    testing.expect_value(t,cause,"zero births")
    clock.emitted=1
    cause,_=zombie_cause(&info,&clock,{},em.loop)
    testing.expect_value(t,cause,"")
}
