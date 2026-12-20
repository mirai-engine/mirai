package render

import "core:fmt"
import "mirai:core"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"

// How the project is drawn: the quality of the renderer, the memory it takes
// and the pacing of the frames, a setting of the machine. The game draws with
// it and the editor too, whose Graphics popup changes it. Its default depends on the GPU
// (graphics_settings_for_device). A device that renders on the CPU keeps its
// reduced budgets and takes only the pacing.

RESOLUTION_NATIVE :: gpu.RESOLUTION_NATIVE

Indirect_Light :: enum u8 {
    Off,
    Probes, // the probe volume, darkened where surfaces meet as Contact_Occlusion says
}
Light_Probes :: enum u8 {Low,Medium,High,Ultra}
// How the light of the probe volume is darkened where surfaces meet
// (gpu.Settings.contact_occlusion and detail_rays).
Contact_Occlusion :: enum u8 {
    Off,       // each pixel takes the light of the volume as it is, with no pass of its own
    Screen,    // by the depth of the view (contact.comp), at a cost that does not grow with the scene
    Raytraced, // and by short traced rays, which see what the view does not show; the sun through what lets light through traces rays too, which take the color of what it crosses
}
// The light under a surface with a subsurface, spread across the view
// (gpu.Settings.subsurface and subsurface_coarse).
Subsurface :: enum u8 {
    Off,  // no pass of it runs: the surface is lit as its base
    Low,  // half the taps over the same width
    High,
}
// What traces the rays of the probes, the shadows and the glass
// (gpu.Settings.trace_mode), with the same image (SSIM 0.999 in the gallery
// of the demo). No preset changes it. On an RTX 3070 at 1280x720, Medium,
// the direct light of a frame takes 0.27 ms by hardware against 0.39 by
// software, which holds none of the native structures (0 MB against 64) for
// 9 MB more of trees in the pools of the geometry, and runs where the device
// or its driver refuses them.
Ray_Tracing :: enum u8 {
    Auto,     // hardware where the device traces rays, software elsewhere
    Software, // the tracer of the shaders over the trees of the renderer, on Vulkan alone: Metal traces by hardware whatever this says
    Hardware, // the ray queries of the device over its native structures; software on a device without them
}
// The shadows of the sun and of the local lights. Off: none casts one, with
// no map of the atlas and no shadow ray. Each step after reaches farther from
// the eye with those of the sun (GRAPHICS_SUN_DISTANCE).
Shadows :: enum u8 {Off,Low,Medium,High,Ultra}
// The largest side of a texture: GRAPHICS_TEXTURE_SIZES.
Textures :: enum u8 {Low,Medium,High,Ultra}
// How far meshes keep their detail (GRAPHICS_GEOMETRY_DETAIL) and the wind moves foliage (GRAPHICS_WIND_DISTANCE).
Detail :: enum u8 {Low,Medium,High,Ultra}
// How much of the scattered detail of a scene a plugin draws, and how far
// (foliage: FOLIAGE_DETAIL). Off: none of what only dresses the ground, such
// as the layers scattered on the GPU and the filler, at no cost of its own;
// what collides or stands tall is drawn as at Low.
Foliage_Quality :: enum u8 {Off,Low,Medium,High,Ultra}

