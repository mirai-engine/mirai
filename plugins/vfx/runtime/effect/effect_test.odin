package effect

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

@(test)
particle_effects_keep_their_values_parameters_hidden_fields_and_assets :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    info:=PARTICLE_DEFAULTS
    testing.expect_value(t,info.pivot,[2]f32{.5,.5})
    info.pivot={0,.75}
    info.rate,info.render,info.material,info.sub_particle,info.trigger=120,.Ribbon,{3,4},{5,6},.Death
    info.bursts[1]={time=0.5,count=9,cycles=2,interval=0.1}
    info.velocity={{-1,2,0},{1,3,0}}
    info.shape,info.shape_offset=.Cylinder,{0.5,-1.5,2}
    info.size_over_life.values[1]=0.25
    info.light={color={1,0.5,0.2},intensity=400,range=8,radius=0.1,fraction=0.5,max_lights=12,indirect=1,scattering=0.5}
    info.blend,info.distortion=.Distort,0.12
    info.flipbook_motion,info.flipbook_motion_scale={11,12},0.5
    info.vortex_strength,info.vortex_pull,info.orbit_speed,info.orbit_radius=-4,3,-1.5,2
    info.noise_octaves,info.radial_speed,info.spin_drag=3,-5,2
    info.ribbon_taper,info.ribbon_fade,info.velocity_align,info.flipbook_mode=0.2,0.7,1,.Clamp
    base.text_set(info.program[:],"Swirl")
    hidden:[2]Particle_Field
    base.text_set(hidden[0].name[:],"noise")
    base.text_set(hidden[1].name[:],"bursts")
    parameters:[3]Particle_Parameter
    base.text_set(parameters[0].name[:],"radius")
    parameters[0].kind,parameters[0].components,parameters[0].value=.Float,1,{2.5,0,0,0}
    base.text_set(parameters[1].name[:],"pattern")
    parameters[1].kind,parameters[1].components,parameters[1].texture=.Texture,1,{9,10}
    path:=fmt.tprintf("%s/spark.particle",base.test_folder(t,"effect"))
    parameters[2]=parameters[0]
    parameters[2].layer=1
    layers:=[2]Particle_Info{particle_preset(.Fire),particle_preset(.Smoke)}
    testing.expect_value(t,particle_save(path,&types,{
        id={7,8},info=info,layers=layers[:],parameters=parameters[:],hidden=hidden[:],
    }),asset.Error.None)

    a:asset.Asset
    testing.expect_value(t,asset.asset_load(&a,path),asset.Error.None)
    defer asset.asset_close(&a)
    view,error:=particle_view(&a,&types)
    testing.expect_value(t,error,asset.Error.None)
    testing.expect(t,view.info==info)
    testing.expect(t,len(view.layers)==2 && view.layers[0]==layers[0] && view.layers[1]==layers[1])
    testing.expect(t,len(view.hidden)==2 && serial.text_field(view.hidden[1].name[:])=="bursts")
    testing.expect(t,particle_hidden(view.hidden,"noise") && !particle_hidden(view.hidden,"rate"))
    testing.expect(t,len(view.parameters)==3 && view.parameters[0]==parameters[0])
    testing.expect(t,particle_parameter_find(view.parameters,"radius",1)==&view.parameters[2])
    found:=particle_parameter_find(view.parameters,"pattern")
    testing.expect(t,found!=nil && found.texture==base.Asset_Id{9,10})
    testing.expect_value(t,len(a.dependencies),4) // its material, its flipbook motion, its sub particle and the texture of a parameter
    testing.expect_value(t,a.blob.header.kind_version,u16(PARTICLE_VERSION))

    // An effect of the version before is not read: there is no reading of old ones.
    old:asset.Document
    testing.expect_value(t,particle_document(&old,&types,{id={7,8},info=info}),asset.Error.None)
    old.kind_version=PARTICLE_VERSION-1
    old_path:=fmt.tprintf("%s/old.particle",base.test_folder(t,"effect"))
    testing.expect_value(t,asset.document_save(&old,old_path),asset.Error.None)
    asset.document_destroy(&old)
    b:asset.Asset
    if testing.expect_value(t,asset.asset_load(&b,old_path),asset.Error.None) {
        _,old_error:=particle_view(&b,&types)
        testing.expect_value(t,old_error,asset.Error.Version)
        asset.asset_close(&b)
    }

    bad:=info
    bad.rate=math.nan_f32()
    testing.expect_value(t,particle_save(path,&types,{id={7,8},info=bad}),asset.Error.Invalid)

    // As many layers as an effect holds, each with its parameters, and not one more.
    many:[PARTICLE_LAYERS]Particle_Info
    each:[PARTICLE_LAYERS]Particle_Parameter
    for &layer,i in many {
        layer=particle_preset(.Smoke)
        layer.rate=f32(i)
        each[i]=parameters[0]
        each[i].layer=u8(i)
    }
    testing.expect_value(t,particle_save(path,&types,{id={7,8},info=many[0],layers=many[1:],parameters=each[:]}),asset.Error.None)
    full:asset.Asset
    testing.expect_value(t,asset.asset_load(&full,path),asset.Error.None)
    defer asset.asset_close(&full)
    read,read_error:=particle_view(&full,&types)
    testing.expect_value(t,read_error,asset.Error.None)
    testing.expect(t,len(read.layers)==PARTICLE_LAYERS-1 && read.layers[PARTICLE_LAYERS-2]==many[PARTICLE_LAYERS-1])
    testing.expect_value(t,len(read.parameters),PARTICLE_LAYERS)
    testing.expect_value(t,particle_save(path,&types,{id={7,8},info=info,layers=many[:]}),asset.Error.Invalid)
    // The parameters of all the layers have a room of their own.
    crowd:[PARTICLE_EFFECT_PARAMETERS+PARTICLE_LAYERS]Particle_Parameter
    for &parameter,i in crowd {
        parameter=parameters[0]
        base.text_set(parameter.name[:],fmt.tprintf("p%d",i/PARTICLE_LAYERS))
        parameter.layer=u8(i%PARTICLE_LAYERS)
    }
    testing.expect(t,particle_parameters_validate(crowd[:PARTICLE_EFFECT_PARAMETERS],PARTICLE_LAYERS).message=="")
    testing.expect(t,particle_parameters_validate(crowd[:],PARTICLE_LAYERS).message!="")
}

