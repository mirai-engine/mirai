package render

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

// The largest side of a texture: GRAPHICS_TEXTURE_SIZES.
Textures :: enum u8 {Low,Medium,High,Ultra}
// The samples of a texture along the longer axis of a footprint: GRAPHICS_FILTER_SAMPLES.
Texture_Filter :: enum u8 {Low,Medium,High}
// How much of a part of the light a machine draws: the same algorithm with
// more of it, what each stands for in the tables of this file and, of the fog,
// in its plugin.
Graphics_Level :: enum u8 {Off,Low,Medium,High,Ultra}
Graphics_Step :: enum u8 {Off,Low,Medium,High}

@(storage,shared,setting="machine")
Graphics_Settings :: struct {
    resolution:u32 `mirai:"min=0,max=16384,section=Resolution,graphics=Resolution,choices=Native:0|720|900|1080|1440|2160"`, // the lines the views of the window draw the scene at together, never above one pixel per point (gpu.Settings.resolution); 0, Native: those they span. The image is shown at the size of the views: graphics_views. No preset changes it
    antialiasing:[gpu.ANTIALIASING_NAME_BYTES]u8 `mirai:"text,graphics=Antialiasing"`, // the technique that resolves the image and takes it from the size it is drawn at to the size it is shown at, with none of its own: "off" (stretched), "taa" or one a plugin offers (antialiasing_offer); one no plugin resolves is the TAA
    geometry_detail:f32 `mirai:"min=0.5,max=8,unit=px,section=Detail,graphics=Geometry detail,choices=0.5|1|2|3|4|6|8"`, // pixels of error a mesh may show before it takes a simpler level: under one, most triangles cover the centre of none
    object_size:f32 `mirai:"min=0.5,max=8,unit=px,graphics=Small objects,choices=0.5|1|1.5|2|3|4|8"`, // pixels across below which an object is gone
    scatter_distance:f32 `mirai:"min=0.25,max=2,graphics=Scattered detail distance,choices=0.25|0.5|0.75|1|1.5|2"`, // of the distance each layer of scattered detail (foliage) asks for
    scatter_density:f32 `mirai:"min=0.2,max=1,graphics=Scattered detail density,choices=0.2|0.4|0.6|0.8|1"`, // the share of it that only fills
    wind_distance:f32 `mirai:"min=0,max=250,unit=m,graphics=Wind,choices=Off:0|30|60|120|250"`, // metres from the eye within which the wind moves foliage; 0: it stands still
    textures:Textures `mirai:"graphics=Textures,choices=1K|2K|4K|8K"`,
    texture_filter:Texture_Filter `mirai:"graphics=Texture filtering"`,
    sun_shadows:Graphics_Level `mirai:"section=Shadows,graphics=Sun shadows"`, // Off: the sun lights everything that faces it
    sun_shadow_distance:f32 `mirai:"min=256,max=4096,unit=m,graphics=Sun shadow distance,choices=256|512|1024|2048|4096"`,
    sun_soft:bool `mirai:"graphics=Soft shadows"`, // softer the farther from what casts them
    contact_shadows:bool `mirai:"graphics=Contact shadows"`, // of what is too thin or too near for the maps of the sun
    colored_shadows:bool `mirai:"graphics=Colored glass shadows"`,
    light_shadows:Graphics_Level `mirai:"graphics=Shadows of lights"`,
    ambient:Graphics_Step `mirai:"section=Ambient and reflections,graphics=Ambient occlusion"`,
    sky_openness:Graphics_Step `mirai:"graphics=Sky openness"`, // what roofs, crowns and walls about the eye hide of the sky
    bounce:bool `mirai:"graphics=Bounced light"`, // the light that comes back from the ground and from what surrounds the eye
    reflections:Graphics_Level `mirai:"graphics=Reflections"`, // Off: of the sky; Low: of what surrounds the eye too; then of the image, in more steps
    fog:Graphics_Level `mirai:"section=Effects,graphics=Volumetric fog"`,
    refraction:bool `mirai:"graphics=Glass refraction"`,
    subsurface:bool `mirai:"graphics=Skin"`,
    frame_limit:u32 `mirai:"section=Frames,graphics=Frame limit,choices=30|60|120|144|240|Off:0"`, // frames per second; 0: none
    vsync:bool `mirai:"graphics=VSync"`,
    frame_generation:bool `mirai:"graphics=Frame generation"`, // a technique that generates frames (FSR 3.1) shows one between each two, with the memory of its passes and half a frame more of latency; frame_limit and vsync count the frames shown
    show_fps:bool `mirai:"graphics=Show FPS"`, // the frames per second in the editor and the game
    texture_memory:u32 `mirai:"min=0,max=65536,unit=MB,section=Memory,advanced"`, // GPU memory of textures, past which they load without their largest levels; 0: a share of the device's (GRAPHICS_TEXTURE_POOL_SHARE)
    geometry_memory:u32 `mirai:"min=0,max=16384,unit=MB,advanced"`, // GPU memory of the levels of the meshes, past which the finest of those far away go; 0: a share of the device's (gpu.geometry_memory)
}

