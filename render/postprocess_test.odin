package mirai_render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:rhi"
import "mirai:render/abi"

// The values of ColorGrade by its parameters, in the order of its source.
@(private="file")
Grade :: struct {
    tint,offset,contrast:[3]f32,
    saturation:f32,
}

@(private="file")
GRADE_DEFAULT :: Grade{tint=1,contrast=1,saturation=1}

// The effect of the built-in ColorGrade with the values of g, each at the
// offset of its parameter.
@(private="file")
grade_desc :: proc(r:^Renderer,g:Grade) -> (desc:Postprocess_Desc) {
    program:=program_find(r,"ColorGrade",.Postprocess)
    if program==nil {return}
    desc.program,desc.enabled=program.id,true
    words:=(^[64]f32)(&desc.params)
    g:=g
    for v in ([]struct{name:string,value:[]f32}{
        {"tint",g.tint[:]},{"offset",g.offset[:]},{"contrast",g.contrast[:]},{"saturation",([^]f32)(&g.saturation)[:1]},
    }) {
        parameter:=program_parameter(program,v.name)
        if parameter==nil || int(parameter.components)!=len(v.value) {return {}}
        for x,i in v.value {words[int(parameter.offset)/4+i]=x}
    }
    return
}

// What ColorGrade gives c: the grade of the exposed image, with
// the luminance of the working space.
@(private="file")
grade_reference :: proc(c:[3]f32,g:Grade) -> (out:[3]f32) {
    for i in 0..<3 {out[i]=math.pow(max(c[i]*g.tint[i]+g.offset[i],1e-8)/0.18,g.contrast[i])*0.18}
    luma:=0.2126*out.r+0.7152*out.g+0.0722*out.b
    for &v in out {v=max(luma+(v-luma)*g.saturation,0)}
    return
}

