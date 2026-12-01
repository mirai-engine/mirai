package render

import "core:testing"
import gpu "mirai:render"
import "mirai:host"
import "mirai:platform"
import "mirai:project"
import "mirai:rhi"
import "mirai:std/base"

@(test)
graphics_default_follows_the_kind_and_the_memory_of_the_device :: proc(t:^testing.T) {
    low,medium:=GRAPHICS_SETTINGS_DEFAULT,GRAPHICS_SETTINGS_DEFAULT
    graphics_preset_apply(&low,.Low)
    graphics_preset_apply(&medium,.Medium)
    cases:=[]struct{device:rhi.Device_Info,settings:Graphics_Settings}{
        {{type=.Discrete,memory=GRAPHICS_HIGH_MEMORY},GRAPHICS_SETTINGS_DEFAULT},
        {{type=.Discrete,memory=GRAPHICS_HIGH_MEMORY-1},medium},
        {{type=.Discrete},medium},
        {{type=.Integrated,memory=2*GRAPHICS_HIGH_MEMORY},low},
    }
    for c in cases {testing.expect_value(t,graphics_settings_for_device(c.device),c.settings)}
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
    // Native where chosen: the lines the views span.
    g.resolution=0
    s:=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,u32(0))
    g.resolution=720
    s=graphics_render_settings(settings,g,{type=.Discrete})
    testing.expect_value(t,s.resolution,u32(720))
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
    cases:=[?]Case{
        {hd,{},1,0,"off",true,hd,""},
        {hd,{},1,0,"taa",true,hd,"TAA"},
        {hd,{},1,0,"fsr3",true,hd,FSR},
        {hd,{},1,720,"off",true,{1280,720},""},
        {hd,{},1,720,"taa",true,{1280,720},"TAA"},
        {hd,{},1,720,"fsr3",true,{1280,720},FSR},
        {hd,{},1,1080,"off",true,hd,""},
        {hd,{},1,1080,"taa",true,hd,"TAA"},
        {hd,{},1,1080,"fsr3",true,hd,FSR},
        {uhd,{},1,0,"off",true,uhd,""},
        {uhd,{},1,0,"taa",true,uhd,"TAA"},
        {uhd,{},1,0,"fsr3",true,uhd,FSR},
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
        {{2880,1800},{},2,0,"taa",true,{1440,900},"TAA"},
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

@(test)
a_preset_named_moves_the_fields_and_what_they_are_at_is_computed :: proc(t:^testing.T) {
    presets:=GRAPHICS_PRESETS
    g:=GRAPHICS_SETTINGS_DEFAULT
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.High)
    // A resolution set by hand is of no preset: naming one keeps it.
    g.resolution=600
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.High)
    graphics_preset_apply(&g,.Low)
    testing.expect(t,g.resolution==600 && g.geometry_detail==presets[.Low].geometry_detail)
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Low)
    // A field changed by hand leaves the others where the preset put them.
    g.geometry_detail=8
    testing.expect(t,g.textures==presets[.Low].textures)
    testing.expect_value(t,graphics_quality_of(g),Graphics_Quality.Custom)
    // Naming the preset again reaches it.
    graphics_preset_apply(&g,.Low)
    testing.expect(t,g.geometry_detail==presets[.Low].geometry_detail)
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
    own.geometry_detail,own.wind_distance=8,0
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
textures_and_geometry_set_the_limits_of_the_renderer_and_the_pool_follows_the_memory :: proc(t:^testing.T) {
    g:=GRAPHICS_SETTINGS_DEFAULT
    g.textures,g.geometry_detail,g.object_size,g.wind_distance=.Low,0.5,4,0
    s:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_max_size,u32(1024))
    testing.expect(t,s.geometry_detail==0.5 && s.object_size==4 && s.wind_distance==0)
    testing.expect_value(t,s.texture_pool_megabytes,u32(3276))
    small:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Integrated,memory=256<<20})
    testing.expect_value(t,small.texture_pool_megabytes,GRAPHICS_TEXTURE_POOL_MIN)
    unknown:=graphics_render_settings(gpu.DEFAULT_SETTINGS,g,{type=.Discrete})
    testing.expect_value(t,unknown.texture_pool_megabytes,gpu.DEFAULT_SETTINGS.texture_pool_megabytes)
}

@(test)
memory_chosen_in_megabytes_replaces_the_automatic_pools_and_no_preset_touches_it :: proc(t:^testing.T) {
    g:=GRAPHICS_SETTINGS_DEFAULT
    g.texture_memory,g.geometry_memory=1500,512
    settings:=gpu.DEFAULT_SETTINGS
    settings.geometry_memory=64<<20
    s:=graphics_render_settings(settings,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_pool_megabytes,u32(1500))
    testing.expect_value(t,s.geometry_memory,u64(512)<<20)
    // Back to 0, the pools are automatic again, whatever the renderer had.
    g.texture_memory,g.geometry_memory=0,0
    s=graphics_render_settings(s,g,{type=.Discrete,memory=8<<30})
    testing.expect_value(t,s.texture_pool_megabytes,u32(3276))
    testing.expect_value(t,s.geometry_memory,u64(0))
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