@(storage,shared,life="machine")
Graphics_Settings :: struct {
    resolution:u32 `mirai:"min=0,max=16384,section=Resolution,graphics=Resolution,choices=Auto:0|Native:16384|720|900|1080|1440|2160"`, // the lines the views of the window draw the scene at together, never above one pixel per point (gpu.Settings.resolution); 0, Auto: the step of gpu.RESOLUTION_STEPS below those they span; gpu.RESOLUTION_NATIVE: those they span. The image is shown at the size of the views: graphics_views. No preset changes it
    antialiasing:[gpu.ANTIALIASING_NAME_BYTES]u8 `mirai:"text,graphics=Antialiasing"`, // the technique that resolves the image and takes it from the size it is drawn at to the size it is shown at, with none of its own: "off" (stretched), "taa" or one a plugin offers (antialiasing_offer); one no plugin resolves is the TAA
    indirect_light:Indirect_Light `mirai:"section=Lighting,graphics=Indirect light"`,
    light_probes:Light_Probes `mirai:"graphics=Light probes"`,
    contact_occlusion:Contact_Occlusion `mirai:"graphics=Contact occlusion"`,
    ray_tracing:Ray_Tracing `mirai:"graphics=Ray tracing"`,
    light_samples:u32 `mirai:"min=1,max=31,graphics=Light samples,choices=7|15|31"`, // samples of the direct light of a pixel, spread over its lights by what each gives it (GRAPHICS_LIGHT_SAMPLES_MAX)
    light_half_resolution:bool `mirai:"graphics=Light resolution,choices=Full|Half"`, // the samples of the direct light are taken at one pixel of each 2x2, and the others take theirs by their surfaces
    glass_layers:u32 `mirai:"min=1,max=2,graphics=Glass layers,choices=1|2"`,
    subsurface:Subsurface `mirai:"graphics=Subsurface"`,
    shadows:Shadows `mirai:"section=Shadows,graphics=Shadows"`,
    contact_shadows:bool `mirai:"graphics=Contact shadows"`, // the sun is darkened by a short march over the depth of the view toward it, which grounds what the maps and the rays do not hold, such as grass scattered on the GPU (gpu.Settings.contact_shadows)
    textures:Textures `mirai:"section=Detail,graphics=Textures,choices=1K|2K|4K|8K"`,
    detail:Detail `mirai:"graphics=Detail"`,
    foliage:Foliage_Quality `mirai:"graphics=Foliage"`,
    wind:bool `mirai:"graphics=Wind"`, // the wind moves foliage, as far from the eye as the detail reaches (GRAPHICS_WIND_DISTANCE); off, it stands still and its shadows stay drawn
    frame_limit:u32 `mirai:"section=Frames,graphics=Frame limit,choices=30|60|120|144|240|Off:0"`, // frames per second; 0: none
    vsync:bool `mirai:"graphics=VSync"`,
    frame_generation:bool `mirai:"graphics=Frame generation"`, // a technique that generates frames (FSR 3.1) shows one between each two, with the memory of its passes and half a frame more of latency; frame_limit and vsync count the frames shown
    show_fps:bool `mirai:"graphics=Show FPS"`, // the frames per second in the editor and the game
    texture_memory:u32 `mirai:"min=0,max=65536,unit=MB,section=Memory,advanced"`, // GPU memory of textures, past which they load without their largest levels; 0: a share of the device's past a reserve (graphics_texture_pool_megabytes)
    geometry_memory:u32 `mirai:"min=0,max=4096,unit=MB,advanced"`, // GPU memory of the levels of the meshes out of their roots, past which the finest of those far away go; 0: a share of the device's (gpu.geometry_memory)
}

// Without a device: the High preset. The views draw a step of lines below
// those they span (Auto), on any display, and the TAA takes them to it.
GRAPHICS_SETTINGS_DEFAULT :: Graphics_Settings{
    antialiasing={0='t',1='a',2='a'},indirect_light=.Probes,light_probes=.High,contact_occlusion=.Screen,
    light_samples=15,light_half_resolution=true,glass_layers=1,subsurface=.High,shadows=.High,contact_shadows=true,
    textures=.High,detail=.High,foliage=.High,wind=true,frame_limit=60,vsync=true,frame_generation=true,show_fps=true,
}

