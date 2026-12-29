package vfx_editor

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:editor/kit"
import "mirai:host"
import "mirai:project"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"
import vfx "plugins:vfx/runtime"
import "plugins:vfx/runtime/effect"

@(test)
particle_document_shows_every_field_of_the_effect_once_in_its_group :: proc(t:^testing.T) {
    fields:=runtime.type_info_base(type_info_of(effect.Particle_Info)).variant.(^runtime.Type_Info_Struct)
    testing.expect(t,int(fields.field_count)<=PARTICLE_FIELDS)
    // The first field names its group, and every group tag names one.
    testing.expect_value(t,particle_group(fields.tags[0],.Program),Particle_Group.Spawn)
    seen:bit_set[Particle_Group]
    group:Particle_Group
    for i in 0..<int(fields.field_count) {
        if tagged,_:=serial.field_tag(fields.tags[i]);tagged.section!="" {
            _,known:=reflect.enum_from_name(Particle_Group,tagged.section)
            testing.expectf(t,known,"%s names group %q",fields.names[i],tagged.section)
        }
        group=particle_group(fields.tags[i],group)
        seen+={group}
    }
    testing.expect_value(t,seen,bit_set[Particle_Group]{.Spawn,.Shape,.Motion,.Look,.Collision,.Light,.Program})
}

@(test)
particle_document_keeps_its_edits_over_a_file_read_again_and_builds_the_file_to_write :: proc(t:^testing.T) {
    info:=effect.PARTICLE_DEFAULTS
    stored:=[1]effect.Particle_Parameter{{kind=.Float,components=1,value={0.5,0,0,0}}}
    base.text_set(stored[0].name[:],"strength")
    hidden:=[2]effect.Particle_Field{}
    base.text_set(hidden[0].name[:],"rate")
    base.text_set(hidden[1].name[:],"no_such_field")
    file:=particle_file_of({info=info,parameters=stored[:],hidden=hidden[:1]})
    testing.expect(t,file.parameter_count==1 && file.hidden_count==1)
    held:=file
    testing.expect(t,!effect_edited(&held,&file))
    held.info.duration=5
    testing.expect(t,effect_edited(&held,&file))
    // Another writer changed the file: what the document did not change follows it.
    now:=file
    now.info.duration,now.info.rate=3,40
    base.text_set(now.info.program[:],"sparks")
    now.parameters[0].value[0]=0.75
    effect_merge(&held,&file,&now)
    testing.expect_value(t,held.info.duration,f32(5))
    testing.expect_value(t,held.info.rate,f32(40))
    testing.expect_value(t,base.text_get(held.info.program[:]),"sparks")
    testing.expect_value(t,held.parameters[0].value[0],0.75)
    file=now
    effect_hidden_toggle(&held,"lifetime")
    effect_hidden_toggle(&held,"rate")
    effect_hidden_toggle(&held,"rate")
    testing.expect(t,held.hidden_count==2 && effect.particle_hidden(held.hidden[:2],"lifetime") && effect.particle_hidden(held.hidden[:2],"rate"))
    // Hidden fields the panel changed stay when the file changes them too.
    now.hidden,now.hidden_count={},0
    effect_merge(&held,&file,&now)
    testing.expect_value(t,held.hidden_count,2)
    built:=particle_desc(&held)
    testing.expect_value(t,built.info,held.info)
    testing.expect(t,len(built.parameters)==1 && len(built.hidden)==2)
    problem:=effect.particle_validate(built)
    testing.expectf(t,problem.message=="","%s: %s",problem.field,problem.message)
    // Reverting every edit leaves nothing to write.
    held=file
    testing.expect(t,!effect_edited(&held,&file))
}

