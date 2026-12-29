package anim

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:math"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"

@(test)
morph_weights_compose_the_mesh_the_default_the_curve_and_the_overrides_without_allocations :: proc(t:^testing.T) {
    target:=asset.Morph_Target{weight=.4}
    base.text_set(target.name[:],"Smile")
    rig:=Skin_Rig{id={5,7},revision=1,morphs={target}}
    config:Morph_Weights
    testing.expect(t,morph_weight_set(&config,"Smile",.2,.Default))
    state:=Morph_Playing{entity=core.Entity(1),source=core.Entity(2)}
    defer morph_playing_free(&state)
    testing.expect(t,morph_bind(&state,rig,config,base.name_hash("Face"),1) && state.error==.None)
    testing.expect_value(t,state.current[0],f32(.4))
    curves:=[2]Curve_Output{
        {target=base.name_hash("Other/@morph/Smile"),property=.Float,value={100,0,0,0},weight=1},
        {target=base.name_hash("Face/@morph/Smile"),property=.Float,value={.75,0,0,0},weight=.5},
    }
    source:=Playing{seen=4,curves_ready=true}
    test_binding_add(&source.curves,..curves[:])
    defer delete(source.curves)
    // The curve, over the default by its weight.
    testing.expect(t,morph_compose(&state,rig,config,&source))
    testing.expect(t,abs(state.current[0]-.85)<1e-6)
    copied:Morph_Playing
    core.value_copy(&copied,&state,type_info_of(Morph_Playing))
    defer morph_playing_free(&copied)
    testing.expect(t,raw_data(copied.current)!=raw_data(state.current))
    testing.expect(t,morph_weight_set(&config,"Smile",-1.5,.Override))
    rows:=state.curve_rows[0]
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    for tick in 0..<16 {
        testing.expect(t,morph_bind(&state,rig,config,base.name_hash("Face"),u64(tick+2)))
        testing.expect(t,morph_compose(&state,rig,config,&source))
    }
    context=saved
    testing.expect(t,state.current[0]==-1.5 && state.curve_rows[0]==rows && abs(copied.current[0]-.85)<1e-6)
    testing.expect(t,morph_weight_set(&config,"Smile",.4,.Additive) && morph_bind(&state,rig,config,base.name_hash("Face"),20))
    testing.expect(t,morph_compose(&state,rig,config,&source) && abs(state.current[0]-1.35)<1e-6)
    // Without its source the animated part goes: the mesh's weight and the entity's.
    testing.expect(t,morph_compose(&state,rig,config,nil) && abs(state.current[0]-.8)<1e-6)
    morph_weight_clear(&config,"Smile")
    testing.expect(t,config.names[0]==0 && morph_bind(&state,rig,config,base.name_hash("Face"),21) && morph_compose(&state,rig,config,nil) && state.current[0]==.4)
    testing.expect(t,!morph_weight_set(&config,"",1) && !morph_weight_set(&config,"Smile",transmute(f32)u32(0x7fc00000)))
    // Without a path (a rig that shows its own mesh) each target takes the curve that ends in its
    // name, whatever node path the importer gave it.
    tracks:[3]asset.Animation_Track
    for &track in tracks {track.property=.Float}
    base.text_set(tracks[0].target[:],"Armature/Body/@morph/Smile");base.text_set(tracks[1].target[:],"Armature/Body/@morph/Smile");base.text_set(tracks[2].target[:],"Armature/Body/Weight")
    morphs,listed:=host.content_animation_morphs({tracks=tracks[:]},context.allocator);defer delete(morphs)
    testing.expect(t,listed && len(morphs)==1 && morphs[0]==host.Content_Morph{base.name_hash("Armature/Body/@morph/Smile"),base.name_hash("Smile")})
    content:=host.Content_Animation{morphs=morphs}
    named:=Morph_Playing{};defer morph_playing_free(&named)
    imported:=Playing{seen=4,curves_ready=true};defer delete(imported.curves)
    test_binding_add(&imported.curves,Curve_Output{target=base.name_hash("Armature/Body/@morph/Smile"),property=.Float,value={.6,0,0,0},weight=1})
    testing.expect(t,morph_bind(&named,rig,{},base.HASH_SEED,1) && named.by_name && morph_compose(&named,rig,{},&imported,&content) && abs(named.current[0]-.6)<1e-6)
    // A curve named as the target, as face captures name them, read again as it changes.
    face:=Playing{seen=4,curves_ready=true};defer delete(face.curves)
    test_binding_add(&face.curves,Curve_Output{target=base.name_hash("Smile"),property=.Float,value={.3,0,0,0},weight=1})
    testing.expect(t,morph_compose(&named,rig,{},&face) && abs(named.current[0]-.3)<1e-6)
    face.curves[0].value.x=.7
    testing.expect(t,morph_compose(&named,rig,{},&face) && abs(named.current[0]-.7)<1e-6)
    pathed:=Morph_Playing{};defer morph_playing_free(&pathed)
    testing.expect(t,morph_bind(&pathed,rig,{},base.name_hash("Face"),1) && !pathed.by_name && morph_compose(&pathed,rig,{},&face) && abs(pathed.current[0]-.7)<1e-6,"a mesh bound by path takes the curve of the target's name too")
    full:Morph_Weights
    for i in 0..<asset.MORPH_WEIGHTS {testing.expect(t,morph_weight_set(&full,fmt.tprintf("Shape %d",i),1))}
    testing.expect(t,!morph_weight_set(&full,"One more",1) && morph_weight_set(&full,"Shape 3",2))
}

