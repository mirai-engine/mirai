package render

import "core:strings"
import "core:testing"
import gpu "mirai:render"
import "mirai:host"
import "mirai:platform"
import "mirai:project"
import "mirai:rhi"
import "mirai:std/base"

// The default of a device is the preset of its class: by the generation and
// tier of an Apple GPU, by the memory of a discrete one with ray tracing, at
// most Medium without it.
@(test)
graphics_default_is_the_preset_of_the_class_of_the_gpu :: proc(t:^testing.T) {
    GB :: u64(1)<<30
    rt:=rhi.Features{ray_query=true}
    cases:=[?]struct{device:rhi.Device_Info,index:f32,preset:Graphics_Quality}{
        {{type=.Discrete,features=rt},100,.High},
        {{type=.Discrete,features=rt,memory=8*GB},100,.High},
        {{type=.Discrete,features=rt,memory=4*GB},59.46,.Medium},
        {{type=.Discrete,features=rt,memory=24*GB},227.95,.Ultra},
        {{type=.Discrete},GRAPHICS_GPU_INDEX_PLAIN,.Medium},
        {{type=.Discrete,memory=24*GB},GRAPHICS_GPU_INDEX_PLAIN,.Medium},
        {{type=.Integrated,features=rt},GRAPHICS_GPU_INDEX_INTEGRATED,.Low},
        {{type=.Integrated},GRAPHICS_GPU_INDEX_INTEGRATED,.Low},
        {{type=.Other},GRAPHICS_GPU_INDEX_INTEGRATED,.Low},
        {{name="Apple M1",type=.Discrete,features=rt,memory=16*GB},15,.Low},
        {{name="Apple M4",type=.Discrete,features=rt,memory=16*GB},30,.Medium},
        {{name="Apple M4 Pro",type=.Discrete,features=rt,memory=24*GB},54,.Medium},
        {{name="Apple M4 Max",type=.Discrete,features=rt,memory=36*GB},108,.High},
        {{name="Apple M3 Ultra",type=.Discrete,features=rt,memory=96*GB},180,.High},
        {{name="Apple M4 Max",type=.Discrete,memory=36*GB},108,.Medium}, // no ray queries
        {{name="Apple Paravirtual device",type=.Virtual},GRAPHICS_GPU_INDEX_INTEGRATED,.Low},
    }
    for c in cases {
        index:=graphics_gpu_index(c.device)
        testing.expectf(t,abs(index-c.index)<0.05,"%s %v %d GB: index %.2f, expected %.2f",c.device.name,c.device.type,c.device.memory/GB,index,c.index)
        want:=GRAPHICS_SETTINGS_DEFAULT
        graphics_preset_apply(&want,c.preset)
        testing.expectf(t,graphics_settings_for_device(c.device)==want,"%s %v: the %v preset",c.device.name,c.device.type,c.preset)
    }
    medium:=GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&medium,.Medium)
    testing.expect_value(t,medium.frame_limit,GRAPHICS_SETTINGS_DEFAULT.frame_limit)
    testing.expect_value(t,graphics_quality_of(GRAPHICS_SETTINGS_DEFAULT),Graphics_Quality.High)
    // Frame generation takes memory the low presets do not give it.
    presets:=GRAPHICS_PRESETS
    for preset in Graphics_Quality {
        if preset==.Custom {continue}
        testing.expect_value(t,presets[preset].frame_generation,preset>=.High)
    }
    testing.expect(t,!medium.frame_generation && GRAPHICS_SETTINGS_DEFAULT.frame_generation)
}

// With and without a frame limit, VSync and several refresh rates: whether a
// technique should generate, and what the effective graphics say of it while
// no frame is generated.
@(test)
frame_generation_waits_for_a_cap_that_leaves_sixty_frames_of_the_game :: proc(t:^testing.T) {
    cases:=[?]struct{vsync:bool,limit:u32,refresh:f32,generates:bool,note:string}{
        {vsync=true,refresh=60,generates=false,note="VSync at 60 Hz"},
        {vsync=true,refresh=144,generates=true},
        {vsync=false,limit=60,refresh=60,generates=false,note="frame limit of 60"},
        {vsync=false,refresh=60,generates=true},
        {vsync=true,refresh=119.88,generates=true},
        {vsync=true,refresh=75,generates=false,note="VSync at 75 Hz"},
        {vsync=false,limit=120,refresh=60,generates=true},
    }
    r:=new(gpu.Renderer)
    defer free(r)
    base.text_set(r.antialiasing_offered[0].name[:],"fsr3")
    r.antialiasing_offered_count=1
    for c in cases {
        p:platform.Platform
        p.window.refresh_hz=c.refresh
        app:=host.App{paced=true,platform=&p,renderer=r}
        app.stats.fps=100
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.vsync,g.frame_limit=c.vsync,c.limit
        testing.expectf(t,graphics_generates(g,&app)==c.generates,"%v",c)
        // The TAA generates none whatever the cap; a technique that does says the cap, or that none was shown.
        testing.expectf(t,strings.contains(graphics_effective(g,&app).frame_generation_note,c.note if !c.generates else "antialiasing"),"%v: %q",c,graphics_effective(g,&app).frame_generation_note)
        base.text_set(g.antialiasing[:],"fsr3")
        testing.expectf(t,strings.contains(graphics_effective(g,&app).frame_generation_note,c.note if !c.generates else "no window"),"%v: %q",c,graphics_effective(g,&app).frame_generation_note)
        r.stats.generated=c.generates
        if c.generates {testing.expect_value(t,graphics_effective(g,&app).frame_generation_note,"")}
        testing.expect_value(t,graphics_effective(g,&app).generated,c.generates)
        r.stats.generated=false
        g.frame_generation=false
        testing.expect(t,!graphics_generates(g,&app))
        testing.expect_value(t,graphics_effective(g,&app).frame_generation_note,"")
    }
}