// Without a device: the High preset. The views draw 1080 lines, so a
// larger display costs what a 1080 one does, and the TAA takes them to it.
GRAPHICS_SETTINGS_DEFAULT :: Graphics_Settings{
    resolution=1080,antialiasing={0='t',1='a',2='a'},geometry_detail=2,object_size=1.5,scatter_distance=1,scatter_density=1,wind_distance=120,textures=.High,texture_filter=.Medium,
    sun_shadows=.High,sun_shadow_distance=2048,sun_soft=true,contact_shadows=true,colored_shadows=true,light_shadows=.High,
    ambient=.Medium,sky_openness=.Medium,bounce=true,reflections=.High,fog=.High,refraction=true,subsurface=true,
    frame_limit=60,vsync=true,frame_generation=true,show_fps=true,
}

// The presets, in their order, and Custom: none. No setting stores one: a
// preset is the values graphics_preset_apply writes, and the one the fields
// are at is graphics_quality_of.
Graphics_Quality :: enum u8 {Low,Medium,High,Ultra,Custom}
// Of each preset only the fields of the quality count: graphics_preset_apply
// leaves the resolution, the technique of antialiasing, the pacing and the
// memory where they are.
GRAPHICS_PRESETS :: #partial [Graphics_Quality]Graphics_Settings{
    .Low   ={geometry_detail=4,object_size=3,scatter_distance=0.5,scatter_density=0.4,wind_distance=30,textures=.Low,
        sun_shadows=.Low,sun_shadow_distance=512,light_shadows=.Low,ambient=.Low,sky_openness=.Low,fog=.Low},
    .Medium={geometry_detail=3,object_size=2,scatter_distance=0.75,scatter_density=0.8,wind_distance=60,textures=.Medium,texture_filter=.Medium,
        sun_shadows=.Medium,sun_shadow_distance=2048,sun_soft=true,contact_shadows=true,colored_shadows=true,light_shadows=.Medium,
        ambient=.Medium,sky_openness=.Medium,bounce=true,reflections=.Medium,fog=.Medium,refraction=true,subsurface=true},
    .High  ={geometry_detail=2,object_size=1.5,scatter_distance=1,scatter_density=1,wind_distance=120,textures=.High,texture_filter=.Medium,
        sun_shadows=.High,sun_shadow_distance=2048,sun_soft=true,contact_shadows=true,colored_shadows=true,light_shadows=.High,
        ambient=.Medium,sky_openness=.Medium,bounce=true,reflections=.High,fog=.High,refraction=true,subsurface=true,frame_generation=true},
    .Ultra ={geometry_detail=1,object_size=1,scatter_distance=1.5,scatter_density=1,wind_distance=250,textures=.Ultra,texture_filter=.High,
        sun_shadows=.Ultra,sun_shadow_distance=4096,sun_soft=true,contact_shadows=true,colored_shadows=true,light_shadows=.Ultra,
        ambient=.High,sky_openness=.High,bounce=true,reflections=.Ultra,fog=.Ultra,refraction=true,subsurface=true,frame_generation=true},
}

// The frames per second of its own a game needs under generated ones (AMD's
// minimum for FSR 3): fewer judder and lag behind the input.
FRAME_GENERATION_BASE_MIN :: f32(60)

// Whether a technique that generates frames should: the settings ask for it
// and the frames shown are not capped (by VSync on the refresh of the display,
// or by the frame limit) below twice FRAME_GENERATION_BASE_MIN, which would
// leave the game fewer of its own.
graphics_generates :: proc(graphics:Graphics_Settings,app:^host.App) -> bool {
    if !graphics.frame_generation {return false}
    if !app.paced || app.platform==nil {return true}
    shown:=f32(graphics.frame_limit)
    if refresh:=platform.window_refresh_rate(app.platform);graphics.vsync && refresh>0 && (shown==0 || refresh<shown) {shown=refresh}
    return shown==0 || shown>=2*FRAME_GENERATION_BASE_MIN-0.5
}