// A modular head that follows a body weighs its targets by its own curves, a clip of its face, and
// where none of them plays by those of the body, a face capture: both move it.
@(test)
a_head_that_follows_a_body_reads_its_own_curves_and_else_those_of_the_body :: proc(t:^testing.T) {
    names:=[3]string{"jawOpen","blink","smile"}
    targets:[3]asset.Morph_Target
    for &target,i in targets {target.weight=.1;base.text_set(target.name[:],names[i])}
    rig:=Skin_Rig{id={5,9},revision=1,morphs=targets[:]}
    state:Morph_Playing;defer morph_playing_free(&state)
    testing.expect(t,morph_bind(&state,rig,{},base.HASH_SEED,1) && state.by_name)
    head:=Playing{asset={1,1},generation=1,seen=4,curves_ready=true};defer delete(head.curves)
    body:=Playing{asset={2,2},generation=1,seen=4,curves_ready=true};defer delete(body.curves)
    test_binding_add(&head.curves,Curve_Output{target=base.name_hash("jawOpen"),property=.Float,value={},weight=0})
    test_binding_add(&head.curves,Curve_Output{target=base.name_hash("blink"),property=.Float,value={.8,0,0,0},weight=1})
    test_binding_add(&body.curves,Curve_Output{target=base.name_hash("jawOpen"),property=.Float,value={.6,0,0,0},weight=1})
    test_binding_add(&body.curves,Curve_Output{target=base.name_hash("blink"),property=.Float,value={.3,0,0,0},weight=1})
    Case :: struct {head,body:bool,weights:[3]f32,why:string}
    cases:=[]Case{
        {true,true,{.6,.8,.1},"the body opens the jaw the head does not play, the head blinks its own"},
        {true,false,{.1,.8,.1},"without a body the head reads its own"},
        {false,true,{.6,.3,.1},"a head that plays nothing reads the body"},
        {false,false,{.1,.1,.1},"with neither, the weights of the mesh"},
    }
    for c in cases {
        source:=&head if c.head else nil
        leader:=&body if c.body else nil
        testing.expect(t,morph_compose(&state,rig,{},source,nil,leader,nil))
        for weight,i in c.weights {
            testing.expectf(t,abs(state.current[i]-weight)<1e-6,"%s: %s %v",c.why,names[i],state.current[i])
        }
    }
    // A face clip of the head that starts playing the jaw takes it over from the body.
    head.curves[0].value.x,head.curves[0].weight=.2,1
    testing.expect(t,morph_compose(&state,rig,{},&head,nil,&body,nil) && abs(state.current[0]-.2)<1e-6)
}