// Frame generation waits for the game to make FRAME_GENERATION_BASE_MIN
// frames a second of its own, measured, and goes on while it makes nine in
// ten of them: those it generates count for none, and one under that many
// says so.
@(test)
frame_generation_waits_for_sixty_frames_a_second_of_the_game :: proc(t:^testing.T) {
    cases:=[?]struct{fps:f32,generated,generates:bool}{
        {0,false,false},      // none measured yet
        {26,false,false},
        {59,false,false},
        {60,false,true},
        {106,true,false},     // 53 of its own: under nine in ten, it stops
        {108,true,true},      // 54 of its own while it generates: it goes on
        {200,true,true},
    }
    r:=new(gpu.Renderer)
    defer free(r)
    base.text_set(r.antialiasing_offered[0].name[:],"fsr3")
    r.antialiasing_offered_count=1
    app:=host.App{renderer=r}
    g:=GRAPHICS_SETTINGS_DEFAULT
    base.text_set(g.antialiasing[:],"fsr3")
    for c in cases {
        app.stats.fps=c.fps
        r.stats.generated=c.generated
        testing.expectf(t,graphics_generates(g,&app)==c.generates,"%v",c)
        note:=graphics_effective(g,&app).frame_generation_note
        testing.expectf(t,c.generated || strings.contains(note,"of its own")==!c.generates,"%v: %q",c,note)
    }
}

// The tracer and the technique that run against those asked for: a note only
// where they differ, or where Auto took software, with the cause.
@(test)
the_effective_graphics_say_the_tracer_and_the_antialiasing_that_run_and_why :: proc(t:^testing.T) {
    r:=new(gpu.Renderer)
    defer free(r)
    app:=host.App{renderer=r}
    cases:=[?]struct{asked:Ray_Tracing,hardware:bool,renderer_note,note:string}{
        {.Auto,true,"",""},
        {.Hardware,true,"",""},
        {.Software,false,"",""},
        {.Auto,false,"","Software: the device has no ray queries"},
        {.Hardware,false,"","Software: the device has no ray queries"},
        {.Hardware,false,"building native ray structures while tracing by software","Software: building native ray structures while tracing by software"},
        // A change to software leaves no note of the hardware it left.
        {.Software,false,"self-test pipeline failed",""},
        {.Software,true,"","Hardware: software tracer unavailable" if gpu.SOFTWARE_TRACER else "Hardware: Metal traces rays by hardware alone"},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.ray_tracing=c.asked
        r.hardware_rt,r.hardware_rt_note=c.hardware,c.renderer_note
        e:=graphics_effective(g,&app)
        testing.expectf(t,e.hardware_rays==c.hardware && e.ray_tracing_note==c.note,"%v: %v %q",c,e.hardware_rays,e.ray_tracing_note)
        want:=gpu.Trace_Mode.Auto if c.asked==.Auto || c.asked==.Software && !gpu.SOFTWARE_TRACER else gpu.Trace_Mode.Software if c.asked==.Software else gpu.Trace_Mode.Hardware
        testing.expect_value(t,graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete}).trace_mode,want)
    }
    // No preset changes the tracer.
    g:=GRAPHICS_SETTINGS_DEFAULT
    g.ray_tracing=.Software
    graphics_preset_apply(&g,.Low)
    testing.expect_value(t,g.ray_tracing,Ray_Tracing.Software)
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Low)
    g.antialiasing={}
    testing.expect_value(t,graphics_effective(g,&app).antialiasing_note,"")
    base.text_set(g.antialiasing[:],"fsr3")
    testing.expect_value(t,graphics_effective(g,&app).antialiasing_note,"TAA: no active plugin offers fsr3")
    base.text_set(r.antialiasing_offered[0].name[:],"fsr3")
    r.antialiasing_offered_count=1
    testing.expect_value(t,graphics_effective(g,&app).antialiasing_note,"")
    testing.expect_value(t,graphics_effective(g,&host.App{}),Graphics_Effective{})
}

@(test)
graphics_default_without_a_device_is_the_high_preset :: proc(t:^testing.T) {
    high:=GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&high,.High)
    testing.expect_value(t,high,GRAPHICS_SETTINGS_DEFAULT)
}

@(test)
the_resolution_of_the_settings_is_the_target_of_lines_of_the_renderer :: proc(t:^testing.T) {
    g:=GRAPHICS_SETTINGS_DEFAULT
    settings:=gpu.DEFAULT_SETTINGS
    settings.resolution=360
    // Auto by default, Native where chosen: the renderer takes the lines from those the views span.
    testing.expect_value(t,g.resolution,u32(0))
    s:=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,u32(0))
    g.resolution=RESOLUTION_NATIVE
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,gpu.RESOLUTION_NATIVE)
    g.resolution=720
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,u32(720))
}