// The presets, in their order, and Custom: none. No setting stores one: a
// preset is the values graphics_preset_apply writes, and the one the fields
// are at is graphics_quality_of.
Graphics_Quality :: enum u8 {Low,Medium,High,Ultra,Custom}
// Of each preset only the fields of the quality count: graphics_preset_apply.
// The technique of antialiasing and the resolution are not of them: a preset
// leaves them where they are.
GRAPHICS_PRESETS :: #partial [Graphics_Quality]Graphics_Settings{
    .Low   ={indirect_light=.Probes,light_probes=.Low,contact_occlusion=.Screen,light_samples=7,light_half_resolution=true,glass_layers=1,subsurface=.Low,shadows=.Low,textures=.Low,detail=.Low,foliage=.Low},
    .Medium={indirect_light=.Probes,light_probes=.Medium,contact_occlusion=.Screen,light_samples=15,light_half_resolution=true,glass_layers=1,subsurface=.High,shadows=.Medium,contact_shadows=true,textures=.Medium,detail=.Medium,foliage=.Medium},
    .High  ={indirect_light=.Probes,light_probes=.High,contact_occlusion=.Screen,light_samples=15,light_half_resolution=true,glass_layers=1,subsurface=.High,shadows=.High,contact_shadows=true,textures=.High,detail=.High,foliage=.High,frame_generation=true},
    .Ultra ={indirect_light=.Probes,light_probes=.Ultra,contact_occlusion=.Raytraced,light_samples=31,glass_layers=2,subsurface=.High,shadows=.Ultra,contact_shadows=true,textures=.Ultra,detail=.Ultra,foliage=.Ultra,frame_generation=true},
}

// The frames per second of its own a game needs under generated ones (AMD's
// minimum for FSR 3): fewer judder and lag behind the input.
FRAME_GENERATION_BASE_MIN :: f32(60)

// The frames a second the window shows at most, 0 for no cap, and whether
// what caps them is VSync on the refresh of the display, not the frame limit.
@(private)
graphics_frames_shown :: proc(graphics:Graphics_Settings,app:^host.App) -> (shown:f32,by_vsync:bool) {
    if !app.paced || app.platform==nil {return 0,false}
    shown=f32(graphics.frame_limit)
    if refresh:=platform.window_refresh_rate(app.platform);graphics.vsync && refresh>0 && (shown==0 || refresh<shown) {return refresh,true}
    return shown,false
}

// Whether a technique that generates frames should: the settings ask for it
// and the frames shown are not capped (by VSync on the refresh of the display,
// or by the frame limit) below twice FRAME_GENERATION_BASE_MIN, which would
// leave the game fewer of its own.
graphics_generates :: proc(graphics:Graphics_Settings,app:^host.App) -> bool {
    if !graphics.frame_generation {return false}
    shown,_:=graphics_frames_shown(graphics,app)
    return shown==0 || shown>=2*FRAME_GENERATION_BASE_MIN-0.5
}

// What names a preset (a control, a layer of the settings, the code of a
// game): gives the fields of the quality its values; the others stay. Custom is none and changes nothing.
graphics_preset_apply :: proc(g:^Graphics_Settings,preset:Graphics_Quality) {
    if preset>=.Custom {return}
    presets:=GRAPHICS_PRESETS
    p:=presets[preset]
    g.indirect_light,g.light_probes,g.contact_occlusion=p.indirect_light,p.light_probes,p.contact_occlusion
    g.light_samples,g.glass_layers=p.light_samples,p.glass_layers
    g.light_half_resolution,g.subsurface=p.light_half_resolution,p.subsurface
    g.shadows,g.contact_shadows=p.shadows,p.contact_shadows
    g.textures,g.detail,g.foliage=p.textures,p.detail,p.foliage
    g.frame_generation=p.frame_generation
}

// The preset the fields of g are at, or Custom: what a control shows, computed
// when it is read.
graphics_quality_of :: proc(g:Graphics_Settings) -> Graphics_Quality {
    for preset in Graphics_Quality {
        at:=g
        graphics_preset_apply(&at,preset)
        if preset!=.Custom && at==g {return preset}
    }
    return .Custom
}

// A selector can write quality directly. Its value follows manual changes to the
// graphics fields too. Only the settings themselves are saved.
@(storage)
Graphics_Preset :: struct {
    quality:Graphics_Quality,
    shown:Graphics_Quality `mirai:"hidden"`,
    previous:Graphics_Settings `mirai:"hidden"`,
    ready:bool `mirai:"hidden"`,
}