@(test)
morph_weights_report_unknown_targets_and_refuse_invalid_entries_keeping_their_weights :: proc(t:^testing.T) {
    target:=asset.Morph_Target{weight=.25}
    base.text_set(target.name[:],"Smile")
    rig:=Skin_Rig{id={5,7},revision=1,morphs={target}}
    state:=Morph_Playing{}
    defer morph_playing_free(&state)
    config:Morph_Weights
    testing.expect(t,morph_weight_set(&config,"Smile",.5) && morph_weight_set(&config,"Future",2))
    testing.expect(t,morph_bind(&state,rig,config,base.name_hash("Face"),1) && state.error==.Unknown_Target && state.unknown==1)
    testing.expect(t,morph_compose(&state,rig,config,nil) && state.current[0]==.5,"the entries that name a target apply")
    config.names[1]=config.names[0]
    testing.expect(t,morph_bind(&state,rig,config,base.name_hash("Face"),2) && state.error==.Invalid_Weights)
    testing.expect(t,morph_compose(&state,rig,config,nil) && state.current[0]==.25,"invalid entries apply to no target")
    config={}
    config.names[0]=base.name_hash("Smile");config.values[0]=transmute(f32)u32(0x7fc00000)
    testing.expect(t,morph_bind(&state,rig,config,base.name_hash("Face"),3) && state.error==.Invalid_Weights)
    next:=Skin_Rig{id={5,7},revision=2,morphs={target,target}}
    base.text_set(next.morphs[1].name[:],"Blink")
    failure:=Runtime_Allocation_Failure{owner=context.allocator,remaining=100}
    saved:=context
    context.allocator=runtime.Allocator{runtime_failure_allocator,&failure}
    kept:=Morph_Playing{}
    testing.expect(t,morph_bind(&kept,rig,{},base.name_hash("Face"),1))
    failure.remaining=0
    bound:=morph_bind(&kept,next,{},base.name_hash("Face"),2)
    context=saved
    testing.expect(t,!bound && kept.error==.Out_Of_Memory && kept.revision==1 && len(kept.current)==1 && len(kept.previous)==1 && kept.current[0]==.25,"a rebind without memory keeps the last weights")
    failure.remaining=100
    testing.expect(t,morph_bind(&kept,next,{},base.name_hash("Face"),2) && len(kept.current)==2 && kept.current[1]==.25)
    morph_playing_free(&kept)
}

@(private)
@(test_world)
Morph_World :: struct {
    using world:Test_World,
    morphs:Morph_Playback,
    meshes:core.Table(erender.Mesh_Renderer),
    configs:core.Table(Morph_Weights),
    animations:core.Table(Animation),
    targets:core.Table(Animation_Target),
    sources:core.Table(Pose_Source),
    parents:core.Table(core.Parent),
}

@(private="file")
morph_test_step :: proc(w:^Morph_World,playback:^Playback,cache:^Skin_Runtime,state:^Morph_Playback,app:^host.App,resimulating:=false) {
    animation_morph(core.read(&w.meshes),core.read(&w.configs),core.read(&w.animations),core.read(&w.targets),core.read(&w.sources),core.read(&w.parents),{playback},cache,state,{},app,{playing=true,resimulating=resimulating},nil)
}