// While the resolution is Auto the render scale of the preset draws, and
// does not grow with the output: Medium draws 67 % of the lines spanned. Lines
// chosen, Native among them, win over it; a scale out of its bounds is
// brought to them. The fog cells of the preset reach the renderer.
@(test)
the_render_scale_of_a_preset_draws_while_the_resolution_is_auto :: proc(t:^testing.T) {
    fogs:=GRAPHICS_FOG_CELLS
    Case :: struct {preset:Graphics_Quality, lines:u32, scale:u32, rendered:[2]u32}
    cases:=[?]Case{
        {.Low,0,0,{1280,720}},
        {.Medium,0,0,{1716,965}},
        {.High,0,0,{2124,1195}},
        {.Ultra,0,0,{2560,1440}},
        {.Medium,gpu.RESOLUTION_NATIVE,0,{2560,1440}},
        {.Low,1080,0,{1920,1080}},
        {.Medium,0,10,{640,360}},
        {.Medium,0,1000,{2560,1440}},
    }
    r:=new(gpu.Renderer)
    defer free(r)
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        graphics_preset_apply(&g,c.preset)
        g.resolution=c.lines
        if c.scale!=0 {g.render_scale=c.scale}
        r.settings=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        r.window_width,r.window_height,r.views_span,r.pixel_density=2560,1440,{},1
        views:=graphics_views(g,r)
        testing.expectf(t,views.rendered==c.rendered,"%v at %d lines, %d %%: %v",c.preset,c.lines,c.scale,views.rendered)
        testing.expect_value(t,r.settings.media,fogs[g.volumetric_fog])
    }
}

// What the surface reports of the views of the window: the size the scene is
// drawn at, the size it is shown at and what takes it from one to the other,
// for each window, Render resolution and technique, the viewport of the
// editor (a part of the window, not 16:9), views side by side and a display
// of two pixels per point. FSR 3.1 has no scale of its own: only the lines do.
@(test)
graphics_views_say_what_is_drawn_what_is_shown_and_what_scales :: proc(t:^testing.T) {
    FSR :: "FSR 3.1"
    Case :: struct {window,span:[2]u32, density:f32, lines:u32, technique:string, offered:bool, rendered:[2]u32, scaler:string}
    hd,uhd:=[2]u32{1920,1080},[2]u32{3840,2160}
    NATIVE :: gpu.RESOLUTION_NATIVE
    cases:=[?]Case{
        {hd,{},1,NATIVE,"off",true,hd,""},
        {hd,{},1,NATIVE,"taa",true,hd,"TAA"},
        {hd,{},1,NATIVE,"fsr3",true,hd,FSR},
        {hd,{},1,720,"off",true,{1280,720},""},
        {hd,{},1,720,"taa",true,{1280,720},"TAA"},
        {hd,{},1,720,"fsr3",true,{1280,720},FSR},
        {hd,{},1,1080,"off",true,hd,""},
        {hd,{},1,1080,"taa",true,hd,"TAA"},
        {hd,{},1,1080,"fsr3",true,hd,FSR},
        {uhd,{},1,NATIVE,"off",true,uhd,""},
        {uhd,{},1,NATIVE,"taa",true,uhd,"TAA"},
        {uhd,{},1,NATIVE,"fsr3",true,uhd,FSR},
        {uhd,{},1,720,"off",true,{1280,720},""},
        {uhd,{},1,720,"taa",true,{1280,720},"TAA"},
        {uhd,{},1,720,"fsr3",true,{1280,720},FSR},
        {uhd,{},1,1080,"off",true,hd,""},
        {uhd,{},1,1080,"taa",true,hd,"TAA"},
        {uhd,{},1,1080,"fsr3",true,hd,FSR},
        // A technique no plugin offers now is the TAA, which draws then.
        {uhd,{},1,1080,"fsr3",false,hd,"TAA"},
        // More lines than the window has draw a pixel per point.
        {hd,{},1,2160,"taa",true,hd,"TAA"},
        // The viewport of the editor: its own lines, not the window's.
        {hd,{1400,787},1,1080,"taa",true,{1400,787},"TAA"},
        {hd,{1400,787},1,720,"taa",true,{1281,720},"TAA"},
        {uhd,{2800,1600},1,1080,"fsr3",true,{1890,1080},FSR},
        // Two views side by side span the window together and take one scale.
        {hd,{1920,1080},1,720,"taa",true,{1280,720},"TAA"},
        // Two pixels per point: never above one per point.
        {{2880,1800},{},2,1080,"taa",true,{1440,900},"TAA"},
        {{2880,1800},{},2,NATIVE,"taa",true,{1440,900},"TAA"},
        // Auto, the default: the render scale of High, 83 % of the lines spanned, on every display.
        {uhd,{},1,0,"taa",true,{3188,1793},"TAA"},
        {{2560,1440},{},1,0,"taa",true,{2124,1195},"TAA"},
        {hd,{},1,0,"taa",true,{1593,896},"TAA"},
        {{1600,900},{},1,0,"taa",true,{1328,747},"TAA"},
        // A Retina MacBook, 849 lines of points.
        {{2896,1698},{},2,0,"taa",true,{1202,705},"TAA"},
        // The viewport of the editor: of its own lines.
        {hd,{1400,787},1,0,"taa",true,{1162,653},"TAA"},
        {hd,{1280,600},1,0,"taa",true,{1062,498},"TAA"},
    }
    r:=new(gpu.Renderer)
    defer free(r)
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.resolution=c.lines
        base.text_set(g.antialiasing[:],c.technique)
        r.settings=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        r.window_width,r.window_height,r.views_span,r.pixel_density=c.window.x,c.window.y,c.span,c.density
        r.antialiasing_offered_count=0
        if c.offered {
            base.text_set(r.antialiasing_offered[0].name[:],"fsr3")
            base.text_set(r.antialiasing_offered[0].label[:],FSR)
            r.antialiasing_offered_count=1
        }
        views:=graphics_views(g,r)
        shown:=c.span if c.span!={} else c.window
        testing.expectf(t,views.rendered==c.rendered && views.shown==shown && views.scaler==c.scaler,
            "%v of %v at %d lines with %s: %v shown at %v by %q",c.span,c.window,c.lines,c.technique,views.rendered,views.shown,views.scaler)
    }
    testing.expect_value(t,graphics_views(GRAPHICS_SETTINGS_DEFAULT,nil),Graphics_Views{})
}