@(step="frame")
graphics_preset_sync :: proc(preset:^Graphics_Preset,settings:^Graphics_Settings) {
    if preset.ready && preset.quality==preset.shown && preset.previous==settings^ {return}
    if preset.ready && preset.quality!=preset.shown {
        graphics_preset_apply(settings,preset.quality)
    }
    preset.quality=graphics_quality_of(settings^)
    preset.shown,preset.previous,preset.ready=preset.quality,settings^,true
}

// The default on a device: Medium on a GPU without hardware ray tracing or an
// integrated one, High on the others.
graphics_settings_for_device :: proc(device:rhi.Device_Info) -> Graphics_Settings {
    g:=GRAPHICS_SETTINGS_DEFAULT
    if !device.features.ray_query || device.type==.Integrated {graphics_preset_apply(&g,.Medium)}
    return g
}

GRAPHICS_PROBES :: [Light_Probes][2]u32{.Low={128,64},.Medium={256,96},.High={256,128},.Ultra={512,256}} // probes traced per frame, rays of each
// The probes of a cascade along x and z by the light probes: the finest
// cascade reaches farther from the eye with more of them (render.Settings.probe_grid).
GRAPHICS_PROBE_GRIDS :: [Light_Probes]u32{.Low=gpu.DEFAULT_SETTINGS.probe_grid,.Medium=gpu.DEFAULT_SETTINGS.probe_grid,.High=24,.Ultra=32}
// The most samples of the direct light of a pixel: past it the image of a thousand lights does not change.
GRAPHICS_LIGHT_SAMPLES_MAX :: 31
GRAPHICS_TEXTURE_SIZES :: [Textures]u32{.Low=1024,.Medium=2048,.High=4096,.Ultra=8192}
// Metres of error a level of a mesh may have for each metre between the eye and
// it (gpu.Settings.geometry_detail): the same in every view, wherever it looks.
GRAPHICS_GEOMETRY_DETAIL :: [Detail]f32{.Low=0.017,.Medium=0.012,.High=0.008,.Ultra=0.004}
// Metres from the eye the wind moves foliage within, by the detail: past
// them a plant is too few pixels for its sway to read.
GRAPHICS_WIND_DISTANCE :: [Detail]f32{.Low=30,.Medium=60,.High=120,.Ultra=250}
// Metres from the eye the sun casts shadows within, by the shadows, each the
// half width of a level (render.SHADOW_SUN_FIRST times a power of two): all
// they hold is drawn again every frame, but a batch draws no farther than its
// cull distance, so past a few hundred metres a level holds few casters. Off
// draws no level: it keeps the distance of Low.
GRAPHICS_SUN_DISTANCE :: [Shadows]f32{.Off=128,.Low=128,.Medium=512,.High=1024,.Ultra=2048}
// Of the memory of the device past GRAPHICS_TEXTURE_POOL_RESERVE, what textures
// take; the rest is for the targets, the scene and its structures.
GRAPHICS_TEXTURE_POOL_SHARE :: 0.4
GRAPHICS_TEXTURE_POOL_MIN :: u32(256)
// Megabytes of the device the pool never counts, at most half of it: the
// desktop and other programs hold 1.5 GB or so of a GPU that shows the screen,
// and the targets, geometry and ray structures of the frame need theirs, which
// a pool sized on the whole device (3.2 GB of 8 GB) pushed into system memory.
GRAPHICS_TEXTURE_POOL_RESERVE :: u64(2560)

// The megabytes of the texture pool on a device of that many bytes.
graphics_texture_pool_megabytes :: proc(memory:u64) -> u32 {
    megabytes:=memory>>20
    free:=megabytes-min(GRAPHICS_TEXTURE_POOL_RESERVE,megabytes/2)
    return max(u32(f64(free)*GRAPHICS_TEXTURE_POOL_SHARE),GRAPHICS_TEXTURE_POOL_MIN)
}