@(test)
particle_document_parameters_take_the_kind_the_program_declares_and_go_back_to_the_file :: proc(t:^testing.T) {
    tint:=gpu.Program_Parameter{name="tint",kind=.Float,components=3,defaults={1,1,1,0},min=0,max=1}
    noise:=gpu.Program_Parameter{name="noise",kind=.Texture,components=1}
    file:Particle_File
    held:=file
    testing.expect(t,effect_parameter_put(&held,&tint,{0.5,0.25,1,9},{}))
    stored:=effect_parameter(&held,"tint")
    testing.expect(t,stored!=nil && stored.kind==.Float && stored.components==3 && stored.value==[4]f64{0.5,0.25,1,0})
    testing.expect_value(t,effect.particle_parameter_validate(stored).message,"")
    testing.expect(t,effect_parameter_put(&held,&noise,{1,2,3,4},{7,8}))
    texture:=effect_parameter(&held,"noise")
    testing.expect(t,texture!=nil && texture.kind==.Texture && texture.texture==base.Asset_Id{7,8} && texture.value=={})
    testing.expect_value(t,effect.particle_parameter_validate(texture).message,"")
    testing.expect_value(t,effect.particle_parameters_validate(held.parameters[:held.parameter_count]).message,"")
    testing.expect(t,effect_edited(&held,&file))
    // The file stores another texture and no tint.
    effect_parameter_put(&file,&noise,{},{9,9})
    effect_parameter_revert(&held,&file,"tint")
    testing.expect(t,effect_parameter(&held,"tint")==nil)
    effect_parameter_revert(&held,&file,"noise")
    testing.expect(t,!effect_edited(&held,&file))
    // A parameter taken away moves the next ones down and leaves the last slot empty.
    effect_parameter_put(&held,&tint,{0,0,0,0},{})
    effect_parameter_remove(&held,"noise")
    testing.expect_value(t,held.parameter_count,1)
    testing.expect_value(t,base.text_get(held.parameters[0].name[:]),"tint")
    testing.expect_value(t,held.parameters[1],effect.Particle_Parameter{})
}

@(test)
particle_api_round_trips_typed_parameters_per_layer :: proc(t:^testing.T) {
    renderer:=new(gpu.Renderer,context.temp_allocator)
    renderer.programs={loaded=true,programs={{id=1,name="Test",domain=.Vfx,parameters={
        {name="tint",kind=.Float,components=3},{name="on",kind=.Bool,components=1},
    }}}}
    s:=new(editor.Session,context.temp_allocator)
    s.app=&host.App{renderer=renderer,assets=&host.Assets{renderer=renderer}}
    file:Particle_File
    base.text_set(file.info.program[:],"Test")
    call:=api.Call{allocator=context.temp_allocator}
    text::`{"tint":[0.25,0.5,1],"on":true}`
    testing.expect(t,particle_parameters_read(s,&call,text,&file.info,&file,1))
    params:=file.parameters[:file.parameter_count]
    testing.expect_value(t,string(particle_parameters_json(&call,params,1)),text)
    testing.expect_value(t,string(particle_parameters_json(&call,params)),"{}")
    for invalid in ([]string{`{"tint":1}`,`{"tint":[1,2]}`,`{"tint":[1,2,3,4]}`,`{"on":[2]}`}) {
        call={allocator=context.temp_allocator}
        testing.expect(t,!particle_parameters_read(s,&call,invalid,&file.info,&file) &&
            call.error.code==api.INVALID_PARAMS)
    }
}