@(test)
demo_particle_effects_load_at_the_current_version :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    walker:=os.walker_create(#directory+"/../../../../demo/assets")
    defer os.walker_destroy(&walker)
    count:=0
    for file in os.walker_walk(&walker) {
        if file.type!=.Regular || !strings.has_suffix(file.name,PARTICLE_EXTENSION) {continue}
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&a,file.fullpath),asset.Error.None) {return}
        defer asset.asset_close(&a)
        _,err:=particle_view(&a,&types)
        testing.expectf(t,err==.None,"%s failed to load (%v)",file.fullpath,err)
        count+=1
    }
    testing.expect(t,count>0)
}

@(test)
invalid_effects_say_which_field_and_how_to_correct_it :: proc(t:^testing.T) {
    Case :: struct {change:proc(p:^Particle_Info),field:string}
    cases:=[?]Case{
        {proc(p:^Particle_Info) {p.speed[1]=math.inf_f32(1)},"speed"},
        {proc(p:^Particle_Info) {p.shell=2},"shell"},
        {proc(p:^Particle_Info) {p.shape=Particle_Shape(9)},"shape"},
        {proc(p:^Particle_Info) {p.shape_offset.y=math.nan_f32()},"shape_offset"},
        {proc(p:^Particle_Info) {p.shape_offset.z=math.inf_f32(-1)},"shape_offset"},
        {proc(p:^Particle_Info) {p.size_over_life.times[2]=0.1},"size_over_life"},
        {proc(p:^Particle_Info) {p.color_over_life.times[0]=-1},"color_over_life"},
        {proc(p:^Particle_Info) {p.size_over_life.values[3]=-1},"size_over_life"},
        {proc(p:^Particle_Info) {p.render=Particle_Render(9)},"render"},
        {proc(p:^Particle_Info) {p.emission_mode=asset.Emission_Mode(7)},"emission_mode"},
        {proc(p:^Particle_Info) {p.bursts[3].interval=-1},"bursts"},
        {proc(p:^Particle_Info) {p.render,p.sort,p.meshes[0],p.meshes[2]=.Mesh,.On,{1,2},{3,4}},"sort"},
        {proc(p:^Particle_Info) {p.mesh_weights[1]=-1},"mesh_weights"},
        {proc(p:^Particle_Info) {p.facing=Particle_Facing(5)},"facing"},
        {proc(p:^Particle_Info) {p.lifetime={0,0}},"lifetime"},
        {proc(p:^Particle_Info) {p.blend=Particle_Blend(4)},"blend"},
        {proc(p:^Particle_Info) {p.blend,p.distortion=.Distort,-0.1},"distortion"},
        {proc(p:^Particle_Info) {p.distortion=math.inf_f32(1)},"distortion"},
        {proc(p:^Particle_Info) {p.flipbook_motion_scale=-1},"flipbook_motion_scale"},
        {proc(p:^Particle_Info) {p.flipbook_motion_scale=math.nan_f32()},"flipbook_motion_scale"},
        {proc(p:^Particle_Info) {p.vortex_strength=math.nan_f32()},"vortex_strength"},
        {proc(p:^Particle_Info) {p.vortex_pull=math.inf_f32(1)},"vortex_pull"},
        {proc(p:^Particle_Info) {p.orbit_speed=math.nan_f32()},"orbit_speed"},
        {proc(p:^Particle_Info) {p.orbit_radius=-1},"orbit_radius"},
        {proc(p:^Particle_Info) {p.noise_octaves=4},"noise_octaves"},
        {proc(p:^Particle_Info) {p.radial_speed=math.inf_f32(-1)},"radial_speed"},
        {proc(p:^Particle_Info) {p.spin_drag=-1},"spin_drag"},
        {proc(p:^Particle_Info) {p.ribbon_taper=1.01},"ribbon_taper"},
        {proc(p:^Particle_Info) {p.ribbon_fade=-0.1},"ribbon_fade"},
        {proc(p:^Particle_Info) {p.pivot.x=-.1},"pivot"},
        {proc(p:^Particle_Info) {p.pivot.y=1.1},"pivot"},
        {proc(p:^Particle_Info) {p.pivot.y=math.nan_f32()},"pivot"},
        {proc(p:^Particle_Info) {p.velocity_align=2},"velocity_align"},
        {proc(p:^Particle_Info) {p.flipbook_mode=Particle_Flipbook_Mode(5)},"flipbook_mode"},
        {proc(p:^Particle_Info) {p.ribbon_axis=Particle_Ribbon_Axis(2)},"ribbon_axis"},
        {proc(p:^Particle_Info) {p.scale.y=-1},"scale"},
        {proc(p:^Particle_Info) {p.ribbon_tile=-0.5},"ribbon_tile"},
        {proc(p:^Particle_Info) {p.light.intensity=-1},"light"},
        {proc(p:^Particle_Info) {p.light.range=-2},"light"},
        {proc(p:^Particle_Info) {p.light.radius=-0.1},"light"},
        {proc(p:^Particle_Info) {p.light.color.x=-0.5},"light"},
        {proc(p:^Particle_Info) {p.light.indirect=-1},"light"},
        {proc(p:^Particle_Info) {p.light.scattering=-1},"light"},
        {proc(p:^Particle_Info) {p.light.intensity=math.nan_f32()},"light"},
        {proc(p:^Particle_Info) {p.light.fraction=1.5},"light"},
        {proc(p:^Particle_Info) {p.light.fraction=-0.1},"light"},
        {proc(p:^Particle_Info) {p.render=Particle_Render(7)},"render"},
        {proc(p:^Particle_Info) {p.medium=Particle_Medium(3)},"medium"},
    }
    for c in cases {
        info:=PARTICLE_DEFAULTS
        c.change(&info)
        problem:=particle_validate({info=info})
        testing.expect_value(t,problem.field,c.field)
        testing.expect(t,problem.message!="")
    }
    info:=PARTICLE_DEFAULTS
    testing.expect_value(t,particle_validate({info=info}).message,"")
    for render in Particle_Render {
        info=PARTICLE_DEFAULTS
        info.render=render
        for field in ([]string{"ribbon_axis","ribbon_tile","ribbon_taper","ribbon_fade"}) {
            testing.expect_value(t,particle_field_applies(&info,field),render==.Ribbon)
        }
        for field in ([]string{"blend","material","lit"}) {
            testing.expect_value(t,particle_field_applies(&info,field),render!=.Light)
        }
        for field in ([]string{"flipbook_mode","flipbook_motion","flipbook_motion_scale"}) {
            testing.expect_value(t,particle_field_applies(&info,field),render!=.Light && render!=.Mesh)
        }
        testing.expect(t,particle_field_applies(&info,"light") && particle_field_applies(&info,"velocity"))
        testing.expect_value(t,particle_field_applies(&info,"pivot"),
            render==.Billboard || render==.Velocity || render==.Horizontal)
        testing.expect_value(t,particle_field_applies(&info,"facing"),render==.Mesh)
        testing.expect(t,!particle_field_applies(&info,"distortion"))
        info.blend=.Distort
        testing.expect_value(t,particle_field_applies(&info,"distortion"),render!=.Light)
        testing.expect_value(t,particle_validate({info=info}).message,"")
        for facing in Particle_Facing {
            info.facing=facing
            testing.expect_value(t,particle_field_applies(&info,"velocity_align"),
                render==.Billboard || render==.Horizontal || render==.Mesh && facing==.Tumble)
        }
    }
    info=PARTICLE_DEFAULTS
    info.scale={0,2,0}
    testing.expect_value(t,particle_scale(&info),[3]f32{1,2,1})
    // Some particles of a range may die as they are born.
    info.lifetime={0,2}
    testing.expect_value(t,particle_validate({info=info}).message,"")
    info.lifetime=PARTICLE_DEFAULTS.lifetime

    parameters:[2]Particle_Parameter
    base.text_set(parameters[0].name[:],"count")
    parameters[0].kind,parameters[0].components,parameters[0].value=.Uint,1,{-1,0,0,0}
    testing.expect_value(t,particle_validate({info=info,parameters=parameters[:1]}).field,"parameters")
    parameters[0].value={3,0,0,0}
    parameters[1]=parameters[0]
    testing.expect_value(t,particle_validate({info=info,parameters=parameters[:1]}).message,"")
    testing.expect_value(t,particle_validate({info=info,parameters=parameters[:]}).field,"parameters")
}