@(test)
animation_morph_follows_its_mesh_and_its_weights_and_reads_the_curves_of_its_rig :: proc(t:^testing.T) {
    problems:core.Problems
    w:Morph_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    rig_entity,entity,plain:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    id,other:=base.Asset_Id{71,73},base.Asset_Id{79,83}
    target:=asset.Morph_Target{weight=.25}
    base.text_set(target.name[:],"Smile")
    core.add(&w.meshes,entity,erender.Mesh_Renderer{mesh=id});core.add(&w.meshes,plain,erender.Mesh_Renderer{mesh=other})
    core.add(&w.parents,entity,core.Parent{entity=rig_entity});core.add(&w.animations,rig_entity,ANIMATION_DEFAULT)
    face:Animation_Target;base.text_set(face.path[:],"Face");core.add(&w.targets,entity,face)
    test_world_settle(&w)
    cache:Skin_Runtime
    cache.rig_rows=make(map[base.Asset_Id]u32)
    append(&cache.rigs,Skin_Rig{id=id,checked=1,revision=1,morphs={target}},Skin_Rig{id=other,checked=1,revision=1})
    cache.rig_rows[id],cache.rig_rows[other]=0,1
    defer {delete(cache.rig_rows);delete(cache.rigs)}
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    playback:Playback;defer playback_free(&playback)
    state:Morph_Playback;defer morph_playback_free(&state)
    morph_test_step(&w,&playback,&cache,&state,&app)
    if !testing.expect(t,len(state.states)==1 && state.states[0].entity==entity && state.states[0].source==rig_entity) {return}
    testing.expect_value(t,state.states[0].current[0],f32(.25))
    // The curves of the animated ancestor drive it.
    pose:=state_get(&playback,rig_entity)
    pose.seen,pose.curves_ready=playback.frame,true
    test_binding_add(&pose.curves,Curve_Output{target=base.name_hash("Face/@morph/Smile"),property=.Float,value={.9,0,0,0},weight=1})
    morph_test_step(&w,&playback,&cache,&state,&app)
    testing.expect_value(t,state.states[0].current[0],f32(.9))
    testing.expect_value(t,state.states[0].previous[0],f32(.25))
    replay:Morph_Playback
    defer morph_playback_free(&replay)
    cache.allocator={}
    cache.rigs[0].checked=42
    morph_test_step(&w,&playback,&cache,&replay,&app,resimulating=true)
    testing.expect(t,cache.allocator.procedure==nil && cache.rigs[0].checked==42)
    if !testing.expect(t,len(replay.states)==1) {return}
    testing.expect_value(t,replay.states[0].current[0],f32(.9))
    cache.rigs[0].checked=1
    config:Morph_Weights
    testing.expect(t,morph_weight_set(&config,"Smile",-.75))
    core.add(&w.configs,entity,config);test_world_settle(&w)
    morph_test_step(&w,&playback,&cache,&state,&app)
    testing.expect_value(t,state.states[0].current[0],f32(-.75))
    // A changed weight binds again without memory and without asking for the mesh.
    cache.rigs[0].checked=0
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator();app.allocator=context.allocator
    morph_weight_set(core.edit(&w.configs,entity),"Smile",-.5)
    morph_test_step(&w,&playback,&cache,&state,&app)
    morph_test_step(&w,&playback,&cache,&state,&app)
    context=saved;app.allocator=context.allocator
    testing.expect(t,cache.rigs[0].checked==0 && state.states[0].current[0]==-.5 && problems.count==0)
    cache.rigs[0].checked=1
    composed,found:=animation_morph_state(core.ref(&state),entity)
    testing.expect(t,found && composed.error==.None && composed.weights[0]==-.5 && composed.mesh==cache.rigs[0].id)
    // A mesh that changes keeps the weights of its entity on the targets it still has.
    next:=[2]asset.Morph_Target{target,{weight=.1}}
    base.text_set(next[1].name[:],"Blink")
    cache.rigs[0].morphs=next[:];cache.rigs[0].revision+=1;cache.rigs[0].checked=1
    morph_test_step(&w,&playback,&cache,&state,&app)
    testing.expect(t,len(state.states[0].current)==2 && state.states[0].current[0]==-.5 && state.states[0].current[1]==.1)
    core.remove(&w.meshes,entity);test_world_settle(&w)
    morph_test_step(&w,&playback,&cache,&state,&app)
    testing.expect(t,len(state.states)==0 && morph_playing(&state,entity)==nil)
    core.edit(&w.meshes,plain).mesh={91,97}
    morph_test_step(&w,&playback,&cache,&replay,&app,resimulating=true)
    testing.expect(t,len(replay.states)==0 && morph_playing(&replay,entity)==nil)
    testing.expect(t,len(cache.rigs)==2)
}

// A state composed without curves to read and unmoved holds without composing again: a weight of
// its mesh changed behind the revision of its rig does not show. A new weight of Morph_Weights, a
// new revision of its mesh or a curve of its rig wake it in that tick.
@(test)
a_settled_morph_composes_again_only_when_its_binding_or_its_curves_move :: proc(t:^testing.T) {
    w:Morph_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    rig_entity,entity:=core.create(&w.entities),core.create(&w.entities)
    id:=base.Asset_Id{89,97}
    targets:=[1]asset.Morph_Target{{weight=.25}}
    base.text_set(targets[0].name[:],"Smile")
    core.add(&w.meshes,entity,erender.Mesh_Renderer{mesh=id})
    core.add(&w.parents,entity,core.Parent{entity=rig_entity});core.add(&w.animations,rig_entity,ANIMATION_DEFAULT)
    face:Animation_Target;base.text_set(face.path[:],"Face");core.add(&w.targets,entity,face)
    test_world_settle(&w)
    cache:Skin_Runtime
    cache.rig_rows=make(map[base.Asset_Id]u32)
    append(&cache.rigs,Skin_Rig{id=id,checked=1,revision=1,morphs=targets[:]})
    cache.rig_rows[id]=0
    defer {delete(cache.rig_rows);delete(cache.rigs)}
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    playback:Playback;defer playback_free(&playback)
    state:Morph_Playback;defer morph_playback_free(&state)
    Wake :: enum {Weights,Mesh,Curve}
    expected:=[Wake]f32{.Weights=-.5,.Mesh=-.5,.Curve=.9}
    for wake in Wake {
        for _ in 0..<3 {morph_test_step(&w,&playback,&cache,&state,&app)}
        if !testing.expect(t,len(state.states)==1 && state.states[0].settled,"composed twice alike, it settles") {return}
        changed,before:=state.states[0].changed,state.states[0].current[0]
        cache.rigs[0].morphs[0].weight+=1
        morph_test_step(&w,&playback,&cache,&state,&app)
        testing.expectf(t,state.states[0].changed==changed && state.states[0].current[0]==before,"%v: settled, it is not composed again",wake)
        cache.rigs[0].morphs[0].weight-=1
        switch wake {
        case .Weights:
            config:Morph_Weights
            testing.expect(t,morph_weight_set(&config,"Smile",-.5,.Default))
            core.add(&w.configs,entity,config);test_world_settle(&w)
        case .Mesh:
            cache.rigs[0].revision+=1
        case .Curve:
            pose:=state_get(&playback,rig_entity)
            pose.seen,pose.curves_ready=playback.frame,true
            test_binding_add(&pose.curves,Curve_Output{target=base.name_hash("Face/@morph/Smile"),property=.Float,value={.9,0,0,0},weight=1})
        }
        morph_test_step(&w,&playback,&cache,&state,&app)
        playing:=&state.states[0]
        testing.expectf(t,playing.changed==state.frame && !playing.settled && playing.current[0]==expected[wake],"%v wakes it in its tick: changed %d of %d, weight %f",wake,playing.changed,state.frame,playing.current[0])
    }
}