// The wind moves foliage as far from the eye as the detail reaches, and
// nowhere with it off, whatever the detail; no preset turns it.
@(test)
the_wind_reaches_as_far_as_the_detail_and_nowhere_off :: proc(t:^testing.T) {
    cases:=[]struct{detail:Detail,wind:bool,distance:f32}{
        {.Low,true,30},{.Medium,true,60},{.High,true,120},{.Ultra,true,250},
        {.Low,false,30},{.Ultra,false,250},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.detail,g.wind=c.detail,c.wind
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expect_value(t,s.deformation_distance,c.distance)
        testing.expect_value(t,gpu.wind_distance(&s),c.distance if c.wind else 0)
    }
    testing.expect(t,GRAPHICS_SETTINGS_DEFAULT.wind)
    calm:=GRAPHICS_SETTINGS_DEFAULT
    calm.wind=false
    for preset in Graphics_Quality {
        g:=calm
        graphics_preset_apply(&g,preset)
        testing.expectf(t,!g.wind,"the preset %v turns the wind on",preset)
    }
}

@(test)
a_preset_named_moves_the_fields_and_what_they_are_at_is_computed :: proc(t:^testing.T) {
    presets:=GRAPHICS_PRESETS
    g:=GRAPHICS_SETTINGS_DEFAULT
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.High)
    // A resolution set by hand is of no preset: naming one keeps it.
    g.resolution=600
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.High)
    graphics_preset_apply(&g,.Low)
    testing.expect(t,g.resolution==600 && g.light_samples==presets[.Low].light_samples)
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Low)
    // A field changed by hand leaves the others where the preset put them.
    g.light_samples=31
    testing.expect(t,g.textures==presets[.Low].textures)
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Custom)
    // Naming the preset again reaches it.
    graphics_preset_apply(&g,.Low)
    testing.expect(t,g.light_samples==presets[.Low].light_samples)
    // What is not of the quality counts for none.
    g.frame_limit,g.vsync,g.show_fps,g.antialiasing=0,false,false,{}
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Low)
    // Custom is none: the fields stay where they are.
    before:=g
    graphics_preset_apply(&g,.Custom)
    testing.expect_value(t,g,before)
}

// The step that brings the renderer to the settings reads them: whatever they
// hold, at a preset or with fields of a project, it leaves them as they were.
@(test)
applying_the_graphics_settings_writes_none_of_them :: proc(t:^testing.T) {
    app:=new(host.App)
    defer free(app)
    sync:=new(Render_Sync)
    defer free(sync)
    own:=GRAPHICS_SETTINGS_DEFAULT
    own.light_samples=31
    low:=GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&low,.Low)
    scaled:=low
    scaled.resolution=540
    for wanted in ([]Graphics_Settings{GRAPHICS_SETTINGS_DEFAULT,own,low,scaled}) {
        g:=wanted
        graphics_apply({&g},sync,app)
        testing.expect_value(t,g,wanted)
        testing.expect(t,sync.graphics_applied && sync.graphics==wanted,"what was applied is what the settings hold")
    }
}

@(test)
textures_and_detail_set_the_limits_of_the_renderer_and_the_pool_follows_the_memory :: proc(t:^testing.T) {
    g:=GRAPHICS_SETTINGS_DEFAULT
    g.textures,g.detail=.Low,.Ultra
    s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_max_size,u32(1024))
    for tier in ([]Textures{.High,.Ultra}) {
        g.textures=tier
        testing.expect_value(t,graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{}).texture_max_size,u32(4096))
    }
    testing.expect_value(t,s.lod_error_pixels,GRAPHICS_DETAIL_PIXELS[.Ultra])
    testing.expect_value(t,s.instance_min_pixels,GRAPHICS_INSTANCE_PIXELS[.Ultra])
    testing.expect_value(t,s.texture_pool_megabytes,u32(2252))
    small:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Integrated,memory=256<<20})
    testing.expect_value(t,small.texture_pool_megabytes,GRAPHICS_TEXTURE_POOL_MIN)
    unknown:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
    testing.expect_value(t,unknown.texture_pool_megabytes,gpu.DEFAULT_SETTINGS.texture_pool_megabytes)
}

