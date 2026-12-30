package render

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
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
    Screen,    // by the depth of the view (contact_ao.comp), at a cost that does not grow with the scene
    Raytraced, // and by short traced rays, which see what the view does not show; the sun through what lets light through traces rays too, which take the color of what it crosses
}
// Screen-space diffusion of subsurface light in cinematic shots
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
// How far meshes keep their detail (GRAPHICS_DETAIL_PIXELS) and the wind moves foliage (GRAPHICS_WIND_DISTANCE).
Detail :: enum u8 {Low,Medium,High,Ultra}
// How much of the scattered detail of a scene a plugin draws, and how far
// (foliage: FOLIAGE_DETAIL). Off: none of what only dresses the ground, such
// as the layers scattered on the GPU and the filler, at no cost of its own;
// what collides or stands tall is drawn as at Low.
Foliage_Quality :: enum u8 {Off,Low,Medium,High,Ultra}
// The size of the cells a fog lights along the view (GRAPHICS_FOG_CELLS):
// what its light costs follows their count, which also falls with the
// render resolution.
Volumetric_Fog :: enum u8 {Low,Medium,High,Ultra}

@(storage,shared,life="machine")
Graphics_Settings :: struct {
    resolution:u32 `mirai:"min=0,max=16384,section=Resolution,graphics=Resolution,choices=Auto:0|Native:16384|720|900|1080|1440|2160"`, // the lines the views of the window draw the scene at together, never above one pixel per point (gpu.Settings.resolution); 0, Auto: render_scale of those they span; gpu.RESOLUTION_NATIVE: those they span. The image is shown at the size of the views: graphics_views. No preset changes it: lines chosen win over the scale of a preset
    render_scale:u32 `mirai:"min=25,max=100,unit=%,graphics=Render scale,choices=50|67|77|83|100"`, // of the lines the views span, the share Auto draws (gpu.Settings.render_scale)
    dynamic_resolution:bool `mirai:"graphics=Dynamic resolution"`, // while the frames are capped (frame_limit, VSync) and the image is resolved in time, the views draw fewer of those lines when the GPU takes longer than a frame of the cap, down to a share of them by the preset (GRAPHICS_DYNAMIC_LEAST), and the TAA takes them to the size they are shown at; no preset changes it
    antialiasing:[gpu.ANTIALIASING_NAME_BYTES]u8 `mirai:"text,graphics=Antialiasing"`, // the technique that resolves the image and takes it from the size it is drawn at to the size it is shown at, with none of its own: "off" (stretched), "taa" or one a plugin offers (antialiasing_offer); one no plugin resolves is the TAA
    indirect_light:Indirect_Light `mirai:"section=Lighting,graphics=Indirect light"`,
    light_probes:Light_Probes `mirai:"graphics=Light probes"`,
    contact_occlusion:Contact_Occlusion `mirai:"graphics=Contact occlusion"`,
    ray_tracing:Ray_Tracing `mirai:"graphics=Ray tracing"`,
    light_samples:u32 `mirai:"min=1,max=31,graphics=Light samples,choices=7|15|31"`, // samples of the direct light of a pixel, spread over its lights by what each gives it (GRAPHICS_LIGHT_SAMPLES_MAX)
    light_half_resolution:bool `mirai:"graphics=Light resolution,choices=Full|Half"`, // the samples of the direct light are taken at one pixel of each 2x2, and the others take theirs by their surfaces
    subsurface:Subsurface `mirai:"graphics=Subsurface"`,
    fog:bool `mirai:"graphics=Fog"`, // off, no fog is drawn and the water hides nothing from an eye under it; its light, its surface and its caustics stay. No preset changes it
    volumetric_fog:Volumetric_Fog `mirai:"graphics=Volumetric fog"`,
    shadows:Shadows `mirai:"section=Shadows,graphics=Shadows"`,
    contact_shadows:bool `mirai:"graphics=Contact shadows"`, // the sun is darkened by a short march over the depth of the view toward it, which grounds what the maps and the rays do not hold, such as grass scattered on the GPU (gpu.Settings.contact_shadows)
    textures:Textures `mirai:"section=Detail,graphics=Textures,choices=1K|2K|4K|8K"`,
    detail:Detail `mirai:"graphics=Detail"`,
    foliage:Foliage_Quality `mirai:"graphics=Foliage"`,
    wind:bool `mirai:"graphics=Wind"`, // the wind moves foliage, as far from the eye as the detail reaches (GRAPHICS_WIND_DISTANCE); off, it stands still and its shadows stay drawn
    frame_limit:u32 `mirai:"section=Frames,graphics=Frame limit,choices=30|60|120|144|240|Off:0"`, // frames per second; 0: none. One above 0 turns vsync off (graphics_pacing_settle)
    vsync:bool `mirai:"graphics=VSync"`, // the frames follow the refresh of the display; on, it sets frame_limit to 0
    frame_generation:bool `mirai:"graphics=Frame generation"`, // a technique that generates frames (FSR 3.1) shows one between each two, with the memory of its passes and half a frame more of latency; frame_limit and vsync count the frames shown
    show_fps:bool `mirai:"graphics=Show FPS"`, // the frames per second in the editor and the game
    texture_memory:u32 `mirai:"min=0,max=65536,unit=MB,section=Memory,advanced"`, // GPU memory of textures, past which they load without their largest levels; 0: a share of the device's past a reserve (graphics_texture_pool_megabytes)
    geometry_memory:u32 `mirai:"min=0,max=4096,unit=MB,advanced"`, // the most GPU memory of the pages of streamed meshes, taken as the views ask for them; 0: as much as they ask for past that of gpu.DEFAULT_SETTINGS, from what the textures leave (graphics_geometry_pool)
}