@(test)
particle_override_paths_distinguish_vectors_elements_and_hidden_text :: proc(t:^testing.T) {
    Case :: struct {path:string,kind:Particle_Value_Kind}
    for c in ([]Case{
        {"rate",.Float},{"colors.1",.Float},{"velocity.1",.Float},{"bursts.2.count",.Integer},
        {"color_over_life.colors.7",.Float},{"size_over_life.values.5",.Float},
        {"light.color",.Float},{"light.fraction",.Float},{"light.intensity",.Float},
        {"light.max_lights",.Integer},{"material",.Asset},{"meshes.3",.Asset},
        {"lit",.Bool},{"flipbook_mode",.Enum},
    }) {
        field,ok:=particle_value_at(c.path)
        testing.expectf(t,ok && field.kind==c.kind,"%s",c.path)
    }
    for path in ([]string{"program","program.0","bogus","colors","colors[1]",
        "flipbook.0","bursts.9.count","light.offset","light.shadows"}) {
        _,ok:=particle_value_at(path)
        _,hashed:=particle_value_find(base.name_hash(path))
        testing.expectf(t,!ok && !hashed,"%s is not an override path",path)
    }
}

@(test)
curves_and_gradients_accept_short_key_lists :: proc(t:^testing.T) {
    info:=PARTICLE_DEFAULTS
    info.size_over_life={times={1=0.4},values={0=1,1=2}}
    info.color_over_life={times={1=0.2,2=0.8},colors={0={1,0,0,1},1={1,1,0,1}}}
    testing.expect(t,particle_check({info=info}))
    testing.expect_value(t,particle_key_count(info.size_over_life.times[:]),2)
    testing.expect_value(t,particle_key_count(info.color_over_life.times[:]),3)
    info.color_over_life.times[1]=0.9
    testing.expect(t,!particle_check({info=info}))
}