// The pool leaves the desktop and the frame their room: on an 8 GB GPU it
// takes 2.2 GB, not 3.2, and a small device keeps half of it out of the count.
@(test)
the_texture_pool_leaves_a_reserve_of_the_device_out :: proc(t:^testing.T) {
    Case :: struct{gigabytes:u64,megabytes:u32}
    for c in ([]Case{{4,819},{6,1433},{8,2252},{12,3891},{16,5529},{24,8806}}) {
        testing.expectf(t,graphics_texture_pool_megabytes(c.gigabytes<<30)==c.megabytes,"%d GB: %d MB, not %d",c.gigabytes,graphics_texture_pool_megabytes(c.gigabytes<<30),c.megabytes)
    }
    testing.expect_value(t,graphics_texture_pool_megabytes(256<<20),GRAPHICS_TEXTURE_POOL_MIN)
    testing.expect_value(t,graphics_texture_pool_megabytes(2<<30),u32(409))
    // Whatever the device, the pool never takes more than the share of what is left past the reserve.
    for gigabytes in u64(1)..=48 {
        memory:=gigabytes<<30
        testing.expect(t,u64(graphics_texture_pool_megabytes(memory))<=max(u64(GRAPHICS_TEXTURE_POOL_MIN),u64(f64(memory>>20)*GRAPHICS_TEXTURE_POOL_SHARE)))
    }
}

// Each step of the light probes traces more rays a frame than the one below
// it and reaches as far or farther; High stays a budget of a high frame rate,
// and the grid of Ultra goes back when the probes are lowered.
@(test)
each_step_of_the_light_probes_costs_more_and_the_grid_goes_back_when_lowered :: proc(t:^testing.T) {
    cases:=[]struct{probes:Light_Probes,budget,rays,grid:u32}{
        {.Low,128,64,gpu.DEFAULT_SETTINGS.probe_grid},
        {.Medium,256,96,gpu.DEFAULT_SETTINGS.probe_grid},
        {.High,256,128,24},
        {.Ultra,512,256,32},
    }
    g:=GRAPHICS_SETTINGS_DEFAULT
    rays:=u32(0)
    for c in cases {
        g.light_probes=c.probes
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.probe_budget==c.budget && s.probe_rays==c.rays && s.probe_grid==c.grid,"%v: %v probes of %v rays in a grid of %v",c.probes,s.probe_budget,s.probe_rays,s.probe_grid)
        testing.expectf(t,s.probe_budget*s.probe_rays>rays,"%v traces no more rays than the step below",c.probes)
        rays=s.probe_budget*s.probe_rays
    }
    // At most twice the rays of Medium for High.
    testing.expect(t,GRAPHICS_PROBES[.High][0]*GRAPHICS_PROBES[.High][1]<=2*GRAPHICS_PROBES[.Medium][0]*GRAPHICS_PROBES[.Medium][1])
    presets:=GRAPHICS_PRESETS
    testing.expect(t,presets[.High].light_probes==.High && presets[.Ultra].light_probes==.Ultra)
    // The renderer hands back its own settings: lowered, the grid is not left at the high one.
    g.light_probes=.Ultra
    s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
    for probes in ([]Light_Probes{.Medium,.Low}) {
        g.light_probes=probes
        testing.expect_value(t,graphics_render_settings(s,g,{type=.Discrete}).probe_grid,gpu.DEFAULT_SETTINGS.probe_grid)
    }
}

// Contact occlusion is its own: off it runs no pass, Screen searches the
// depth of the view alone, and Raytraced traces short rays too, whatever the
// light probes and the detail; the Ultra preset traces them and High does not.
@(test)
contact_occlusion_alone_decides_its_pass_and_its_rays :: proc(t:^testing.T) {
    cases:=[]struct{occlusion:Contact_Occlusion,probes:Light_Probes,detail:Detail,pass,rays:bool}{
        {.Off,.Ultra,.Ultra,false,false},
        {.Screen,.Low,.Low,true,false},
        {.Screen,.Ultra,.Ultra,true,false},
        {.Raytraced,.Low,.Low,true,true},
        {.Raytraced,.High,.Ultra,true,true},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.contact_occlusion,g.light_probes,g.detail=c.occlusion,c.probes,c.detail
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.contact_occlusion==c.pass && s.detail_rays==c.rays,"%v with %v probes, %v detail: pass %v rays %v",c.occlusion,c.probes,c.detail,s.contact_occlusion,s.detail_rays)
    }
    for preset in ([]Graphics_Quality{.High,.Ultra}) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        graphics_preset_apply(&g,preset)
        testing.expect_value(t,graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete}).detail_rays,preset==.Ultra)
    }
}

// The shadows decide those of the sun and of the local lights together, and
// nothing else does: Off casts none of either, and each step after reaches
// twice as far with the sun or more, whatever the detail of the meshes.
@(test)
the_shadows_decide_those_of_the_sun_and_of_the_lights :: proc(t:^testing.T) {
    suns:=GRAPHICS_SUN_DISTANCE
    reach:=f32(0)
    for shadows in Shadows {
        for detail in Detail {
            g:=GRAPHICS_SETTINGS_DEFAULT
            g.shadows,g.detail=shadows,detail
            s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
            testing.expectf(t,s.sun_shadows==(shadows!=.Off) && s.local_shadows==(shadows!=.Off),"%v: sun %v, lights %v",shadows,s.sun_shadows,s.local_shadows)
            testing.expect_value(t,s.sun_distance,suns[shadows])
            testing.expect(t,s.sun_distance>0)
        }
        if shadows==.Off {continue}
        testing.expect(t,suns[shadows]>=2*reach)
        reach=suns[shadows]
    }
}