// Without a device: the High preset. The views draw 83 % of the lines they
// span (Auto at its render scale), on any display, and the TAA takes them to it.
GRAPHICS_SETTINGS_DEFAULT :: Graphics_Settings{
    render_scale=83,dynamic_resolution=true,antialiasing={0='t',1='a',2='a'},indirect_light=.Probes,light_probes=.High,contact_occlusion=.Screen,
    light_samples=15,light_half_resolution=true,subsurface=.High,fog=true,volumetric_fog=.High,shadows=.High,contact_shadows=true,
    textures=.High,detail=.High,foliage=.High,wind=true,vsync=true,frame_generation=true,show_fps=true,
}

// The presets, in their order, and Custom: none. No setting stores one: a
// preset is the values graphics_preset_apply writes, and the one the fields
// are at is graphics_quality_of.
Graphics_Quality :: enum u8 {Low,Medium,High,Ultra,Custom}
// Of each preset only the fields of the quality count: graphics_preset_apply.
// The technique of antialiasing, the resolution, dynamic resolution, whether
// there is fog, the frame limit and VSync are not of them: a preset leaves
// them where they are, and its render scale draws while the resolution is
// Auto. The lower presets save
// per pixel too: fewer pixels, fewer samples of the direct light, coarser
// subsurface and fog cells. Low has no contact occlusion, contact shadows or
// subsurface, and one sample of the direct light. It keeps the indirect light,
// at its fewest probes: without it the sky lights a room through its roof. It
// keeps the antialiasing chosen: without it the lines its scale draws under
// Auto, or dynamic resolution, are stretched to the size they are shown at.
GRAPHICS_PRESETS :: #partial [Graphics_Quality]Graphics_Settings{
    .Low   ={render_scale=50,indirect_light=.Probes,light_probes=.Low,contact_occlusion=.Off,light_samples=1,light_half_resolution=true,subsurface=.Off,volumetric_fog=.Low,shadows=.Low,textures=.Low,detail=.Low,foliage=.Low},
    .Medium={render_scale=67,indirect_light=.Probes,light_probes=.Medium,contact_occlusion=.Screen,light_samples=7,light_half_resolution=true,subsurface=.Low,volumetric_fog=.Medium,shadows=.Medium,contact_shadows=false,textures=.Medium,detail=.Medium,foliage=.Medium},
    .High  ={render_scale=83,indirect_light=.Probes,light_probes=.High,contact_occlusion=.Screen,light_samples=15,light_half_resolution=true,subsurface=.High,volumetric_fog=.High,shadows=.High,contact_shadows=true,textures=.High,detail=.High,foliage=.High,frame_generation=true},
    .Ultra ={render_scale=100,indirect_light=.Probes,light_probes=.Ultra,contact_occlusion=.Raytraced,light_samples=31,subsurface=.High,volumetric_fog=.Ultra,shadows=.Ultra,contact_shadows=true,textures=.Ultra,detail=.Ultra,foliage=.Ultra,frame_generation=true},
}