// The weights a skinned mesh shows: those of the mesh until its targets are composed, then those of
// the tick the frame shows, alpha of the way from the tick before. Once a tick that did not move them
// is shown they are not written again (a value changed behind its tick does not show) until a tick
// moves them.
@(test)
skinned_morph_weights_are_written_only_while_they_move :: proc(t:^testing.T) {
    targets:=[2]asset.Morph_Target{{weight=.1},{weight=.2}}
    rig:=Skin_Rig{id={101,103},revision=1,morphs=targets[:]}
    shown:[2]f32
    instance:=Skin_Instance{morph_weights=shown[:]}
    entity:=core.Entity(1)
    playback:Morph_Playback;defer morph_playback_free(&playback)
    resize(&playback.rows,int(core.entity_index(entity))+1)
    Step :: struct {composed:bool,frame,changed:u64,previous,current:[2]f32,alpha:f32,poke:bool,weights:[2]f32,morphed:bool}
    steps:=[?]Step{
        {weights={.1,.2},morphed=true,alpha=1},
        {poke=true,weights={.1,.2},alpha=1},                     // the weights of the mesh, shown: kept
        {composed=true,frame=5,changed=5,current={1,1},alpha=.5,weights={.5,.5},morphed=true},
        {composed=true,frame=5,changed=5,current={1,1},alpha=.75,weights={.75,.75},morphed=true},
        {composed=true,frame=6,changed=5,previous={1,1},current={1,1},alpha=.3,weights={1,1},morphed=true},
        {composed=true,frame=6,changed=5,previous={1,1},current={1,1},alpha=.6,poke=true,weights={1,1}},
        {composed=true,frame=9,changed=5,previous={1,1},current={1,1},alpha=.6,poke=true,weights={1,1}},
        {composed=true,frame=10,changed=10,previous={1,1},current={0,1},alpha=1,weights={0,1},morphed=true},
        {composed=true,frame=11,changed=10,previous={0,1},current={0,1},alpha=.5,poke=true,weights={0,1}},
    }
    for &step,i in steps {
        if step.composed && len(playback.states)==0 {
            append(&playback.states,Morph_Playing{entity=entity,mesh=rig.id,revision=rig.revision})
            binding_size(&playback.states[0].current,2);binding_size(&playback.states[0].previous,2)
            playback.rows[core.entity_index(entity)]=1
        }
        if step.composed {
            playing:=&playback.states[0]
            playback.frame,playing.changed=step.frame,step.changed
            copy(playing.previous[:],step.previous[:]);copy(playing.current[:],step.current[:])
            if step.poke {playing.current[0]+=3}
        } else if step.poke {targets[0].weight+=3}
        morphed:=skin_morph_weights(&instance,&rig,&playback,entity,step.alpha)
        testing.expectf(t,morphed==step.morphed && shown==step.weights,"step %d: %v %v, expected %v %v",i,morphed,shown,step.morphed,step.weights)
        if !step.composed && step.poke {targets[0].weight-=3}
    }
}