// The contact shadows and the subsurface turn their passes, or the share of
// them, on and off, and nothing else does.
@(test)
contact_shadows_and_subsurface_reach_the_renderer :: proc(t:^testing.T) {
    cases:=[]struct{contact:bool,subsurface:Subsurface,spread,coarse:bool}{
        {true,.High,true,false},
        {false,.High,true,false},
        {true,.Low,true,true},
        {false,.Off,false,false},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.contact_shadows,g.subsurface=c.contact,c.subsurface
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.contact_shadows==c.contact && s.subsurface==c.spread && s.subsurface_coarse==c.coarse,"%v: contact %v, subsurface %v coarse %v",c,s.contact_shadows,s.subsurface,s.subsurface_coarse)
        testing.expect(t,s.sun_shadows && s.local_shadows && s.contact_occlusion)
    }
}

// Each preset sets every field of the quality, those of the indirect light,
// the shadows, the contact shadows and occlusion, the subsurface and the
// foliage among them, and reads back as itself from any other: what a step
// down costs comes down with it. Low keeps the shadows, the indirect light
// and one sample of the direct light; no preset touches the resolution, the
// antialiasing or the pacing chosen.
@(test)
each_preset_sets_every_field_of_the_quality_and_reads_back :: proc(t:^testing.T) {
    Case :: struct{preset:Graphics_Quality,scale:u32,samples:u32,light:Indirect_Light,occlusion:Contact_Occlusion,subsurface:Subsurface,fog:Volumetric_Fog,shadows:Shadows,contact:bool,foliage:Foliage_Quality}
    cases:=[]Case{
        {.Low,50,1,.Probes,.Off,.Off,.Low,.Low,false,.Low},
        {.Medium,67,7,.Probes,.Screen,.Low,.Medium,.Medium,false,.Medium},
        {.High,83,15,.Probes,.Screen,.High,.High,.High,true,.High},
        {.Ultra,100,31,.Probes,.Raytraced,.High,.Ultra,.Ultra,true,.Ultra},
    }
    for c in cases {
        for from in Graphics_Quality {
            g:=GRAPHICS_SETTINGS_DEFAULT
            graphics_preset_apply(&g,from)
            g.indirect_light=.Off if c.light!=.Off else .Probes
            g.contact_occlusion,g.subsurface,g.shadows,g.contact_shadows,g.foliage=.Raytraced if c.occlusion!=.Raytraced else .Off,.High if c.subsurface!=.High else .Off,.Off,!c.contact,.Off
            g.render_scale,g.light_samples,g.volumetric_fog=25,3,Volumetric_Fog(3-u8(c.fog))
            g.resolution,g.frame_limit,g.vsync,g.dynamic_resolution=RESOLUTION_NATIVE,0,false,false
            base.text_set(g.antialiasing[:],"off")
            graphics_preset_apply(&g,c.preset)
            testing.expectf(t,g.render_scale==c.scale && g.light_samples==c.samples && g.volumetric_fog==c.fog,"%v from %v: %v",c.preset,from,g)
            testing.expectf(t,g.indirect_light==c.light && g.contact_occlusion==c.occlusion && g.subsurface==c.subsurface && g.shadows==c.shadows && g.contact_shadows==c.contact && g.foliage==c.foliage,"%v from %v: %v",c.preset,from,g)
            testing.expectf(t,g.resolution==RESOLUTION_NATIVE && g.frame_limit==0 && !g.vsync && !g.dynamic_resolution && base.text_get(g.antialiasing[:])=="off","%v from %v: %v",c.preset,from,g)
            testing.expect_value(t,graphics_quality_of(g),c.preset)
        }
    }
    // A field of them changed by hand is of no preset.
    for change in ([]proc(g:^Graphics_Settings){
        proc(g:^Graphics_Settings) {g.indirect_light=.Off},
        proc(g:^Graphics_Settings) {g.shadows=.Off},
        proc(g:^Graphics_Settings) {g.contact_shadows=false},
        proc(g:^Graphics_Settings) {g.contact_occlusion=.Off},
        proc(g:^Graphics_Settings) {g.subsurface=.Off},
        proc(g:^Graphics_Settings) {g.foliage=.Off},
        proc(g:^Graphics_Settings) {g.render_scale=60},
        proc(g:^Graphics_Settings) {g.volumetric_fog=.Ultra},
    }) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        change(&g)
        testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Custom)
    }
}