@(test)
starter_presets_have_valid_motion_and_look :: proc(t:^testing.T) {
    for preset in Particle_Preset {
        info:=particle_preset(preset)
        testing.expect(t,particle_check({info=info}))
        testing.expect(t,info.rate>0 || info.bursts[0].count>0 || info.rate_over_distance>0)
    }
    smoke:=particle_preset(.Smoke)
    testing.expect(t,smoke.lit)
    beam:=particle_preset(.Beam)
    testing.expect(t,beam.render==.Beam && beam.beam_end!={} && beam.beam_arc!=0)
}

@(test)
particle_override_lookup_matches_serialized_leaves_without_allocating :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema,context.temp_allocator)
    fields:=particle_fields(&schema)
    testing.expect(t,len(fields)>0)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    for field in fields {
        data:=PARTICLE_DEFAULTS
        // The asset schema addresses array elements with brackets.
        parts:=strings.split(field.path,".",context.temp_allocator)
        path:=parts[0]
        for part in parts[1:] {
            format:="%s[%s]" if part[0]>='0' && part[0]<='9' else "%s.%s"
            path=fmt.tprintf(format,path,part)
        }
        index,bytes,err:=serial.value_slice(&schema,schema.lookup[Particle_Info],mem.ptr_to_bytes(&data),path)
        testing.expectf(t,err==.None && schema.types[index].id==field.info.id &&
            uintptr(raw_data(bytes))-uintptr(&data)==field.offset && len(bytes)==field.size &&
            field.top==parts[0],"%s",path)
        {
            context.allocator=mem.tracking_allocator(&tracker)
            context.temp_allocator=context.allocator
            by_name,named:=particle_value_at(field.path)
            by_hash,hashed:=particle_value_find(base.name_hash(field.path))
            by_hash.path=field.path
            testing.expectf(t,named && hashed && by_name==field && by_hash==field,"%s",field.path)
            testing.expect(t,particle_check({info=data}))
        }
        if field.kind==.Float {
            (^f32)(uintptr(&data)+field.offset+uintptr(field.size-4))^=math.nan_f32()
            top,finite:=particle_finite(&data)
            testing.expectf(t,!finite && top==field.top,"nonfinite %s",field.path)
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
}

// Auto sorts what looks otherwise in another order: Alpha sprites of several
// colors that overlap. On and Off are kept, but what adds or multiplies is never sorted.
@(test)
layers_sort_by_themselves_where_the_order_shows :: proc(t:^testing.T) {
    Case :: struct {name:string,change:proc(p:^Particle_Info),sorted:bool}
    for c in ([]Case{
        {"one color over itself",proc(p:^Particle_Info) {},false},
        {"two colors",proc(p:^Particle_Info) {p.colors[1].r=0},true},
        {"a color over its life",proc(p:^Particle_Info) {p.color_over_life.colors[1].g=0.5},true},
        {"lit",proc(p:^Particle_Info) {p.lit=true},true},
        {"a material",proc(p:^Particle_Info) {p.material={1,2}},true},
        {"lit rain",proc(p:^Particle_Info) {p.lit,p.shape,p.shape_size,p.size=true,.Box,{20,10,20},0.02},false},
        {"off",proc(p:^Particle_Info) {p.lit,p.sort=true,.Off},false},
        {"on",proc(p:^Particle_Info) {p.sort=.On},true},
        {"additive",proc(p:^Particle_Info) {p.lit,p.sort,p.blend=true,.On,.Additive},false},
        {"multiply",proc(p:^Particle_Info) {p.lit,p.sort,p.blend=true,.On,.Multiply},false},
        {"distort",proc(p:^Particle_Info) {p.sort,p.blend=.On,.Distort},false},
        {"a mesh asked",proc(p:^Particle_Info) {p.render,p.sort=.Mesh,.On},true},
        {"a ribbon",proc(p:^Particle_Info) {p.render,p.sort=.Ribbon,.On},false},
    }) {
        info:=PARTICLE_DEFAULTS
        c.change(&info)
        testing.expectf(t,particle_sorted(&info)==c.sorted,"%s",c.name)
    }
    for preset in Particle_Preset {
        info:=particle_preset(preset)
        testing.expectf(t,particle_sorted(&info)==(preset==.Smoke),"%v",preset)
    }
}