@(test)
skin_rigs_pack_the_influences_and_morph_deltas_of_every_level_in_the_order_the_renderer_stores_them :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"animation-skin-levels")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    vertices:[10]asset.Vertex
    influences:[10]asset.Skin_Vertex
    for &vertex,i in vertices {vertex.position={f32(i),0,0};influences[i].joints[0]=1 if i<4 else 0;influences[i].weights[0]=255}
    target:=asset.Morph_Target{count=3,weight=.7}
    base.text_set(target.name[:],"Stretch")
    id:=base.Asset_Id{613,617}
    // Level 0 names vertices 6 to 9 and level 1 vertices 1 to 3: the mesh holds them in that order.
    indices:=[9]u32{6,7,8,6,8,9,1,2,3}
    sphere:=[4]f32{5,0,0,5}
    clusters:=[2]asset.Cluster_Source{
        {index_count=6,lod=sphere,parent=sphere,parent_error=.1,generator=geom.NONE},
        {first_index=6,index_count=3,level=1,group=1,generator=0,lod=sphere,error=.1,parent=sphere,parent_error=asset.CLUSTER_ROOT},
    }
    deltas:=[3]asset.Morph_Delta{{vertex=1,position={0,.1,0}},{vertex=6,position={0,.6,0},tangent={0,0,.5}},{vertex=9,position={0,.9,0}}}
    description:=asset.Mesh_Desc{id=id,skeleton={619,631},joints={{node=0,inverse_bind=1},{node=1,inverse_bind=1}}}
    source:=asset.Mesh_Source{vertices=vertices[:],skin=influences[:],morphs={target},morph_deltas=deltas[:]}
    if !testing.expect(t,asset.mesh_encode(source,clusters[:],indices[:],&description.geometry,context.temp_allocator)) {return}
    if !testing.expect_value(t,asset.mesh_save(fmt.tprintf("%s/rig.mesh",directory),&types,description),asset.Error.None) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    state:Skin_Runtime
    defer skin_runtime_free(&state)
    row:=skin_rig_load(&state,app.assets,app.allocator,id,nil,core.NONE)
    if !testing.expect(t,row!=max(u32)) {return}
    rig:=&state.rigs[row]
    testing.expect(t,len(rig.influences)==7 && len(rig.morph.ranges)==7 && len(rig.morph.deltas)==3 && rig.morph.count==1)
    for influence,i in rig.influences {testing.expect_value(t,influence.joints[0],u16(0 if i<4 else 1))}
    expected:=[3]f32{.6,.9,.1}
    for vertex,i in ([3]int{0,3,4}) {
        range:=rig.morph.ranges[vertex]
        testing.expect_value(t,range.count,u32(1))
        testing.expect(t,abs(asset.morph_position(rig.morph.deltas[range.first].position,rig.morph.step).y-expected[i])<=rig.morph.step/2)
    }
    tangent:=asset.morph_tangent(rig.morph.deltas[rig.morph.ranges[0].first].tangent)
    testing.expect(t,abs(tangent.z-.5)<=asset.MORPH_TANGENT_STEP/2 && tangent.x==0 && tangent.y==0)
    testing.expect_value(t,rig.morphs[0].weight,f32(.7))
}

// The assets know a mesh they loaded without a skin or morphs: its rig is
// none without reading its file again, which for a large mesh would hold
// the frame that first shows it.
@(test)
a_rigid_mesh_the_assets_loaded_is_not_read_again_for_its_rig :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"animation-rigid")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    id:=base.Asset_Id{641,643}
    path:=fmt.tprintf("%s/rigid.mesh",directory)
    vertices:=[3]asset.Vertex{{position={0,0,0}},{position={1,0,0}},{position={0,1,0}}}
    if !testing.expect_value(t,rig_mesh_save(path,&types,{id=id},vertices[:],{0,1,2},nil),asset.Error.None) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    if mesh:=host.assets_mesh(&assets,id);!testing.expect(t,mesh!=nil && !mesh.failed) {return}
    // Read again, the file would be a problem.
    if !testing.expect(t,os.write_entire_file(path,{1,2,3})==nil) {return}
    app:=host.App{assets=&assets,allocator=context.allocator}
    state:Skin_Runtime
    defer skin_runtime_free(&state)
    problems:core.Problems
    row:=skin_rig_load(&state,app.assets,app.allocator,id,&problems,core.NONE)
    testing.expect(t,row!=max(u32) && len(state.rigs[row].morphs)==0 && len(state.rigs[row].influences)==0)
    testing.expect_value(t,problems.count,0)
}