// Under dynamic resolution, of each side of what the render scale of the
// preset the settings are at draws, the least share the views come to: a
// higher preset keeps more of its pixels, as it asks for a faster GPU. Custom
// settings take that of Medium. None draws under 67 % of each side of what the
// views show, but to keep 1920x1080 (gpu.dynamic_resolution_least).
GRAPHICS_DYNAMIC_LEAST :: [Graphics_Quality]f32{.Low=0.5,.Medium=0.6,.High=0.65,.Ultra=0.75,.Custom=0.6}
// Of a frame of the cap, the time the GPU may take under dynamic resolution:
// the rest is for what the CPU and the presentation take around it.
GRAPHICS_DYNAMIC_SHARE :: f32(0.9)

// The time a frame may take on the GPU under dynamic resolution, ms: a share
// of a frame of what caps the frames shown (graphics_frames_shown); 0, none,
// without a cap or with dynamic resolution off.
graphics_frame_budget :: proc(graphics:Graphics_Settings,app:^host.App) -> f32 {
    if !graphics.dynamic_resolution {return 0}
    shown:=graphics_frames_shown(graphics,app)
    return 1000*GRAPHICS_DYNAMIC_SHARE/shown if shown>0 else 0
}

// The frames per second of its own a game needs under generated ones (AMD's
// minimum for FSR 3): fewer judder and lag behind the input.
FRAME_GENERATION_BASE_MIN :: f32(60)
// Of FRAME_GENERATION_BASE_MIN, the share a game that generates frames may
// fall to before it stops: the passes that generate them take some of its own.
FRAME_GENERATION_BASE_KEEP :: f32(0.9)

// The frames a second of its own the game made over the last half second:
// those shown less the generated ones; 0 before any is measured.
graphics_base_fps :: proc(app:^host.App) -> f32 {
    if app.renderer!=nil && gpu.renderer_stats(app.renderer).generated {return app.stats.fps/2}
    return app.stats.fps
}

// The frames a second of its own the game needs to generate frames: fewer
// while it generates them already.
@(private)
graphics_base_needed :: proc(app:^host.App) -> f32 {
    generating:=app.renderer!=nil && gpu.renderer_stats(app.renderer).generated
    return FRAME_GENERATION_BASE_MIN*FRAME_GENERATION_BASE_KEEP if generating else FRAME_GENERATION_BASE_MIN
}

// The frames a second the window shows at most, by VSync on the refresh of
// the display or by the frame limit; 0 for no cap.
@(private)
graphics_frames_shown :: proc(graphics:Graphics_Settings,app:^host.App) -> f32 {
    if !app.paced || app.platform==nil {return 0}
    return platform.window_refresh_rate(app.platform) if graphics.vsync else f32(graphics.frame_limit)
}

// Whether a technique that generates frames should: the settings ask for it,
// the frames shown are not capped (by VSync on the refresh of the display,
// or by the frame limit) below twice FRAME_GENERATION_BASE_MIN, which would
// leave the game fewer of its own, and the game makes that many of its own
// (graphics_base_fps), or nine in ten of them while it generates frames.
graphics_generates :: proc(graphics:Graphics_Settings,app:^host.App) -> bool {
    if !graphics.frame_generation {return false}
    shown:=graphics_frames_shown(graphics,app)
    if shown!=0 && shown<2*FRAME_GENERATION_BASE_MIN-0.5 {return false}
    return graphics_base_fps(app)>=graphics_base_needed(app)-0.5
}

// VSync and a frame limit exclude each other: what changed since before wins.
// A limit chosen while VSync was on turns it off; VSync turned on, or both
// found together with no change that says which (a file), sets the limit to 0.
// Whoever writes the settings from outside the loop of a game, or reads them
// from files, calls it before they are kept; a game does each frame
// (graphics_preset_sync).
graphics_pacing_settle :: proc(g:^Graphics_Settings,before:Graphics_Settings) {
    if !g.vsync || g.frame_limit==0 {return}
    if before.vsync && before.frame_limit!=g.frame_limit {g.vsync=false} else {g.frame_limit=0}
}

