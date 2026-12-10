package render

import "core:testing"
import gpu "mirai:render"
import "mirai:host"
import "mirai:platform"
import "mirai:project"
import "mirai:rhi"
import "mirai:std/base"

@(test)
graphics_default_is_medium_on_a_gpu_without_hardware_ray_tracing_or_integrated :: proc(t:^testing.T) {
    medium:=GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&medium,.Medium)
    testing.expect_value(t,graphics_settings_for_device({type=.Discrete,features={ray_query=true}}),GRAPHICS_SETTINGS_DEFAULT)
    for device in ([]rhi.Device_Info{{type=.Discrete},{type=.Integrated,features={ray_query=true}},{type=.Integrated}}) {
        testing.expect_value(t,graphics_settings_for_device(device),medium)
    }
    testing.expect_value(t,medium.frame_limit,GRAPHICS_SETTINGS_DEFAULT.frame_limit)
    // Frame generation takes memory the low presets do not give it.
    presets:=GRAPHICS_PRESETS
    for preset in Graphics_Quality {
        if preset==.Custom {continue}
        testing.expect_value(t,presets[preset].frame_generation,preset>=.High)
    }
    testing.expect(t,!medium.frame_generation && GRAPHICS_SETTINGS_DEFAULT.frame_generation)
}

@(test)
frame_generation_waits_for_a_cap_that_leaves_sixty_frames_of_the_game :: proc(t:^testing.T) {
    cases:=[?]struct{vsync:bool,limit:u32,refresh:f32,generates:bool}{
        {vsync=true,refresh=60,generates=false},
        {vsync=true,refresh=144,generates=true},
        {vsync=true,limit=60,refresh=144,generates=false},
        {vsync=false,limit=60,refresh=60,generates=false},
        {vsync=false,refresh=60,generates=true},
        {vsync=true,limit=240,refresh=119.88,generates=true},
    }
    for c in cases {
        p:platform.Platform
        p.window.refresh_hz=c.refresh
        app:=host.App{paced=true,platform=&p}
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.vsync,g.frame_limit=c.vsync,c.limit
        testing.expectf(t,graphics_generates(g,&app)==c.generates,"%v",c)
        g.frame_generation=false
        testing.expect(t,!graphics_generates(g,&app))
    }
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
    g.resolution=gpu.RESOLUTION_NATIVE
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,gpu.RESOLUTION_NATIVE)
    g.resolution=720
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,u32(720))
    testing.expect(t,s.sun_shadows)
    g.sun_shadows=false
    testing.expect(t,!graphics_render_settings(settings,g,{type=.Discrete}).sun_shadows)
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
        // Auto, the default: one step of lines below those spanned, on every display.
        {uhd,{},1,0,"taa",true,{2560,1440},"TAA"},
        {{2560,1440},{},1,0,"taa",true,{1920,1080},"TAA"},
        {hd,{},1,0,"taa",true,{1600,900},"TAA"},
        {{1600,900},{},1,0,"taa",true,{1280,720},"TAA"},
        // A Retina MacBook, 849 lines of points: 720.
        {{2896,1698},{},2,0,"taa",true,{1228,720},"TAA"},
        // Under the first step it draws that one, and never above a pixel per point.
        {hd,{1400,787},1,0,"taa",true,{1281,720},"TAA"},
        {hd,{1280,600},1,0,"taa",true,{1280,600},"TAA"},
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
        {.Low,false,0},{.Ultra,false,0},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.detail,g.wind=c.detail,c.wind
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.wind_distance==c.distance,"%v with the wind %v: %v m, not %v",c.detail,c.wind,s.wind_distance,c.distance)
    }
    // The shadows of the sun reach as far as the detail, each step twice the one before or more.
    reach:=f32(0)
    for detail in Detail {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.detail=detail
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.sun_distance>=2*reach && s.sun_distance>0,"%v: the sun casts %v m, the step below %v m",detail,s.sun_distance,reach)
        reach=s.sun_distance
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
    own.light_samples,own.glass_layers=31,2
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
    testing.expect_value(t,s.lod_error_pixels,GRAPHICS_DETAIL_PIXELS[.Ultra])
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

// Contact occlusion and the sun through what lets light through trace rays
// at the light probes of the most rays and at none below, whatever the detail
// of the meshes; the Ultra preset traces them and High does not.
@(test)
the_light_probes_alone_decide_the_rays_of_the_detail_of_light :: proc(t:^testing.T) {
    cases:=[]struct{probes:Light_Probes,detail:Detail,rays:bool}{
        {.Low,.Low,false},
        {.Medium,.Ultra,false},
        {.High,.Ultra,false},
        {.High,.Low,false},
        {.Ultra,.Low,true},
        {.Ultra,.Ultra,true},
    }
    for c in cases {
        g:=GRAPHICS_SETTINGS_DEFAULT
        g.light_probes,g.detail=c.probes,c.detail
        s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
        testing.expectf(t,s.detail_rays==c.rays,"%v probes, %v detail: rays %v, not %v",c.probes,c.detail,s.detail_rays,c.rays)
    }
    for preset in ([]Graphics_Quality{.High,.Ultra}) {
        g:=GRAPHICS_SETTINGS_DEFAULT
        graphics_preset_apply(&g,preset)
        testing.expect_value(t,graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete}).detail_rays,preset==.Ultra)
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
    testing.expect_value(t,s.page_pool_bytes,gpu.DEFAULT_SETTINGS.page_pool_bytes)
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.texture_pool_megabytes,gpu.DEFAULT_SETTINGS.texture_pool_megabytes)
    g.texture_memory,g.geometry_memory=1500,512
    for preset in Graphics_Quality {
        graphics_preset_apply(&g,preset)
        testing.expect(t,g.texture_memory==1500 && g.geometry_memory==512)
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

