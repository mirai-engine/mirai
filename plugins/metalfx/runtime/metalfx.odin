package metalfx

import "core:log"
import "core:os"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"

// MetalFX reconstructs each window view from its own color, depth, motion and coverage.
// MIRAI_METALFX=0 disables the offer for comparisons on one machine.
METALFX_NAME :: "metalfx"
METALFX_LABEL :: "MetalFX"

@(storage,life="host")
Metalfx_Runtime :: struct {
    checked,supported:bool,
    device:rawptr, // MTLDevice
    views:[render.VIEW_CAPACITY]Metalfx_View,
}

// The scaler retains the history internally, even when every input texture is shared.
Metalfx_View :: struct {
    scaler:Metalfx_Scaler,
    retired:[render.MAX_FRAMES_IN_FLIGHT]struct {handle:rawptr,release_frame:u64},
    next_frame:u64, // after the last attempt, including one that failed
    encoded:bool,
    light_scale:f32, // render units per nit of the image retained by the scaler
}

Metalfx_Scaler :: struct {
    handle:rawptr,       // MTLFXTemporalScaler
    input,output:[2]u32, // texture sizes
    content_min:f32,     // least share of each input dimension requested
    least,most:f32,      // supported output / content ratios for this scaler
    reactive:bool,
}

@(step="render",loops="game editor",after="render_sync")
metalfx_render :: proc(state:^Metalfx_Runtime,graphics:render.Graphics_Settings,app:^host.App) {
    if app.renderer==nil {return}
    if !state.checked {
        state.checked=true
        state.device=render.renderer_native_device(app.renderer)
        state.supported=!metalfx_switched_off() && metalfx_supported(state.device)
    }
    if !state.supported {return}
    metalfx_collect(state,render.renderer_frame_number(app.renderer))
    render.antialiasing_offer(app.renderer,METALFX_NAME,METALFX_LABEL)
    technique:=graphics.antialiasing
    if base.text_get(technique[:])!=METALFX_NAME {return}
    passes:=[?]render.Render_Pass_Desc{metalfx_pass(state)}
    render.resolve(app.renderer,{passes=passes[:]})
}

// Collection runs before frame_begin waits for the reuse of its slot. Leave a
// complete ring after the last use, even when the view or the technique goes away.
@(private)
metalfx_collect :: proc(state:^Metalfx_Runtime,frame:u64) {
    for &view in state.views {
        for &old in view.retired {
            if old.handle!=nil && frame>=old.release_frame {
                metalfx_native_release(old.handle)
                old={}
            }
        }
        if view.next_frame!=0 && frame>=view.next_frame+render.MAX_FRAMES_IN_FLIGHT {
            if view.scaler.handle!=nil {metalfx_native_release(view.scaler.handle)}
            view={}
        }
    }
}

@(step="release")
metalfx_release :: proc(state:^Metalfx_Runtime) {
    if state==nil {return}
    for view in state.views {
        if view.scaler.handle!=nil {metalfx_native_release(view.scaler.handle)}
        for old in view.retired {if old.handle!=nil {metalfx_native_release(old.handle)}}
    }
    state^={}
}

metalfx_pass :: proc(state:^Metalfx_Runtime) -> render.Render_Pass_Desc {
    @(static,rodata) uses:=[?]render.Render_Use{
        {.Display,.Read,false},{.Depth,.Read,false},{.Motion,.Read,false},
        {.Reactive,.Read,false},{.Taa,.Write,false},
    }
    return {stage=.Custom,name="metalfx temporal",uses=uses[:],record=metalfx_record,user=state}
}

Metalfx_Frame :: struct {
    input,content,output:[2]u32, // allocated input, drawn region, resolved image
    content_min:f32,
    motion_scale:[2]f32, // previous minus current UV to pixels of the drawn region
    jitter:[2]f32,       // projection offset in pixels, x right and y down
    reset:bool,
}