// What names a preset (a control, a layer of the settings, the code of a
// game): gives the fields of the quality its values; the others stay. Custom is none and changes nothing.
graphics_preset_apply :: proc(g:^Graphics_Settings,preset:Graphics_Quality) {
    if preset>=.Custom {return}
    presets:=GRAPHICS_PRESETS
    p:=presets[preset]
    g.indirect_light,g.light_probes,g.contact_occlusion=p.indirect_light,p.light_probes,p.contact_occlusion
    g.light_samples=p.light_samples
    g.light_half_resolution,g.subsurface,g.volumetric_fog=p.light_half_resolution,p.subsurface,p.volumetric_fog
    g.render_scale=p.render_scale
    g.shadows,g.contact_shadows=p.shadows,p.contact_shadows
    g.textures,g.detail,g.foliage=p.textures,p.detail,p.foliage
    g.frame_generation=p.frame_generation
}

// The preset a selector shows, or Custom. An explicit resolution overrides
// the scale without changing this choice or its dynamic resolution floor.
graphics_quality_of :: proc(g:Graphics_Settings) -> Graphics_Quality {
    for preset in Graphics_Quality {
        at:=g
        graphics_preset_apply(&at,preset)
        if preset!=.Custom && at==g {return preset}
    }
    return .Custom
}

// A selector can write quality directly. Its value follows manual changes to the
// graphics fields too, and the step that follows them settles their pacing.
// Only the settings themselves are saved.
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
    graphics_pacing_settle(settings,preset.previous if preset.ready else settings^)
    preset.quality=graphics_quality_of(settings^)
    preset.shown,preset.previous,preset.ready=preset.quality,settings^,true
}

// The default on a device: the preset of its class (graphics_gpu_index,
// GRAPHICS_GPU_INDEX_PRESETS), which sets the render scale Auto draws at, at
// most Medium without hardware ray tracing. MIRAI_GPU_INDEX=<n> stands for
// the index of the device, to compare classes on one machine.
graphics_settings_for_device :: proc(device:rhi.Device_Info) -> Graphics_Settings {
    index:=graphics_gpu_index(device)
    if forced,ok:=strconv.parse_f32(os.get_env("MIRAI_GPU_INDEX",context.temp_allocator));ok && forced>0 {index=forced}
    g:=GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&g,graphics_preset_for_index(index,device.features.ray_query))
    return g
}

// What a GPU of the class of device draws, against the one the High preset is
// made for, 100: a discrete GPU with hardware ray tracing and 8 GB, as an RTX
// 3070. Known from what the device says of itself, never measured: dynamic
// resolution then follows the time its frames take. Apple GPUs by the
// generation and tier of their name ("Apple M4 Pro"), discrete ones by their
// memory, the others are a low class.
graphics_gpu_index :: proc(device:rhi.Device_Info) -> f32 {
    if index,apple:=graphics_apple_index(device.name);apple {return index}
    if device.type!=.Discrete {return GRAPHICS_GPU_INDEX_INTEGRATED}
    if !device.features.ray_query {return GRAPHICS_GPU_INDEX_PLAIN}
    if device.memory==0 {return 100}
    gigabytes:=f32(device.memory>>20)/1024
    return 100*math.pow(clamp(gigabytes,2,32)/8,0.75)
}

// A discrete GPU without ray queries, and an integrated one that is not Apple's.
GRAPHICS_GPU_INDEX_PLAIN :: f32(40)
GRAPHICS_GPU_INDEX_INTEGRATED :: f32(15)
// The index of the base chip of Apple's first generation (M1), what each
// generation after it adds, and what its tiers multiply it by.
GRAPHICS_APPLE_INDEX_FIRST :: f32(15)
GRAPHICS_APPLE_INDEX_GENERATION :: f32(5)
GRAPHICS_APPLE_TIERS :: [?]struct{suffix:string,times:f32}{{" Ultra",7.2},{" Max",3.6},{" Pro",1.8}}