@(test)
postprocess_gpu_order_stage_filter_and_hdr_ldr_precision :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.gi_enabled=false;settings.taa=false;settings.trace_mode=.Software
    f:Fixture
    if !fixture_init(t,&f,8,8,settings,hardware_rt=false) {return}
    defer fixture_destroy(&f)
    r,d:=f.renderer,f.device
    // The passes run on the targets of the scene of the window, which its first frame makes.
    if !testing.expect(t,scene_targets(r,&r.main),r.error) {return}
    doubled,raised,halved:=GRADE_DEFAULT,GRADE_DEFAULT,GRADE_DEFAULT
    doubled.tint,raised.contrast,halved.tint=2,.5,.5
    a,b,after:=grade_desc(r,doubled),grade_desc(r,raised),grade_desc(r,halved)
    after.after_tonemap=true
    hdr:[8*8][4]f16;ldr:[8*8][4]u8
    for i in 0..<len(hdr) {hdr[i]={.2,.4,.6,1};ldr[i]={51,102,153,255}}
    testing.expect(t,rhi.texture_upload(d,r.targets.display,mem.slice_data_cast([]u8,hdr[:]),8*8))
    testing.expect(t,rhi.texture_upload(d,r.targets.ldr,mem.slice_data_cast([]u8,ldr[:]),8*4))
    execute :: proc(t:^testing.T,r:^Renderer,input:rhi.Texture,after:bool,inspection:=View_Inspection{})->rhi.Texture {
        cmd,ok:=rhi.frame_begin(r.device);testing.expect(t,ok,rhi.device_error(r.device));if !ok {return input}
        frame:=Gpu_Frame{resolution={8,8},inv_resolution={.125,.125}}
        rhi.cmd_set_constants(cmd,SLOT_FRAME,&frame,size_of(frame))
        rhi.cmd_bind_sampler(cmd,SLOT_LINEAR_SAMPLER,r.linear_sampler);rhi.cmd_bind_sampler(cmd,SLOT_POINT_SAMPLER,r.point_sampler)
        pass:=Pass{r=r,cmd=cmd,view=&r.main,t=&r.main.targets,inspection=inspection}
        _,pass.plan=view_plan(r,0,true)
        visibility_plan(&pass)
        testing.expect(t,opaque_targets_prepare(&pass) && transient_targets(&pass),r.error)
        testing.expect_value(t,pass.t.normal!=0,postprocess_reads_normal(&pass))
        testing.expect(t,pass.t.motion==0 && pass.t.direct_marks==0)
        target:=postprocess_passes(&pass,input,after)
        testing.expect(t,rhi.frame_end(r.device,cmd),rhi.device_error(r.device))
        return target
    }
    // An exposure of one: the effects before the tonemap see the values as they are.
    made:=rhi.immediate_begin(d);testing.expect(t,view_exposure_buffers(r,made,&r.main));testing.expect(t,rhi.immediate_end(d,made))
    one:=[1]Gpu_Exposure{{exposure=1,source=abi.EXPOSURE_METERED}};testing.expect(t,rhi.buffer_upload_slice(d,r.main.exposure,0,one[:]))
    renderer_set_postprocesses(r,{count=3,entries={0=a,1=after,2=b}})
    target:=execute(t,r,r.targets.display,false)
    testing.expect_value(t,target,r.targets.post_hdr[1])
    pixels:[8*8][4]f16;testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
    // b raises each channel to its contrast around middle gray: 0.18·(c/0.18)^0.5.
    expected:=Vec3{.268328,.379473,.464758}
    for axis in 0..<3 {testing.expectf(t,abs(f32(pixels[0][axis])-expected[axis])<.003,"HDR axis%d got%v expected%v",axis,f32(pixels[0][axis]),expected[axis])}
    // A view inspected after the first effect of its side shows the image it leaves.
    target=execute(t,r,r.targets.display,false,{postprocess={limited=true,effects={1,0}}})
    testing.expect_value(t,target,r.targets.post_hdr[0])
    testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
    expected={.4,.8,1.2}
    for axis in 0..<3 {testing.expectf(t,abs(f32(pixels[0][axis])-expected[axis])<.003,"Inspected axis%d got%v expected%v",axis,f32(pixels[0][axis]),expected[axis])}
    testing.expect_value(t,execute(t,r,r.targets.display,false,{postprocess={limited=true}}),r.targets.display)
    // A faded effect leaves that share of the image as it read it: half at 0.5; at 1 it does not run.
    half:=a;half.fade=.5
    renderer_set_postprocesses(r,{count=1,entries={0=half}})
    target=execute(t,r,r.targets.display,false)
    testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
    expected={.3,.6,.9}
    for axis in 0..<3 {testing.expectf(t,abs(f32(pixels[0][axis])-expected[axis])<.003,"Faded axis%d got%v expected%v",axis,f32(pixels[0][axis]),expected[axis])}
    gone:=a;gone.fade=1
    renderer_set_postprocesses(r,{count=1,entries={0=gone}})
    faded:=Pass{r=r}
    testing.expect(t,!postprocess_active(&faded,false),"an effect faded out is none to run")
    testing.expect_value(t,execute(t,r,r.targets.display,false),r.targets.display)
    renderer_set_postprocesses(r,{count=3,entries={0=b,1=after,2=a}})
    target=execute(t,r,r.targets.display,false)
    testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
    expected={.379473,.536656,.657267}
    for axis in 0..<3 {testing.expectf(t,abs(f32(pixels[0][axis])-expected[axis])<.003,"Reordered axis%d got%v expected%v",axis,f32(pixels[0][axis]),expected[axis])}
    target=execute(t,r,r.targets.ldr,true)
    testing.expect_value(t,target,r.targets.post_ldr)
    testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,ldr[:])))
    testing.expectf(t,abs(int(ldr[0][0])-26)<=1 && abs(int(ldr[0][1])-51)<=1 && abs(int(ldr[0][2])-77)<=1,"After-tonemap got%v expected26,51,77",ldr[0])
    // In a frame any number of them ends in ldr, over which the UI goes.
    camera:=Camera{position={0,0,3},forward={0,0,-1},up={0,1,0},fov_y=60,near=.05,far=100,exposure=UNIT_EXPOSURE}
    testing.expect(t,scene_given(r,nil,nil,{},{sky={.4,.4,.4},background={.4,.4,.4},use_background=true}),r.error)
    faint:=after;faint.fade=1
    base:u8
    RUNS:=[5]int{0,1,2,2,3}
    for list,i in ([]Postprocess_List{
        {},{count=1,entries={0=after}},{count=2,entries={0=after,1=after}},{count=3,entries={0=after,1=faint,2=after}},
        {count=4,entries={0=after,1=a,2=after,3=after}},
    }) {
        // a runs before the tonemap: at a tint of one it leaves the image as it is.
        list:=list
        if i==4 {list.entries[1]=grade_desc(r,GRADE_DEFAULT)}
        renderer_set_postprocesses(r,list)
        counted:=Pass{r=r}
        runs:=RUNS[i]
        testing.expect_value(t,postprocess_count(&counted,true),runs)
        testing.expect(t,renderer_frame(r,{camera=camera}),r.error)
        testing.expect_value(t,r.targets.post_ldr!=0,runs>0)
        testing.expect(t,golden_read_texture(d,r.targets.ldr,mem.slice_data_cast([]u8,ldr[:])))
        if i==0 {base=ldr[0][0];testing.expect(t,base>100)}
        testing.expectf(t,abs(int(ldr[0][0])-int(base)>>uint(runs))<=2,"%d effects over %d leave %d",runs,base,ldr[0][0])
    }
    counted:=Pass{r=r,inspection={postprocess={limited=true,effects={0,2}}}}
    testing.expect_value(t,postprocess_count(&counted,true),2)
    after.enabled=false;renderer_set_postprocesses(r,{count=1,entries={0=after}})
    testing.expect_value(t,execute(t,r,r.targets.ldr,true),r.targets.ldr)
    testing.expect_value(t,rhi.device_validation_errors(d),0)
}