metalfx_frame :: proc(s:^render.Pass,view:^Metalfx_View) -> Metalfx_Frame {
    content:=[2]u32{s.width,s.height}
    return {
        input={max(s.target_width,s.width),max(s.target_height,s.height)},
        content=content,output={s.output_width,s.output_height},
        content_min=s.target_scale_min if s.target_scale_min>0 else 1,
        motion_scale={f32(content.x),f32(content.y)},
        jitter={s.jitter.x,s.jitter.y},
        reset=!s.history || !view.encoded || view.next_frame!=s.frame || view.light_scale!=s.light_scale,
    }
}

metalfx_fits :: proc "contextless" (scaler:Metalfx_Scaler,frame:Metalfx_Frame) -> bool {
    return scaler.handle!=nil && scaler.input==frame.input && scaler.output==frame.output &&
        scaler.content_min<=frame.content_min
}

// Intersect the requested range with the device's range. A dynamic view may
// draw content outside this intersection, which must never reach the encoder.
metalfx_content_scales :: proc "contextless" (frame:Metalfx_Frame,supported_min,supported_max:f32) -> (least,most:f32,ok:bool) {
    if frame.input.x==0 || frame.input.y==0 || !(frame.content_min>0 && frame.content_min<=1) {return}
    least=min(f32(frame.output.x)/f32(frame.input.x),f32(frame.output.y)/f32(frame.input.y))
    if least<1 {return}
    // Width and height round independently to whole pixels.
    x:=max(u32(f32(frame.input.x)*frame.content_min+0.5),1)
    y:=max(u32(f32(frame.input.y)*frame.content_min+0.5),1)
    most=max(f32(frame.output.x)/f32(x),f32(frame.output.y)/f32(y))
    if supported_min>0 {least=max(least,supported_min)}
    if supported_max>0 {most=min(most,supported_max)}
    return least,most,least<=most
}

@(private)
metalfx_accepts :: proc "contextless" (scaler:Metalfx_Scaler,frame:Metalfx_Frame) -> bool {
    for size,i in frame.content {
        if size==0 || size>scaler.input[i] {return false}
        scale:=f32(scaler.output[i])/f32(size)
        if !(scale>=scaler.least && scale<=scaler.most) {return false}
    }
    return true
}

@(private)
metalfx_record :: proc(s:^render.Pass,user:rawptr) {
    state:=cast(^Metalfx_Runtime)user
    if s.view_index<0 || s.view_index>=len(state.views) {return}
    view:=&state.views[s.view_index]
    if view.next_frame>s.frame {return}
    frame:=metalfx_frame(s,view)
    consecutive:=view.next_frame==s.frame
    view.next_frame,view.encoded=s.frame+1,false
    if !metalfx_fits(view.scaler,frame) {
        old:=view.scaler
        if old.handle!=nil {
            view.retired[s.frame%render.MAX_FRAMES_IN_FLIGHT]={old.handle,s.frame+render.MAX_FRAMES_IN_FLIGHT}
        } else if consecutive && old.input==frame.input && old.output==frame.output && old.content_min==frame.content_min {
            // The same descriptor failed. Retry on resize or when the view returns.
            return
        }
        made,problem:=metalfx_scaler_make(state.device,frame)
        if made.handle==nil {
            view.scaler={input=frame.input,output=frame.output,content_min=frame.content_min}
            log.warnf("metalfx view %d: %s",s.view_index,problem)
            return
        }
        view.scaler=made
        frame.reset=true
    }
    if !metalfx_accepts(view.scaler,frame) {return}
    color:=render.pass_native_texture(s,.Display)
    depth:=render.pass_native_texture(s,.Depth)
    motion:=render.pass_native_texture(s,.Motion)
    reactive:=render.pass_native_texture(s,.Reactive) if view.scaler.reactive else nil
    output:=render.pass_native_texture(s,.Taa)
    if color==nil || depth==nil || motion==nil || output==nil || (view.scaler.reactive && reactive==nil) {return}
    command:=render.pass_native(s)
    if command==nil {return}
    metalfx_encode(view.scaler,frame,command,{color,depth,motion,reactive,output})
    view.encoded,view.light_scale=true,s.light_scale
    render.pass_resolved(s)
}

Metalfx_Textures :: struct {color,depth,motion,reactive,output:rawptr}

@(private)
metalfx_switched_off :: proc() -> bool {return os.get_env("MIRAI_METALFX",context.temp_allocator)=="0"}