// The index of an Apple GPU by its name, "Apple M<generation>[ Pro| Max| Ultra]";
// false for another name.
graphics_apple_index :: proc(name:string) -> (index:f32,apple:bool) {
    PREFIX :: "Apple M"
    if !strings.has_prefix(name,PREFIX) {return}
    digits:=0
    for digits<len(name)-len(PREFIX) && name[len(PREFIX)+digits]>='0' && name[len(PREFIX)+digits]<='9' {digits+=1}
    generation,ok:=strconv.parse_int(name[len(PREFIX):][:digits])
    if !ok || generation<1 {return}
    index=GRAPHICS_APPLE_INDEX_FIRST+GRAPHICS_APPLE_INDEX_GENERATION*f32(min(generation,16)-1)
    tiers:=GRAPHICS_APPLE_TIERS
    for tier in tiers {
        if strings.contains(name[len(PREFIX)+digits:],tier.suffix) {index*=tier.times;break}
    }
    return index,true
}

// The least index of each preset: a device takes the highest it reaches.
// The steps are 2.5x apart, as the pixels of the render scales of Low and
// Ultra are 4x and the presets save per pixel too.
GRAPHICS_GPU_INDEX_PRESETS :: [Graphics_Quality]f32{.Low=0,.Medium=25,.High=60,.Ultra=200,.Custom=max(f32)}

// The preset of a device of that index; without hardware ray tracing at most Medium.
graphics_preset_for_index :: proc(index:f32,ray_query:bool) -> Graphics_Quality {
    least:=GRAPHICS_GPU_INDEX_PRESETS
    preset:=Graphics_Quality.Low
    for q in Graphics_Quality {
        if q!=.Custom && index>=least[q] {preset=q}
    }
    return min(preset,.Medium) if !ray_query else preset
}

GRAPHICS_PROBES :: [Light_Probes][2]u32{.Low={128,64},.Medium={256,96},.High={256,128},.Ultra={512,256}} // probes traced per frame, rays of each
// The probes of a cascade along x and z by the light probes: the finest
// cascade reaches farther from the eye with more of them (render.Settings.probe_grid).
GRAPHICS_PROBE_GRIDS :: [Light_Probes]u32{.Low=gpu.DEFAULT_SETTINGS.probe_grid,.Medium=gpu.DEFAULT_SETTINGS.probe_grid,.High=24,.Ultra=32}
// The most samples of the direct light of a pixel: past it the image of a thousand lights does not change.
GRAPHICS_LIGHT_SAMPLES_MAX :: 31
GRAPHICS_TEXTURE_SIZES :: [Textures]u32{.Low=1024,.Medium=2048,.High=4096,.Ultra=4096}
// Of error on the screen before a mesh takes a simpler level. Under a pixel
// most triangles cover the centre of none, so the finest stops at one.
GRAPHICS_DETAIL_PIXELS :: [Detail]f32{.Low=4,.Medium=3,.High=2,.Ultra=1}
// Pixels across under which an instance is not drawn (gpu.Settings.instance_min_pixels).
GRAPHICS_INSTANCE_PIXELS :: [Detail]f32{.Low=2,.Medium=1.5,.High=1,.Ultra=1}
// The cells of the fog along a view by its setting: each step has smaller
// cells, more slices or more memory. Within its megabytes a cell keeps its
// pixels at any render resolution, so the count falls with it; past them, as
// at 4K, the cells grow.
GRAPHICS_FOG_CELLS :: [Volumetric_Fog]gpu.Media_Quality{
    .Low   ={pixels=16,slices=48,far_slices=12,megabytes=16},
    .Medium={pixels=16,slices=64,far_slices=16,megabytes=32},
    .High  ={pixels=12,slices=64,far_slices=32,megabytes=64},
    .Ultra ={pixels=8,slices=96,far_slices=32,megabytes=128},
}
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

// The bytes the pages of streamed meshes take at most when their memory is
// automatic, and how many of them, the last, come out of the texture pool
// while the views ask for them (gpu.Settings.page_pool_shared): half of an
// automatic texture pool past its minimum. Textures of a size chosen by hand
// keep it, and the pages take what that leaves of the automatic pool. A device
// that does not say its memory gives them the default alone.
graphics_geometry_pool :: proc(memory:u64,texture_megabytes:u32) -> (bytes,shared:u64) {
    bytes=gpu.DEFAULT_SETTINGS.page_pool_bytes
    if memory==0 {return}
    pool:=graphics_texture_pool_megabytes(memory)
    if texture_megabytes>0 {return bytes+u64(pool-min(texture_megabytes,pool))<<20,0}
    shared=u64(pool-GRAPHICS_TEXTURE_POOL_MIN)/2<<20
    return bytes+shared,shared
}