// ColorGrade grades the exposed image: each channel times its tint, moved by
// its offset and raised to its contrast around middle gray, and then pulled
// from the luminance by the saturation; its defaults leave the image as it is.
@(test)
the_color_grade_tints_offsets_contrasts_and_saturates_in_that_order :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.gi_enabled=false;settings.taa=false;settings.trace_mode=.Software
    f:Fixture
    if !fixture_init(t,&f,8,8,settings,hardware_rt=false) {return}
    defer fixture_destroy(&f)
    r,d:=f.renderer,f.device
    // The passes run on the targets of the scene of the window, which its first frame makes.
    if !testing.expect(t,scene_targets(r,&r.main),r.error) {return}
    // Each row holds these colors.
    colors:=[8][3]f32{{.01,.02,.005},{.05,.04,.03},{.2,.4,.6},{.18,.18,.18},{.9,.6,.3},{.7,.75,.8},{2,1.5,1},{0,0,0}}
    hdr:[8*8][4]f16
    for i in 0..<len(hdr) {c:=colors[i%8];hdr[i]={f16(c.r),f16(c.g),f16(c.b),1}}
    made:=rhi.immediate_begin(d);testing.expect(t,view_exposure_buffers(r,made,&r.main));testing.expect(t,rhi.immediate_end(d,made))
    one:=[1]Gpu_Exposure{{exposure=1,source=abi.EXPOSURE_METERED}};testing.expect(t,rhi.buffer_upload_slice(d,r.main.exposure,0,one[:]))
    gray,vivid,split:=GRADE_DEFAULT,GRADE_DEFAULT,GRADE_DEFAULT
    gray.saturation=0
    vivid.saturation,vivid.contrast=1.5,{1.5,1,.5}
    split.tint,split.offset,split.contrast,split.saturation={1.1,1,.9},{-.03,0,.02},1.2,1.25
    cases:=[?]struct{name:string,grade:Grade}{{"defaults",GRADE_DEFAULT},{"gray",gray},{"vivid",vivid},{"split",split}}
    for c in cases {
        testing.expect(t,rhi.texture_upload(d,r.targets.display,mem.slice_data_cast([]u8,hdr[:]),8*8))
        renderer_set_postprocesses(r,{count=1,entries={0=grade_desc(r,c.grade)}})
        cmd,began:=rhi.frame_begin(d);testing.expect(t,began,rhi.device_error(d));if !began {return}
        frame:=Gpu_Frame{resolution={8,8},inv_resolution={.125,.125}}
        rhi.cmd_set_constants(cmd,SLOT_FRAME,&frame,size_of(frame))
        rhi.cmd_bind_sampler(cmd,SLOT_LINEAR_SAMPLER,r.linear_sampler);rhi.cmd_bind_sampler(cmd,SLOT_POINT_SAMPLER,r.point_sampler)
        pass:=Pass{r=r,cmd=cmd,view=&r.main,t=&r.main.targets}
        _,pass.plan=view_plan(r,0,true)
        visibility_plan(&pass)
        testing.expect(t,opaque_targets_prepare(&pass) && transient_targets(&pass),r.error)
        target:=postprocess_passes(&pass,r.targets.display,false)
        testing.expect(t,rhi.frame_end(d,cmd),rhi.device_error(d))
        pixels:[8*8][4]f16;testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
        for color,i in colors {
            input:=[3]f32{f32(hdr[i].r),f32(hdr[i].g),f32(hdr[i].b)}
            expected:=grade_reference(input,c.grade)
            if c.name=="defaults" {expected=input}
            for axis in 0..<3 {
                got:=f32(pixels[i][axis])
                testing.expectf(t,abs(got-expected[axis])<=.002+.002*abs(expected[axis]),"%s: %v axis %d got %v expected %v",c.name,color,axis,got,expected[axis])
            }
        }
    }
    testing.expect_value(t,rhi.device_validation_errors(d),0)
}