// The fog is on unless the player says otherwise. Off, every preset keeps it off and is still itself, with the
// cells of its own fog for when it comes back; the file of the machine keeps it, and one that says nothing has it on.
@(test)
the_fog_off_is_of_no_preset_and_stays_in_the_settings :: proc(t:^testing.T) {
    testing.expect(t,GRAPHICS_SETTINGS_DEFAULT.fog)
    presets:=GRAPHICS_PRESETS
    held,below:=GRAPHICS_SETTINGS_DEFAULT,GRAPHICS_SETTINGS_DEFAULT
    setting :: proc(value:^Graphics_Settings) -> [1]project.Setting {
        return {{name="Graphics_Settings",info=type_info_of(Graphics_Settings),value=value,machine=true}}
    }
    for preset in Graphics_Quality {
        if preset==.Custom {continue}
        for fog in ([]bool{true,false}) {
            g:=GRAPHICS_SETTINGS_DEFAULT
            g.fog=fog
            graphics_preset_apply(&g,preset)
            testing.expectf(t,g.fog==fog && g.volumetric_fog==presets[preset].volumetric_fog && graphics_quality_of(g)==preset,"%v, fog %v: %v",preset,fog,g)
            held=g
            own,under:=setting(&held),setting(&below)
            text:=project.settings_text(own[:],under[:],allocator=context.temp_allocator)
            testing.expectf(t,strings.contains(text,`"fog": false`)==!fog,"%v, fog %v: %s",preset,fog,text)
            read:=GRAPHICS_SETTINGS_DEFAULT
            into:=setting(&read)
            testing.expect_value(t,project.settings_parse(text,into[:]).code,project.Error_Code.None)
            testing.expect_value(t,read,g)
        }
    }
}

@(test)
memory_chosen_in_megabytes_replaces_the_automatic_pools_and_no_preset_touches_it :: proc(t:^testing.T) {
    g:=GRAPHICS_SETTINGS_DEFAULT
    g.texture_memory,g.geometry_memory=1500,512
    settings:=gpu.DEFAULT_SETTINGS
    settings.page_pool_bytes=64<<20
    s:=graphics_render_settings(settings,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_pool_megabytes,u32(1500))
    testing.expect_value(t,s.page_pool_bytes,u64(512)<<20)
    // Back to 0, the pools are automatic again, whatever the renderer had.
    g.texture_memory,g.geometry_memory=0,0
    s=graphics_render_settings(s,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_pool_megabytes,u32(2252))
    testing.expect_value(t,s.page_pool_bytes-s.page_pool_shared,gpu.DEFAULT_SETTINGS.page_pool_bytes)
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.texture_pool_megabytes,gpu.DEFAULT_SETTINGS.texture_pool_megabytes)
    g.texture_memory,g.geometry_memory=1500,512
    for preset in Graphics_Quality {
        graphics_preset_apply(&g,preset)
        testing.expect(t,g.texture_memory==1500 && g.geometry_memory==512)
    }
}

// Automatic, the pages of meshes may take half of what an automatic texture
// pool has past its minimum, or what textures of a size chosen leave of it.
@(test)
automatic_geometry_memory_shares_what_the_textures_leave :: proc(t:^testing.T) {
    OWN :: 256
    for c in ([]struct {gigabytes:u64,textures,geometry:u32,bytes,shared:u64}{
        {8,0,0,OWN+998,998},
        {24,0,0,OWN+4275,4275},
        {1,0,0,OWN,0},
        {0,0,0,OWN,0},
        {8,1500,0,OWN+752,0},
        {8,4000,0,OWN,0},
        {8,0,512,512,0},
        {8,1500,64,64,0},
    }) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.texture_memory,g.geometry_memory=c.textures,c.geometry
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete,memory=c.gigabytes<<30})
        testing.expectf(t,s.page_pool_bytes==c.bytes<<20 && s.page_pool_shared==c.shared<<20,"%v: %d MB, %d shared",c,s.page_pool_bytes>>20,s.page_pool_shared>>20)
    }
}

@(test)
display_settings_left_at_zero_are_the_window_the_project_opened :: proc(t:^testing.T) {
    opened:=platform.Window_Desc{size={1280,720},maximized=true}
    mode,size:=display_target({},opened)
    testing.expect(t,mode==.Maximized && size==[2]i32{1280,720})
    mode,size=display_target({mode=.Windowed,width=1600},opened)
    testing.expect(t,mode==.Windowed && size==[2]i32{1600,720})
    mode,size=display_target({mode=.Fullscreen,width=100000,height=900},opened)
    testing.expect(t,mode==.Fullscreen && size==[2]i32{project.MAX_WINDOW_SIDE,900})
    mode,size=display_target({},{fullscreen=true})
    testing.expect(t,mode==.Fullscreen && size==platform.WINDOW_SIZE_DEFAULT)
    mode,_=display_target({},{})
    testing.expect_value(t,mode,Display_Mode.Windowed)
}

@(test)
a_preset_binding_follows_manual_changes_and_keeps_non_quality_settings :: proc(t:^testing.T) {
    settings:=GRAPHICS_SETTINGS_DEFAULT
    settings.resolution=900
    state:Graphics_Preset
    graphics_preset_sync(&state,&settings)
    testing.expect_value(t,state.quality,graphics_quality_of(settings))
    settings.light_samples=5
    graphics_preset_sync(&state,&settings)
    testing.expect_value(t,state.quality,Graphics_Quality.Custom)
    state.quality=.Ultra
    graphics_preset_sync(&state,&settings)
    testing.expect_value(t,graphics_quality_of(settings),Graphics_Quality.Ultra)
    testing.expect_value(t,settings.resolution,u32(900))
    for quality in ([]Graphics_Quality{.Custom,Graphics_Quality(255)}) {
        state.quality=quality
        graphics_preset_sync(&state,&settings)
        testing.expect_value(t,state.quality,Graphics_Quality.Ultra)
    }
}