// The settings of the renderer that quality stands for on a device, over the others it has.
graphics_render_settings :: proc(settings:gpu.Settings,quality:Graphics_Settings,device:rhi.Device_Info) -> gpu.Settings {
    s:=settings
    probes,grids,sizes,details,winds,suns:=GRAPHICS_PROBES,GRAPHICS_PROBE_GRIDS,GRAPHICS_TEXTURE_SIZES,GRAPHICS_GEOMETRY_DETAIL,GRAPHICS_WIND_DISTANCE,GRAPHICS_SUN_DISTANCE
    s.resolution=quality.resolution
    // A plugin that resolves the technique replaces the Resolve stage, where the TAA runs, in its pipeline.
    technique:=quality.antialiasing
    s.taa=base.text_get(technique[:])!=gpu.ANTIALIASING_OFF
    s.gi_enabled=quality.indirect_light!=.Off
    s.probe_budget,s.probe_rays=probes[quality.light_probes][0],probes[quality.light_probes][1]
    s.probe_grid=grids[quality.light_probes]
    s.contact_occlusion=quality.contact_occlusion!=.Off
    s.detail_rays=quality.contact_occlusion==.Raytraced
    traces:=[Ray_Tracing]gpu.Trace_Mode{.Auto=.Auto,.Software=.Software if gpu.SOFTWARE_TRACER else .Auto,.Hardware=.Hardware}
    s.trace_mode=traces[quality.ray_tracing] if quality.ray_tracing<=max(Ray_Tracing) else .Auto
    s.sun_shadows,s.local_shadows=quality.shadows!=.Off,quality.shadows!=.Off
    s.sun_distance=suns[quality.shadows]
    s.contact_shadows=quality.contact_shadows
    s.subsurface,s.subsurface_coarse=quality.subsurface!=.Off,quality.subsurface==.Low
    s.direct_samples=clamp(quality.light_samples,1,GRAPHICS_LIGHT_SAMPLES_MAX)
    s.direct_half_resolution=quality.light_half_resolution
    s.glass_layers=clamp(quality.glass_layers,1,gpu.GLASS_LAYERS_MAX)
    s.texture_max_size=sizes[quality.textures]
    s.geometry_detail=details[quality.detail]
    s.wind_distance=winds[quality.detail] if quality.wind else 0
    switch {
    case quality.texture_memory>0: s.texture_pool_megabytes=quality.texture_memory
    case device.memory>0:          s.texture_pool_megabytes=graphics_texture_pool_megabytes(device.memory)
    case:                          s.texture_pool_megabytes=gpu.DEFAULT_SETTINGS.texture_pool_megabytes
    }
    s.geometry_memory=u64(quality.geometry_memory)<<20
    return s
}

// What the views of the window draw the scene at and are shown at, in device
// pixels, and what takes the image from the one size to the other: of the
// settings the renderer runs with, which on a device that renders on the CPU
// are its own. Computed when read.
Graphics_Views :: struct {
    rendered,shown:[2]u32, // width and height; shown: what the views span together
    scaler:string,         // the label of the technique that resolves the image (graphics_scaler); "" when antialiasing is off and the image is stretched
}

// What graphics, the settings of the world, give with the renderer; none without one.
graphics_views :: proc(graphics:Graphics_Settings,renderer:^Renderer) -> Graphics_Views {
    if renderer==nil {return {}}
    rendered,shown:=gpu.renderer_window_views(renderer)
    technique:=graphics.antialiasing
    named:=base.text_get(technique[:]) if renderer.settings.taa else ANTIALIASING_OFF
    return {rendered=rendered,shown=shown,scaler=graphics_scaler(named,antialiasing_offered(renderer))}
}

// The label of the technique named, among those offered, that resolves the
// image: "TAA" for one none offers, which draws then, and "" for off.
graphics_scaler :: proc(technique:string,offered:[]Antialiasing_Desc) -> string {
    if technique==ANTIALIASING_OFF {return ""}
    for &d in offered {
        if base.text_get(d.name[:])==technique {return base.text_get(d.label[:])}
    }
    return "TAA"
}