// The settings of the renderer that quality stands for on a device, over the others it has.
graphics_render_settings :: proc(settings:gpu.Settings,quality:Graphics_Settings,device:rhi.Device_Info) -> gpu.Settings {
    s:=settings
    probes,grids,sizes,pixels,winds,suns:=GRAPHICS_PROBES,GRAPHICS_PROBE_GRIDS,GRAPHICS_TEXTURE_SIZES,GRAPHICS_DETAIL_PIXELS,GRAPHICS_WIND_DISTANCE,GRAPHICS_SUN_DISTANCE
    s.resolution=quality.resolution
    s.render_scale=f32(clamp(quality.render_scale,25,100))/100
    least:=GRAPHICS_DYNAMIC_LEAST
    s.dynamic_least=least[graphics_quality_of(quality)]
    fogs:=GRAPHICS_FOG_CELLS
    s.media=fogs[quality.volumetric_fog] if quality.volumetric_fog<=max(Volumetric_Fog) else fogs[.High]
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
    s.texture_max_size=sizes[quality.textures]
    s.lod_error_pixels=pixels[quality.detail]
    least_pixels:=GRAPHICS_INSTANCE_PIXELS
    s.instance_min_pixels=least_pixels[quality.detail]
    s.deformation_distance,s.wind=winds[quality.detail],quality.wind
    switch {
    case quality.texture_memory>0: s.texture_pool_megabytes=quality.texture_memory
    case device.memory>0:          s.texture_pool_megabytes=graphics_texture_pool_megabytes(device.memory)
    case:                          s.texture_pool_megabytes=gpu.DEFAULT_SETTINGS.texture_pool_megabytes
    }
    if quality.geometry_memory>0 {s.page_pool_bytes,s.page_pool_shared=u64(quality.geometry_memory)<<20,0}
    else {s.page_pool_bytes,s.page_pool_shared=graphics_geometry_pool(device.memory,quality.texture_memory)}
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
    shown:=graphics_frames_shown(graphics,app)
    switch {
    case !graphics.frame_generation || e.generated:
    case shown!=0 && shown<needed-0.5 && graphics.vsync:
        e.frame_generation_note=fmt.tprintf("Off: VSync at %.0f Hz is under the %.0f frames it needs",shown,needed)
    case shown!=0 && shown<needed-0.5:
        e.frame_generation_note=fmt.tprintf("Off: the frame limit of %.0f is under the %.0f it needs",shown,needed)
    case graphics_base_fps(app)<graphics_base_needed(app)-0.5:
        e.frame_generation_note=fmt.tprintf("Off: the game makes %.0f frames a second of its own, under the %.0f it needs",graphics_base_fps(app),graphics_base_needed(app))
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
    // Moving a window can change the VSync cap without changing its settings.
    budget:=graphics_frame_budget(graphics,app)
    if sync.graphics_applied && sync.graphics==graphics && sync.paced==app.paced &&
       sync.graphics_budget_ms==budget {return}
    r:=app.renderer
    if r!=nil && rhi.device_info(r.device).type!=.CPU {
        before:=r.settings
        s:=graphics_render_settings(r.settings,graphics,rhi.device_info(r.device)^)
        // MIRAI_DYNRES=0: all of the targets, to compare on one machine.
        s.frame_budget_ms=0 if os.get_env("MIRAI_DYNRES",context.temp_allocator)=="0" else budget
        gpu.renderer_apply_settings(r,s)
        // Loaded textures keep the levels they were loaded with until they are loaded again.
        if app.assets!=nil && (r.settings.texture_max_size!=before.texture_max_size || r.settings.texture_pool_megabytes!=before.texture_pool_megabytes) {host.assets_textures_reload(app.assets,before)}
    }
    if app.paced {
        pacing:=platform.Frame_Pacing{limit=graphics.frame_limit,vsync=graphics.vsync}
        if app.device!=nil && pacing.vsync!=platform.pacing(app.platform).vsync {rhi.swapchain_set_vsync(app.device,pacing.vsync)}
        platform.set_pacing(app.platform,pacing)
    }
    sync.graphics,sync.paced,sync.graphics_budget_ms=graphics,app.paced,budget
    sync.graphics_applied=true
}