// The rooms of the morph targets of a rig, with the memory ending at each
// request in turn: the bind is refused whole with Out_Of_Memory, and with
// memory enough it goes through.
@(test)
morph_bind_without_memory_is_refused_whole :: proc(t:^testing.T) {
    targets:[3]asset.Morph_Target
    names:=[3]string{"Smile","Blink","Frown"}
    for &target,i in targets {
        target.weight=f32(i)*.25
        base.text_set(target.name[:],names[i])
    }
    saved:=context.allocator
    failure:=Runtime_Allocation_Failure{owner=saved}
    for count in 1..=len(targets) {
        rig:=Skin_Rig{id={5,7},revision=1,morphs=targets[:count]}
        state:=Morph_Playing{entity=core.Entity(1),source=core.Entity(2)}
        bound,refused:=false,false
        for budget in 0..<16 {
            failure.remaining=budget
            context.allocator={runtime_failure_allocator,&failure}
            bound=morph_bind(&state,rig,{},base.name_hash("Face"),1)
            context.allocator=saved
            failure.remaining=1000
            if bound {break}
            refused=true
            testing.expectf(t,state.error==.Out_Of_Memory && len(state.current)==0 && len(state.names)==0 && state.mesh=={},"%d targets with %d requests served: %v, %d bound",count,budget,state.error,len(state.current))
        }
        testing.expectf(t,bound && refused && state.error==.None && len(state.current)==count && len(state.curve_rows)==count,"%d targets: refused without memory, and bound with it",count)
        morph_playing_free(&state)
    }
}

@(test)
morph_replay_keeps_the_discovered_rig_after_the_first_bind :: proc(t:^testing.T) {
    w,replay:Morph_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    if !test_world_init(t,&replay) {return}
    defer test_world_destroy(&replay)
    plain,face:=base.Asset_Id{98,1},base.Asset_Id{98,2}
    core.add(&w.meshes,core.create(&w.entities),{mesh=plain})
    entity:=core.create(&w.entities)
    core.add(&w.meshes,entity,{mesh=face})
    test_world_settle(&w)
    target:=asset.Morph_Target{weight=.25}
    base.text_set(target.name[:],"Blink")
    cache:Skin_Runtime
    cache.rig_rows=make(map[base.Asset_Id]u32)
    defer {delete(cache.rig_rows);delete(cache.rigs)}
    append(&cache.rigs,Skin_Rig{id=plain,checked=1,revision=1},
        Skin_Rig{id=face,checked=1,revision=1,morphs={target}})
    cache.rig_rows[plain],cache.rig_rows[face]=0,1
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    playback:Playback
    morph_test_step(&w,&playback,&cache,&w.morphs,&app)
    if !testing.expect(t,test_world_copy(&replay,&w)) {return}
    morph_test_step(&w,&playback,&cache,&w.morphs,&app)
    morph_test_step(&replay,&playback,&cache,&replay.morphs,&app,resimulating=true)
    testing.expect_value(t,core.world_state_hash(&w,test_world_info(&w)),
        core.world_state_hash(&replay,test_world_info(&replay)))
    state,ok:=animation_morph_state(core.ref(&w.morphs),entity)
    testing.expect(t,ok && state.mesh==face && len(state.weights)==1 && state.weights[0]==.25)
}

@(test)
morph_replay_uses_resident_targets_without_changing_the_simulation :: proc(t:^testing.T) {
    w,snapshot:Morph_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    entity:=core.create(&w.entities)
    id:=base.Asset_Id{98,3}
    target:=asset.Morph_Target{weight=.25}
    base.text_set(target.name[:],"Blink")
    config:Morph_Weights
    morph_weight_set(&config,"Blink",.7)
    core.add(&w.meshes,entity,{mesh=id})
    core.add(&w.configs,entity,config)
    test_world_settle(&w)
    cache:Skin_Runtime
    cache.rig_rows=make(map[base.Asset_Id]u32)
    defer {delete(cache.rig_rows);delete(cache.rigs)}
    append(&cache.rigs,Skin_Rig{id=id,checked=1,revision=1,morphs={target}})
    cache.rig_rows[id]=0
    assets:host.Assets
    app:=host.App{assets=&assets,allocator=context.allocator}
    playback:Playback
    for _ in 0..<3 {morph_test_step(&w,&playback,&cache,&w.morphs,&app)}
    if !testing.expect(t,test_world_copy(&snapshot,&w)) {return}
    for tick in 0..<3 {
        if tick==1 {
            morph_weight_set(core.edit(&w.configs,entity),"Blink",.3)
            morph_weight_set(core.edit(&snapshot.configs,entity),"Blink",.3)
        }
        morph_test_step(&w,&playback,&cache,&w.morphs,&app)
        morph_test_step(&snapshot,&playback,&cache,&snapshot.morphs,&app,resimulating=true)
        testing.expect_value(t,core.world_state_hash(&w,test_world_info(&w)),
            core.world_state_hash(&snapshot,test_world_info(&snapshot)))
    }
}