@(test)
particle_document_builds_the_rows_of_every_field_and_its_eyes_hide_them :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,ui.context_init(&ctx,{}) && kit.theme_set(&ctx)) {return}
    defer ui.context_destroy(&ctx)
    g:=editor.Editor_Ui{ctx=&ctx}
    inspector:editor.Inspector
    app:host.App
    s:=new(editor.Session)
    defer free(s)
    info:core.World_Info
    s.gui,s.inspector,s.app,s.info=&g,&inspector,&app,&info
    p:Effect_Document
    p.read=true
    p.file.info=effect.PARTICLE_DEFAULTS
    p.held=p.file
    p.base=p.file
    p.held.info.size_over_life.values[1]=2
    p.open={.Spawn=true,.Shape=true,.Motion=true,.Look=true,.Collision=true,.Light=true,.Program=true}
    frame :: proc(t:^testing.T,ctx:^ui.Context,s:^editor.Session,p:^Effect_Document,app:^host.App,input:ui.Input) {
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(264),height=ui.FIT,direction=.Column,gap=3}) {effect_rows(s,p,app.assets)}
        output:=ui.frame_end(ctx)
        testing.expect(t,!output.overflow)
        testing.expect_value(t,ctx.stats.layout_errors,u32(0))
        stats:=ctx.stats
        testing.expect(t,stats.dropped_elements==0 && stats.dropped_widgets==0 && stats.dropped_paints==0 && stats.dropped_text==0 && stats.dropped_clips==0)
    }
    still:=ui.Input{size={300,6000},pointer_absent=true,dt=1.0/60}
    for _ in 0..<3 {frame(t,&ctx,s,&p,&app,still)}
    // A frame that changes nothing allocates nothing.
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    {
        context.allocator=mem.tracking_allocator(&track)
        frame(t,&ctx,s,&p,&app,still)
        testing.expect(t,!effect_edited(&p.held,&p.held))
    }
    testing.expect_value(t,track.total_allocation_count,i64(0))
    // A click on the eye of lifetime hides it from the instances.
    index:=-1
    fields:=runtime.type_info_base(type_info_of(effect.Particle_Info)).variant.(^runtime.Type_Info_Struct)
    for name,at in fields.names[:fields.field_count] {if name=="lifetime" {index=at}}
    eye,found:=ui.widget_rect(&ctx,ui.id(&ctx,"hidden",index+1))
    if !testing.expect(t,found) {return}
    for phase in 0..<3 {
        input:=ui.Input{size={300,6000},pointer=ui.rect_center(eye),dt=1.0/60}
        if phase==1 {input.down,input.pressed={.Left},{.Left}}
        if phase==2 {input.released={.Left}}
        frame(t,&ctx,s,&p,&app,input)
    }
    testing.expect(t,p.held.hidden_count==1 && base.text_get(p.held.hidden[0].name[:])=="lifetime")
    testing.expect(t,p.held.info.size_over_life.values[1]==2 && effect_edited(&p.held,&p.file))
}

@(test)
the_preview_of_a_document_shows_what_its_rows_hold_and_frames_where_its_particles_reach :: proc(t:^testing.T) {
    info:=effect.PARTICLE_DEFAULTS
    info.duration,info.rate=1,0
    info.bursts={}
    info.bursts[0]={time=0.5,count=10,cycles=1}
    info.lifetime={1,1}
    cycle,shown:=particle_span(&info)
    testing.expect(t,cycle==1 && shown==2)
    // The values the rows changed and the file does not have yet are those of an instance; assets are not.
    file:=particle_file_of({info=info})
    held:=file
    held.info.colors[1]={1,0,0,1}
    held.info.material={3,4}
    override:=preview_values(&held,&file)
    testing.expect_value(t,override.count,u32(1))
    resolved:=vfx.particle_resolve(nil,{},&override)
    testing.expect_value(t,resolved.colors[1],[4]f32{1,0,0,1})
    testing.expect_value(t,resolved.material,base.Asset_Id{})
    tint:=gpu.Program_Parameter{name="tint",kind=.Float,components=1,max=1}
    effect_parameter_put(&held,&tint,{0.5,0,0,0},{})
    override=preview_values(&held,&file)
    testing.expect(t,override.count==2 && override.names[1]==vfx.parameter_hash("tint"))
    // Up from a cone, then down where gravity pulls: the box holds both.
    info.speed,info.gravity={2,2},1
    low,high:=effect_reach(nil,&info)
    testing.expect(t,high.y>0.3 && low.y<-6,"it goes up and falls")
    testing.expect(t,low.x<0 && high.x>0 && low.z<0 && high.z>0)
    info={size={2,2},size_over_life={values={0=1}},pivot={0,.5}}
    low,high=effect_reach(nil,&info)
    testing.expect(t,low.x<=-2 && high.x>=2)
    info={lifetime={1,1},velocity={{8,0,0},{8,0,0}},orbit_speed=1,orbit_radius=3}
    low,high=effect_reach(nil,&info)
    testing.expect(t,low.z<=-11 && high.x>=11)
    info.radial_speed,info.vortex_pull,info.vortex_strength=-2,4,-1
    info.stretch,info.velocity_align=1,1
    low,high=effect_reach(nil,&info)
    testing.expect(t,low.z<=-20 && high.x>=20)
    info={lifetime={1,1},shape=.Cylinder,shape_size={1,2,0},shape_offset={0,10,-5}}
    low,high=effect_reach(nil,&info)
    testing.expect(t,low.y<=8 && low.y>0 && high.y>=12 && low.z<=-6 && high.z<0)
}