// An effect reads the image of the stack around its pixel: the Blur program
// spreads an edge between black and white and leaves what is far from it.
@(test)
postprocess_reads_the_image_around_its_pixel :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.gi_enabled=false;settings.taa=false;settings.trace_mode=.Software
    f:Fixture
    if !fixture_init(t,&f,16,8,settings,hardware_rt=false) {return}
    defer fixture_destroy(&f)
    r,d:=f.renderer,f.device
    // The passes run on the targets of the scene of the window, which its first frame makes.
    if !testing.expect(t,scene_targets(r,&r.main),r.error) {return}
    blur:=program_find(r,"Blur",.Postprocess)
    if !testing.expect(t,blur!=nil,"the Blur program is built in") {return}
    // radius at byte 0, strength at 4.
    effect:=Postprocess_Desc{program=blur.id,enabled=true};effect.params[0]={2,1,0,0}
    hdr:[16*8][4]f16
    for y in 0..<8 {for x in 0..<16 {v:=f16(1 if x>=8 else 0);hdr[y*16+x]={v,v,v,1}}}
    testing.expect(t,rhi.texture_upload(d,r.targets.display,mem.slice_data_cast([]u8,hdr[:]),16*8))
    made:=rhi.immediate_begin(d);testing.expect(t,view_exposure_buffers(r,made,&r.main));testing.expect(t,rhi.immediate_end(d,made))
    one:=[1]Gpu_Exposure{{exposure=1,source=abi.EXPOSURE_METERED}};testing.expect(t,rhi.buffer_upload_slice(d,r.main.exposure,0,one[:]))
    renderer_set_postprocesses(r,{count=1,entries={0=effect}})
    cmd,began:=rhi.frame_begin(d);testing.expect(t,began,rhi.device_error(d));if !began {return}
    frame:=Gpu_Frame{resolution={16,8},inv_resolution={1.0/16,.125}}
    rhi.cmd_set_constants(cmd,SLOT_FRAME,&frame,size_of(frame))
    rhi.cmd_bind_sampler(cmd,SLOT_LINEAR_SAMPLER,r.linear_sampler);rhi.cmd_bind_sampler(cmd,SLOT_POINT_SAMPLER,r.point_sampler)
    pass:=Pass{r=r,cmd=cmd,view=&r.main,t=&r.main.targets}
    _,pass.plan=view_plan(r,0,true)
    visibility_plan(&pass)
    testing.expect(t,opaque_targets_prepare(&pass) && transient_targets(&pass),r.error)
    target:=postprocess_passes(&pass,r.targets.display,false)
    testing.expect(t,rhi.frame_end(d,cmd),rhi.device_error(d))
    pixels:[16*8][4]f16;testing.expect(t,golden_read_texture(d,target,mem.slice_data_cast([]u8,pixels[:])))
    at :: proc(pixels:[16*8][4]f16,x:int) -> f32 {return f32(pixels[4*16+x][0])}
    testing.expectf(t,at(pixels,0)<.01 && at(pixels,15)>.99,"far from the edge the image stays: %v and %v",at(pixels,0),at(pixels,15))
    testing.expectf(t,at(pixels,7)>.05 && at(pixels,7)<.5,"black beside the edge takes some white: %v",at(pixels,7))
    testing.expectf(t,at(pixels,8)>.5 && at(pixels,8)<.95,"white beside the edge takes some black: %v",at(pixels,8))
    testing.expect_value(t,rhi.device_validation_errors(d),0)
}