// The rollback check of the player: after each tick, a timeline of its own goes back to that tick and
// to the first, and composes what the straight run did, in what it settled and in what it says went
// wrong too. Its tables stamp their rows apart, so what binds is told by what the weights hold.
@(test)
morph_replay_in_a_timeline_of_its_own_binds_as_the_straight_run :: proc(t:^testing.T) {
    TICKS :: 8
    Case :: struct {name:string,configured,broken:bool}
    tick :: proc(w:^Morph_World,playback:^Playback,cache:^Skin_Runtime,app:^host.App,entity:core.Entity,c:Case,i:int,resimulating:bool) {
        // The weights change in the fifth tick; the curve is not finite in the third alone.
        if c.configured && i==4 {morph_weight_set(core.edit(&w.configs,entity),"Blink",.4,.Additive)}
        if c.broken {playback.states[0].curves[0].value.x=i==2?math.inf_f32(1):.5}
        morph_test_step(w,playback,cache,&w.morphs,app,resimulating)
        // As the loop does for the storages a step writes.
        for &revision in core.world_revisions(test_world_ref(w)) {revision+=1}
    }
    for c in ([]Case{{"weights of the mesh",false,false},{"weights of the entity",true,false},{"a curve that is not finite",true,true}}) {
        w,live,stage:Morph_World
        for world in ([]^Morph_World{&w,&live,&stage}) {if !test_world_init(t,world) {return}}
        defer {test_world_destroy(&w);test_world_destroy(&live);test_world_destroy(&stage)}
        entity:=core.create(&w.entities)
        id:=base.Asset_Id{98,4}
        target:=asset.Morph_Target{weight=.25}
        base.text_set(target.name[:],"Blink")
        core.add(&w.meshes,entity,{mesh=id})
        core.add(&w.animations,entity,ANIMATION_DEFAULT)
        if c.configured {
            config:Morph_Weights
            morph_weight_set(&config,"Blink",.1,.Additive)
            core.add(&w.configs,entity,config)
        }
        test_world_settle(&w)
        cache:Skin_Runtime
        cache.rig_rows=make(map[base.Asset_Id]u32)
        defer {delete(cache.rig_rows);delete(cache.rigs)}
        append(&cache.rigs,Skin_Rig{id=id,checked=1,revision=1,morphs={target}})
        cache.rig_rows[id]=0
        assets:host.Assets
        app:=host.App{assets=&assets,allocator=context.allocator}
        defer host.app_content_destroy(&app)
        playback:Playback;defer playback_free(&playback)
        if c.broken {
            pose:=state_get(&playback,entity)
            pose.seen,pose.curves_ready=playback.frame,true
            test_binding_add(&pose.curves,Curve_Output{target=base.name_hash("Blink"),property=.Float,weight=1})
        }
        info,ref:=test_world_info(&w),test_world_ref(&w)
        history:core.Prediction_History
        if !testing.expect(t,core.prediction_init(&history,info,TICKS)) {return}
        defer core.prediction_destroy(&history)
        marks:=make([]core.Copy_Mark,core.copy_marks_count(info),context.temp_allocator)
        hashes:[TICKS]u64
        run: for i in 0..<TICKS {
            if !testing.expect(t,core.prediction_save(&history,i,ref)) {return}
            tick(&w,&playback,&cache,&app,entity,c,i,false)
            hashes[i]=core.world_state_hash(&w,info)
            core.prediction_park(info,&w,&live)
            defer core.prediction_park(info,&w,&live)
            for from in ([]int{i,0}) {
                if !testing.expect(t,core.prediction_restore(&history,from,ref,&stage,parked=marks)) {return}
                for again in from..=i {
                    tick(&w,&playback,&cache,&app,entity,c,again,true)
                    if !testing.expectf(t,core.world_state_hash(&w,info)==hashes[again],"%s: tick %d diverged, replayed from %d",c.name,again,from) {break run}
                }
            }
        }
    }
}