// What runs against what the settings ask for, and why where they differ: the
// one place the Graphics popup and graphics.status read it from. Computed
// when read; a note says what runs and its cause, "" where that is what the
// settings ask for, and lasts as the temporary allocator does.
Graphics_Effective :: struct {
    generated:bool,     // the last frame showed a generated image before its own
    hardware_rays:bool, // rays are traced by hardware; by software otherwise
    antialiasing_note,frame_generation_note,ray_tracing_note:string,
}

// What graphics, the settings of the world, give in app; none without a renderer.
graphics_effective :: proc(graphics:Graphics_Settings,app:^host.App) -> Graphics_Effective {
    r:=app.renderer
    if r==nil {return {}}
    e:=Graphics_Effective{generated=gpu.renderer_stats(r).generated,hardware_rays=gpu.hardware_ray_tracing_active(r)}
    technique:=graphics.antialiasing
    named:=base.text_get(technique[:])
    offered:=false
    for &d in antialiasing_offered(r) {offered||=base.text_get(d.name[:])==named}
    if !offered && named!="" && named!=ANTIALIASING_OFF && named!=ANTIALIASING_TAA {e.antialiasing_note=fmt.tprintf("TAA: no active plugin offers %s",named)}
    needed:=2*FRAME_GENERATION_BASE_MIN
    shown,by_vsync:=graphics_frames_shown(graphics,app)
    switch {
    case !graphics.frame_generation || e.generated:
    case shown!=0 && shown<needed-0.5 && by_vsync:
        e.frame_generation_note=fmt.tprintf("Off: VSync at %.0f Hz is under the %.0f frames it needs",shown,needed)
    case shown!=0 && shown<needed-0.5:
        e.frame_generation_note=fmt.tprintf("Off: the frame limit of %.0f is under the %.0f it needs",shown,needed)
    case !offered:
        e.frame_generation_note="Off: the antialiasing generates no frames"
    case:
        e.frame_generation_note="Off: no window shows generated frames"
    }
    switch {
    case graphics.ray_tracing==.Software:
        if e.hardware_rays {
            when !gpu.SOFTWARE_TRACER {
                e.ray_tracing_note="Hardware: Metal traces rays by hardware alone"
            } else {
                e.ray_tracing_note=fmt.tprintf("Hardware: %s",r.error) if r.error!="" else "Hardware: software tracer unavailable"
            }
        }
    case e.hardware_rays:
    case r.hardware_rt_note!="":
        e.ray_tracing_note=fmt.tprintf("Software: %s",r.hardware_rt_note)
    case:
        e.ray_tracing_note="Software: the device has no ray queries"
    }
    return e
}

// Brings the renderer and the pacing to the graphics settings of the world when they change.
@(step="render",loops="game editor",before="render_sync")
graphics_apply :: proc(settings:core.Ref(Graphics_Settings),sync:^Render_Sync,app:^host.App) {
    graphics:=settings.ptr^
    if sync.graphics_applied && sync.graphics==graphics && sync.paced==app.paced {return}
    r:=app.renderer
    if r!=nil && rhi.device_info(r.device).type!=.CPU {
        before:=r.settings
        gpu.renderer_apply_settings(r,graphics_render_settings(r.settings,graphics,rhi.device_info(r.device)^))
        // Loaded textures keep the levels they were loaded with until they are loaded again.
        if app.assets!=nil && (r.settings.texture_max_size!=before.texture_max_size || r.settings.texture_pool_megabytes!=before.texture_pool_megabytes) {host.assets_textures_reload(app.assets,before)}
    }
    if app.paced {
        pacing:=platform.Frame_Pacing{limit=graphics.frame_limit,vsync=graphics.vsync}
        if app.device!=nil && pacing.vsync!=platform.pacing(app.platform).vsync {rhi.swapchain_set_vsync(app.device,pacing.vsync)}
        platform.set_pacing(app.platform,pacing)
    }
    sync.graphics,sync.paced=graphics,app.paced
    sync.graphics_applied=true
}