@(test)
particle_api_and_preview_keep_independent_layer_edits_on_reload :: proc(t:^testing.T) {
    call:=api.Call{raw=`{"layers":[{}],"hidden":["rate"]}`,allocator=context.temp_allocator}
    params:=Particle_Inspect_Params{values=`{"rate":25}`,hidden=[]string{"rate"},
        layers=[]Particle_Layer_Params{{values=`{"rate":2,"sort":"On"}`}}}
    file:=particle_file_of({info=effect.PARTICLE_DEFAULTS})
    if !testing.expect(t,particle_params_apply(nil,&call,&params,&file)) {return}
    testing.expect(t,file.info.rate==25 && file.layer_count==1 && file.layers[0].rate==2 && file.hidden_count==1)
    mode,reason:=asset_layer_mode(&file.layers[0])
    testing.expect(t,mode=="stateful" && reason=="depth_sort" && !preview_stateless(&file.info,file.layers[:1]))
    held,now:=file,file
    held.layers[0].sort=.Off
    held.layers[0].bursts[1].count=7
    now.layers[0].bursts[1].time=0.2
    now.layers[0].rate=5
    effect_merge(&held,&file,&now)
    testing.expect(t,held.layers[0].rate==5 && held.layers[0].bursts[1].count==7 &&
        held.layers[0].bursts[1].time==0.2 && preview_stateless(&held.info,held.layers[:1]))
    orbit:=held.info
    orbit.orbit_speed,orbit.acceleration=2,{1,0,0}
    testing.expect(t,!preview_stateless(&orbit,held.layers[:1]))
    override:=preview_values(&held,&now)
    testing.expect_value(t,string(particle_overrides_json(&call,&override)),
        `{"layers.1.bursts.1.count":7,"layers.1.sort":"Off"}`)
    testing.expect_value(t,string(particle_overrides_json(&call,&vfx.Particle_Override{})),"{}")
}

@(test)
an_analytical_preview_seeks_every_clock_even_after_its_last_birth :: proc(t:^testing.T) {
    p:=Effect_Preview{emitter=core.Entity(3),stateless=true}
    clocks:vfx.Particle_Clocks
    defer core.value_free(&clocks,type_info_of(vfx.Particle_Clocks))
    primary,_:=core.entity_map_put(&clocks.clocks,p.emitter,vfx.Emitter_Clock{layers=1})
    if !testing.expect(t,core.pool_resize(&clocks.layers,&primary.layer_group,1)) {return}
    other:=vfx.clock_find(&clocks,p.emitter,1)
    other.done=true
    primary.emission={duration=1,rate=4,longest=1,prewarm=true}
    other.emission={duration=1,longest=1,bursts={0={count=2}}}
    for time,i in ([]f32{300,0.25,0,12.5}) {
        testing.expect(t,preview_seek(&p,&clocks,time))
        testing.expect(t,primary.emitted==4+u64(time*4) && other.emitted>=2)
        testing.expect(t,p.time==time && primary.time==f64(time) && other.time==f64(time))
        testing.expect(t,primary.generation==u32(i+1) && primary.generation==other.generation && !other.done)
    }
    p.stateless=false
    testing.expect(t,!preview_seek(&p,&clocks,0) && primary.time==12.5 && other.time==12.5)
}