// What names a preset (a control, a layer of the settings, the code of a
// game): gives the fields of the quality its values; the others stay. Custom is none and changes nothing.
graphics_preset_apply :: proc(g:^Graphics_Settings,preset:Graphics_Quality) {
    if preset==.Custom {return}
    presets:=GRAPHICS_PRESETS
    p:=presets[preset]
    p.resolution,p.antialiasing=g.resolution,g.antialiasing
    p.frame_limit,p.vsync,p.show_fps=g.frame_limit,g.vsync,g.show_fps
    p.texture_memory,p.geometry_memory=g.texture_memory,g.geometry_memory
    g^=p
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

// The default on a device: Low on an integrated GPU, Medium on one with less
// memory than GRAPHICS_HIGH_MEMORY, High on the others.
graphics_settings_for_device :: proc(device:rhi.Device_Info) -> Graphics_Settings {
    g:=GRAPHICS_SETTINGS_DEFAULT
    switch {
    case device.type==.Integrated:            graphics_preset_apply(&g,.Low)
    case device.memory<GRAPHICS_HIGH_MEMORY: graphics_preset_apply(&g,.Medium)
    }
    return g
}

GRAPHICS_HIGH_MEMORY :: u64(10)<<30
GRAPHICS_TEXTURE_SIZES :: [Textures]u32{.Low=1024,.Medium=2048,.High=4096,.Ultra=8192}
GRAPHICS_FILTER_SAMPLES :: [Texture_Filter]u32{.Low=4,.Medium=8,.High=16}
// Texels a side of a level of the maps of the sun, of the maps of the local
// lights together, and the radius in pixels from which a light casts shadows.
GRAPHICS_SUN_SIDES :: [Graphics_Level]u32{.Off=0,.Low=768,.Medium=1024,.High=1536,.Ultra=2048}
GRAPHICS_LIGHT_ATLASES :: [Graphics_Level]u32{.Off=0,.Low=2048,.Medium=4096,.High=4096,.Ultra=8192}
GRAPHICS_LIGHT_PIXELS :: [Graphics_Level]f32{.Off=0,.Low=96,.Medium=48,.High=24,.Ultra=12}
// Slices of the ambient occlusion, at half the resolution but in High, and texels a side of the maps of the sky.
GRAPHICS_AMBIENT_SLICES :: [Graphics_Step]u32{.Off=0,.Low=1,.Medium=2,.High=2}
GRAPHICS_SKY_SIDES :: [Graphics_Step]u32{.Off=0,.Low=128,.Medium=256,.High=512}
// gpu.Settings.reflections.
GRAPHICS_REFLECTIONS :: [Graphics_Level]u32{.Off=0,.Low=1,.Medium=16,.High=24,.Ultra=32}
// Of the memory of the device, what textures take; the rest is for the targets, the scene and its structures.
GRAPHICS_TEXTURE_POOL_SHARE :: 0.4
GRAPHICS_TEXTURE_POOL_MIN :: u32(256)

// The settings of the renderer that quality stands for on a device, over the others it has.
graphics_render_settings :: proc(settings:gpu.Settings,quality:Graphics_Settings,device:rhi.Device_Info) -> gpu.Settings {
    s:=settings
    sizes,samples:=GRAPHICS_TEXTURE_SIZES,GRAPHICS_FILTER_SAMPLES
    suns,atlases,pixels:=GRAPHICS_SUN_SIDES,GRAPHICS_LIGHT_ATLASES,GRAPHICS_LIGHT_PIXELS
    slices,skies,reflections:=GRAPHICS_AMBIENT_SLICES,GRAPHICS_SKY_SIDES,GRAPHICS_REFLECTIONS
    s.resolution=quality.resolution
    // A plugin that resolves the technique replaces the Resolve stage, where the TAA runs, in its pipeline.
    technique:=quality.antialiasing
    s.taa=base.text_get(technique[:])!=gpu.ANTIALIASING_OFF
    s.geometry_detail,s.object_size,s.wind_distance=quality.geometry_detail,quality.object_size,quality.wind_distance
    s.geometry_memory=u64(quality.geometry_memory)<<20
    s.texture_max_size,s.anisotropy=sizes[quality.textures],samples[quality.texture_filter]
    s.sun_side,s.sun_distance=suns[quality.sun_shadows],quality.sun_shadow_distance
    s.sun_soft,s.contact_shadows,s.colored_shadows=quality.sun_soft,quality.contact_shadows,quality.colored_shadows
    s.light_atlas,s.light_pixels=atlases[quality.light_shadows],pixels[quality.light_shadows]
    s.ambient_slices,s.ambient_full=slices[quality.ambient],quality.ambient==.High
    s.sky_side,s.bounce,s.reflections=skies[quality.sky_openness],quality.bounce,reflections[quality.reflections]
    s.refraction,s.subsurface=quality.refraction,quality.subsurface
    switch {
    case quality.texture_memory>0: s.texture_pool_megabytes=quality.texture_memory
    case device.memory>0:          s.texture_pool_megabytes=max(u32(f64(device.memory)*GRAPHICS_TEXTURE_POOL_SHARE/(1024*1024)),GRAPHICS_TEXTURE_POOL_MIN)
    case:                          s.texture_pool_megabytes=gpu.DEFAULT_SETTINGS.texture_pool_megabytes
    }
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
    // One store per value until odin-lang/Odin#7937 (see ODIN_WORKAROUNDS).
    sync.graphics=graphics
    sync.paced=app.paced
    sync.graphics_applied=true
}
