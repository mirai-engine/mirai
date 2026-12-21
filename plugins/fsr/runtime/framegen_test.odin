package fsr

import "core:testing"
import render "mirai:engine/render"

@(test)
fsr_pipelines_fit_the_renderer_and_use_only_the_resources_they_declare :: proc(t:^testing.T) {
    renderer:=new(render.Renderer)
    defer free(renderer)
    state:Fsr_Runtime
    for sharpness in ([]f32{0,0.5}) {
        state.sharpness=sharpness
        for generate in ([]bool{false,true}) {
            renderer.main_pipeline=0
            storage:Fsr_Resolve
            desc:=fsr_resolve(&state,&storage,generate)
            handle,problem:=render.resolve(renderer,desc)
            testing.expect(t,handle!=0 && renderer.main_pipeline==handle,problem)
            testing.expect_value(t,len(desc.passes),9 if sharpness>0 else 8)
            declared:bit_set[render.Render_Resource]
            for resource in desc.resources {
                testing.expectf(t,resource.id>=.Custom0 && resource.id not_in declared,"%v declared twice or not custom",resource.id)
                declared+={resource.id}
            }
            testing.expect_value(t,len(desc.resources),len(FSR_RESOURCES)+len(FG_RESOURCES) if generate else len(FSR_RESOURCES))
            testing.expect_value(t,len(desc.after_output),3 if generate else 0)
            for passes,late in ([][]render.Render_Pass_Desc{desc.passes,desc.after_output}) {
                for pass,at in passes {
                    testing.expect(t,pass.stage==.Custom && pass.user==&state && pass.record!=nil)
                    testing.expectf(t,len(pass.uses)<=render.RENDER_USE_CAPACITY,"%s: %d uses",pass.name,len(pass.uses))
                    reads,writes:bit_set[render.Render_Resource]
                    for use in pass.uses {
                        testing.expectf(t,use.resource<.Custom0 || use.resource in declared,"%s uses %v undeclared",pass.name,use.resource)
                        if use.access==.Write {writes+={use.resource}} else {reads+={use.resource}}
                    }
                    if pass.record==fsr_exposure_record {
                        testing.expect(t,.Exposure not_in reads && INPUT_EXPOSURE in writes)
                        testing.expect(t,FRAME_INFO in writes && at==0 && late==0)
                    }
                    if pass.record==fsr_prepare_inputs_record {
                        testing.expect(t,.Depth in reads && .Motion in reads && .Display in reads)
                    }
                    if pass.record==fsr_prepare_reactivity_record {
                        testing.expect(t,.Composition in reads && .Reactive in reads)
                    }
                    testing.expect_value(t,.Taa in writes,late==0 && at==len(passes)-1)
                    testing.expect_value(t,.Generated in writes,late==1 && at==len(passes)-1)
                }
            }
        }
    }
}

@(test)
fsr_framegen_spd_matches_ffx_spd_setup :: proc(t:^testing.T) {
    groups_x,groups_y,levels:=fg_spd(1920,1080)
    testing.expect(t,groups_x==30 && groups_y==17 && levels==10)
    groups_x,groups_y,levels=fg_spd(1280,720)
    testing.expect(t,groups_x==20 && groups_y==12 && levels==10)
    s:render.Pass
    s.output_width,s.output_height=1920,1080
    testing.expect(t,fi_pyramid_levels(&s)==10)
    s.output_width,s.output_height=2560,1440
    testing.expect(t,fi_pyramid_levels(&s)==11)
}