// VSync and a frame limit exclude each other, whatever writes the settings of
// a game: a control of its menu, its code, or the files it starts from.
@(test)
vsync_and_a_frame_limit_turn_each_other_off :: proc(t:^testing.T) {
    Pacing :: struct{vsync:bool,limit:u32}
    testing.expect(t,GRAPHICS_SETTINGS_DEFAULT.vsync && GRAPHICS_SETTINGS_DEFAULT.frame_limit==0)
    for c in ([]struct{note:string,before,written,settled:Pacing}{
        {"VSync turned on sets the limit to 0",{false,60},{true,60},{true,0}},
        {"VSync turned on without a limit",{false,0},{true,0},{true,0}},
        {"a limit chosen turns VSync off",{true,0},{true,60},{false,60}},
        {"another limit leaves VSync off",{false,60},{false,144},{false,144}},
        {"no limit leaves VSync off",{false,60},{false,0},{false,0}},
        {"no limit leaves VSync on",{true,0},{true,0},{true,0}},
        {"VSync turned off leaves no limit",{true,0},{false,0},{false,0}},
        {"both turned on at once: VSync",{false,0},{true,60},{true,0}},
        {"one for the other",{true,0},{false,30},{false,30}},
    }) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.vsync,g.frame_limit=c.before.vsync,c.before.limit
        state:Graphics_Preset
        graphics_preset_sync(&state,&g)
        g.vsync,g.frame_limit=c.written.vsync,c.written.limit
        // Settled in the frame that sees it, and the next ones change nothing.
        for _ in 0..<2 {
            graphics_preset_sync(&state,&g)
            testing.expectf(t,Pacing{g.vsync,g.frame_limit}==c.settled,"%s: %v %d",c.note,g.vsync,g.frame_limit)
        }
    }
    // A game that starts from a file with both, or with a limit over the VSync of the code.
    for c in ([]struct{text:string,settled:Pacing}{
        {`{"Graphics_Settings": {"vsync": true, "frame_limit": 60}}`,{true,0}},
        {`{"Graphics_Settings": {"frame_limit": 144}}`,{true,0}},
        {`{"Graphics_Settings": {"vsync": false, "frame_limit": 60}}`,{false,60}},
        {`{"Graphics_Settings": {"vsync": false}}`,{false,0}},
    }) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        setting:=[1]project.Setting{{name="Graphics_Settings",info=type_info_of(Graphics_Settings),value=&g,machine=true}}
        testing.expect_value(t,project.settings_parse(c.text,setting[:]).code,project.Error_Code.None)
        state:Graphics_Preset
        graphics_preset_sync(&state,&g)
        testing.expectf(t,Pacing{g.vsync,g.frame_limit}==c.settled,"%s: %v %d",c.text,g.vsync,g.frame_limit)
    }
}

// Only the display changes, as on a window moving between monitors. A
// previously applied settings value can stand for a different frame budget.
@(test)
the_graphics_budget_follows_the_display_of_the_window :: proc(t:^testing.T) {
    p:platform.Platform
    app:=host.App{platform=&p,paced=true}
    sync:=new(Render_Sync)
    defer free(sync)
    g:=GRAPHICS_SETTINGS_DEFAULT
    for c in ([]struct{hz,ms:f32}{{60,15},{144,6.25},{0,0},{75,12},{60,15}}) {
        p.window.refresh_hz=c.hz
        graphics_apply({&g},sync,&app)
        testing.expectf(t,abs(sync.graphics_budget_ms-c.ms)<1e-3,
            "at %.2f Hz applied %.3f ms, expected %.3f",c.hz,sync.graphics_budget_ms,c.ms)
    }
}

// Under dynamic resolution the GPU may take nine in ten of a frame of the cap
// (the frame limit, or the refresh under VSync), none without a cap or with
// the setting off; the least share drawn is that of the preset.
@(test)
dynamic_resolution_takes_its_budget_from_the_cap_and_its_floor_from_the_preset :: proc(t:^testing.T) {
    cases:=[?]struct{on,paced,vsync:bool,limit:u32,refresh:f32,budget:f32}{
        {true,true,true,0,144,6.25},
        {true,true,true,0,120,7.5},
        {true,true,false,30,60,30},
        {true,true,false,0,60,0},    // no cap
        {false,true,true,0,60,0},    // off
        {true,false,true,0,60,0},    // a window no one paces (a capture)
    }
    for c in cases {
        p:platform.Platform
        p.window.refresh_hz=c.refresh
        app:=host.App{paced=c.paced,platform=&p}
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.dynamic_resolution,g.vsync,g.frame_limit=c.on,c.vsync,c.limit
        budget:=graphics_frame_budget(g,&app)
        testing.expectf(t,abs(budget-c.budget)<1e-3,"%v: %v ms",c,budget)
    }
    least:=GRAPHICS_DYNAMIC_LEAST
    for preset in Graphics_Quality {
        g:=GRAPHICS_SETTINGS_DEFAULT
        graphics_preset_apply(&g,preset)
        if preset==.Custom {g.light_samples=3}
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{})
        testing.expectf(t,s.dynamic_least==least[preset],"%v: %v",preset,s.dynamic_least)
        // The setting is no part of a preset.
        g.dynamic_resolution=!g.dynamic_resolution
        testing.expect_value(t,graphics_quality_of(g),preset)
    }
}
