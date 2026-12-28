package editor

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:project"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:ui"

// The rows of the Graphics popup come from the tags of the fields of the
// settings of the machine, and each one names the choice a value is at.
@(test)
graphics_rows_are_the_tagged_fields_of_the_settings_of_the_machine :: proc(t:^testing.T) {
    storages:=[1]core.Storage_Info{{name="Graphics_Settings",type=erender.Graphics_Settings,info=type_info_of(erender.Graphics_Settings),setting=.Machine}}
    info:=core.World_Info{storages=storages[:]}
    s:=Session{info=&info}
    defer free_all(context.temp_allocator)
    rows:=graphics_rows_of(&s)
    if !testing.expect_value(t,len(rows),24) {return}
    // The rows of a section follow one another, as their cards show them.
    for row,i in rows[1:] {
        if row.section==rows[i].section {continue}
        for before in rows[:i] {testing.expectf(t,before.section!=row.section,"the section %s comes back after %s",row.section,rows[i].section)}
    }
    Case :: struct {label:string, change:proc(g:^erender.Graphics_Settings), choice:string, section:string}
    cases:=[?]Case{
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=0},"Auto","Resolution"},
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=gpu.RESOLUTION_NATIVE},"Native","Resolution"},
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=1440},"1440","Resolution"},
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=600},"","Resolution"},
        {"Render scale",proc(g:^erender.Graphics_Settings) {},"83","Resolution"},
        {"Render scale",proc(g:^erender.Graphics_Settings) {g.render_scale=50},"50","Resolution"},
        {"Render scale",proc(g:^erender.Graphics_Settings) {g.render_scale=60},"","Resolution"},
        {"Fog",proc(g:^erender.Graphics_Settings) {},"On","Lighting"},
        {"Fog",proc(g:^erender.Graphics_Settings) {g.fog=false},"Off","Lighting"},
        {"Volumetric fog",proc(g:^erender.Graphics_Settings) {g.volumetric_fog=.Ultra},"Ultra","Lighting"},
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='o',1='f',2='f'}},"Off","Resolution"},
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='x'}},"TAA","Resolution"},
        {"Light probes",proc(g:^erender.Graphics_Settings) {g.light_probes=.Ultra},"Ultra","Lighting"},
        {"Contact occlusion",proc(g:^erender.Graphics_Settings) {g.contact_occlusion=.Off},"Off","Lighting"},
        {"Contact occlusion",proc(g:^erender.Graphics_Settings) {},"Screen","Lighting"},
        {"Contact occlusion",proc(g:^erender.Graphics_Settings) {g.contact_occlusion=.Raytraced},"Raytraced","Lighting"},
        {"Ray tracing",proc(g:^erender.Graphics_Settings) {},"Auto","Lighting"},
        {"Ray tracing",proc(g:^erender.Graphics_Settings) {g.ray_tracing=.Software},"Software","Lighting"},
        {"Subsurface",proc(g:^erender.Graphics_Settings) {g.subsurface=.Low},"Low","Lighting"},
        {"Subsurface",proc(g:^erender.Graphics_Settings) {g.subsurface=.Off},"Off","Lighting"},
        {"Shadows",proc(g:^erender.Graphics_Settings) {g.shadows=.Off},"Off","Shadows"},
        {"Shadows",proc(g:^erender.Graphics_Settings) {},"High","Shadows"},
        {"Shadows",proc(g:^erender.Graphics_Settings) {g.shadows=.Ultra},"Ultra","Shadows"},
        {"Contact shadows",proc(g:^erender.Graphics_Settings) {g.contact_shadows=false},"Off","Shadows"},
        {"Contact shadows",proc(g:^erender.Graphics_Settings) {},"On","Shadows"},
        {"Foliage",proc(g:^erender.Graphics_Settings) {g.foliage=.Off},"Off","Detail"},
        {"Foliage",proc(g:^erender.Graphics_Settings) {g.foliage=.Ultra},"Ultra","Detail"},
        {"Light samples",proc(g:^erender.Graphics_Settings) {g.light_samples=31},"31","Lighting"},
        {"Light samples",proc(g:^erender.Graphics_Settings) {g.light_samples=20},"","Lighting"},
        {"Light resolution",proc(g:^erender.Graphics_Settings) {g.light_half_resolution=false},"Full","Lighting"},
        {"Glass layers",proc(g:^erender.Graphics_Settings) {g.glass_layers=2},"2","Lighting"},
        {"Textures",proc(g:^erender.Graphics_Settings) {g.textures=.Ultra},"8K","Detail"},
        {"Wind",proc(g:^erender.Graphics_Settings) {g.wind=false},"Off","Detail"},
        {"Frame limit",proc(g:^erender.Graphics_Settings) {g.frame_limit=0},"Off","Frames"},
        {"Frame generation",proc(g:^erender.Graphics_Settings) {g.frame_generation=false},"Off","Frames"},
        {"Show FPS",proc(g:^erender.Graphics_Settings) {g.show_fps=true},"On","Frames"},
    }
    for c in cases {
        g:=erender.GRAPHICS_SETTINGS_DEFAULT
        c.change(&g)
        found:=false
        for &row in rows {
            if row.label!=c.label {continue}
            found=true
            choice:=graphics_row_choice(&row,&g)
            testing.expectf(t,(choice>=0?row.choices[choice]:"")==c.choice,"%s: %d of %v",c.label,choice,row.choices)
            testing.expectf(t,row.section==c.section,"%s goes to the card %s, not %s",c.label,c.section,row.section)
        }
        testing.expectf(t,found,"a row %s",c.label)
    }
}

// A setting of the machine of a plugin.
@(private="file")
Graphics_Test_Plugin :: struct {
    rate:enum u8 {Every_Frame,Every_Fourth} `mirai:"section=Lighting,graphics=Plugin updates,choices=Every frame|1 in 4"`,
}

// A row of a plugin that names a section goes to its card, among the rows of
// Graphics_Settings there, with the choices it names.
@(test)
a_plugin_row_goes_to_the_section_it_names :: proc(t:^testing.T) {
    storages:=[2]core.Storage_Info{
        {name="Graphics_Settings",type=erender.Graphics_Settings,info=type_info_of(erender.Graphics_Settings),setting=.Machine},
        {name="Graphics_Test_Plugin",type=Graphics_Test_Plugin,info=type_info_of(Graphics_Test_Plugin),setting=.Machine},
    }
    info:=core.World_Info{storages=storages[:]}
    s:=Session{info=&info}
    defer free_all(context.temp_allocator)
    rows:=graphics_rows_of(&s)
    if !testing.expect_value(t,len(rows),25) {return}
    at:=-1
    for row,i in rows {if row.label=="Plugin updates" {at=i}}
    if !testing.expect(t,at>0,"a row Plugin updates") {return}
    testing.expect(t,rows[at].section=="Lighting" && rows[at-1].section=="Lighting" && rows[at+1].section!="Lighting","after the last row of the Lighting card")
    testing.expect(t,len(rows[at].choices)==2 && rows[at].choices[0]=="Every frame" && rows[at].choices[1]=="1 in 4")
    plugin:=Graphics_Test_Plugin{rate=.Every_Fourth}
    testing.expect_value(t,graphics_row_choice(&rows[at],&plugin),1)
}

// Under the choices of the Render resolution, the row says what the views of
// the window draw, the size they are shown at and what takes the one to the other.
@(test)
the_render_resolution_says_what_is_drawn_and_what_shows_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    Case :: struct {views:erender.Graphics_Views, text:string}
    cases:=[?]Case{
        {{rendered={1280,720},shown={1920,1080},scaler="TAA"},"Renders 1280x720, shown at 1920x1080 by TAA"},
        {{rendered={1920,1080},shown={3840,2160},scaler="FSR 3.1"},"Renders 1920x1080, shown at 3840x2160 by FSR 3.1"},
        {{rendered={1280,720},shown={1920,1080}},"Renders 1280x720, stretched to 1920x1080"},
        {{rendered={1400,787},shown={1400,787},scaler="TAA"},"Renders and shows 1400x787"},
        {{},""},
    }
    for c in cases {testing.expect_value(t,graphics_views_text(c.views),c.text)}
}

// A choice of the Graphics popup takes effect and stays although the project
// fixes that field: the engine layer takes it and the project forgets it.
@(test)
a_graphics_choice_wins_over_the_project :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"editor-graphics-project")
    if folder=="" {return}
    defer free_all(context.temp_allocator)
    root,engine:=project.path(folder,"project",allocator=context.temp_allocator),project.path(folder,"engine",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(root)==nil && os.make_directory_all(engine)==nil)
    world:Shell_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    app:host.App
    s:=Session{info=test_world_info(&world),edit_world=&world,app=&app,project_root=root,engine_root=engine,has_project=true}
    defer settings_engine_free(&s)
    project_file:=project.settings_file(.Project,root,engine,context.temp_allocator)
    testing.expect(t,os.write_entire_file(project_file,`{"Graphics_Settings": {"resolution": 2160}}`)==nil)
    settings_load(&s)
    testing.expect_value(t,world.graphics.resolution,2160)
    row:Graphics_Row
    for each in graphics_rows_of(&s) {
        if each.label=="Resolution" {row=each}
    }
    choice:=-1
    for label,i in row.choices {
        if label=="1080" {choice=i}
    }
    if !testing.expect(t,choice>=0) {return}
    testing.expect(t,graphics_row_commit(&s,&row,choice))
    testing.expect_value(t,world.graphics.resolution,1080)
    settings_load(&s)
    testing.expect_value(t,world.graphics.resolution,1080)
    text,_:=os.read_entire_file(project_file,context.temp_allocator)
    testing.expect(t,!strings.contains(string(text),"resolution"),string(text))

    next:=world.graphics
    next.resolution=720
    testing.expect(t,os.write_entire_file(project_file,`{"Graphics_Settings": {"resolution": 2160}}`)==nil)
    settings_load(&s)
    testing.expect(t,graphics_commit(&s,next))
    settings_load(&s)
    testing.expect_value(t,world.graphics.resolution,720)
}

// The Graphics popup widens to fit its segmented choices (such as "Native" and
// "Custom") and the resolution summary without clipping labels or letting
// section bands stick out past the popup border, even on a narrow surface.
@(test)
the_graphics_popup_fits_all_choices_and_never_overflows_sections :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    defer free_all(context.temp_allocator)
    world:Shell_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    g:=Editor_Ui{ctx=&ctx}
    app:host.App
    ins:Inspector
    gs:Graphics
    s:=Session{info=test_world_info(&world),edit_world=&world,app=&app,gui=&g,inspector=&ins,graphics=&gs}

    popup:=graphics_popup(&g)
    ui.popup_open(&ctx,popup,{1100,0,40,32})
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size={1280,800},pointer_absent=true})
        graphics_build(&s)
        ui.frame_end(&ctx)
    }

    popup_rect,ok:=ui.widget_rect(&ctx,popup)
    if !testing.expect(t,ok) {return}
    font_small:=ui.metric(&ctx,"font_small")
    rows:=graphics_rows_of(&s)
    preset_labels:=GRAPHICS_QUALITY_LABELS

    // Every Preset button fits its full label plus side padding inside the popup.
    for candidate in erender.Graphics_Quality {
        id:=ui.id_derive(&ctx,popup,"preset_custom") if candidate==.Custom else ui.id_derive(&ctx,popup,"preset",int(candidate)+1)
        r,found:=ui.widget_rect(&ctx,id)
        if !testing.expectf(t,found,"preset %s",preset_labels[candidate]) {continue}
        need:=ui.text_width(&ctx.font,preset_labels[candidate],font_small,ui.FONT_MEDIUM)+2*GRAPHICS_CHOICE_PAD
        testing.expectf(t,r.w+0.5>=need,"preset %s width %.1f < %.1f",preset_labels[candidate],r.w,need)
        testing.expectf(t,r.x+r.w<=popup_rect.x+popup_rect.w+0.5,"preset %s overflows popup",preset_labels[candidate])
    }

    // Every section band and every row choice (including Resolution's "Native") fits inside the popup.
    for first:=0;first<len(rows); {
        section,last:=rows[first].section,first
        for last<len(rows) && rows[last].section==section {last+=1}
        card,card_ok:=ui.widget_rect(&ctx,ui.id_derive(&ctx,popup,"graphics_section",first+1))
        if testing.expectf(t,card_ok,"section %s",section) {
            testing.expectf(t,card.x+card.w<=popup_rect.x+popup_rect.w+0.5,"section %s overflows popup (%.1f > %.1f)",section,card.x+card.w,popup_rect.x+popup_rect.w)
        }
        for each,r in rows[first:last] {
            for label,choice in each.choices {
                btn,btn_ok:=ui.widget_rect(&ctx,ui.id_derive(&ctx,popup,"graphics_choice",(first+r)*16+choice+1))
                if !testing.expectf(t,btn_ok,"%s choice %s",each.label,label) {continue}
                need:=ui.text_width(&ctx.font,label,font_small,ui.FONT_MEDIUM)+2*GRAPHICS_CHOICE_PAD
                testing.expectf(t,btn.w+0.5>=need,"%s choice %s width %.1f < %.1f",each.label,label,btn.w,need)
                testing.expectf(t,btn.x+btn.w<=popup_rect.x+popup_rect.w+0.5,"%s choice %s overflows popup",each.label,label)
            }
        }
        first=last
    }

    // Long resolution summary lines fit cleanly without overflowing the computed popup width.
    label_width:=ui.metric(&ctx,"label_width")
    for each in rows {label_width=max(label_width,ui.text_width(&ctx.font,each.label,font_small)+GRAPHICS_LABEL_GAP)}
    card_inset:=2*BAND_INSET+SECTION_INDENT
    for summary in ([]string{
        "Renders 1134x720, shown at 2970x1885 by TAA",
        "Renders 1920x1080, shown at 3840x2160 by FSR 3.1",
    }) {
        pw,_:=graphics_popup_width(&ctx,rows,label_width,summary)
        need:=card_inset+label_width+GRAPHICS_ROW_GAP+ui.text_width(&ctx.font,summary,font_small)+1
        testing.expectf(t,pw>=need,"popup width %.1f < summary need %.1f for %q",pw,need,summary)
    }
    // Effective status notes expand the popup width without overflowing up to GRAPHICS_NOTE_WIDTH_MAX.
    note:="Off: VSync at 60 Hz is under the 120 frames it needs"
    pw_note,_:=graphics_popup_width(&ctx,rows,label_width,"",{frame_generation_note=note})
    need_note:=min(card_inset+label_width+GRAPHICS_ROW_GAP+ui.text_width(&ctx.font,note,font_small)+1,GRAPHICS_NOTE_WIDTH_MAX)
    testing.expectf(t,pw_note>=need_note,"popup width %.1f < note need %.1f",pw_note,need_note)

    // On a narrow surface, the popup clamps and section cards still do not protrude past its right edge.
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size={420,600},pointer_absent=true})
        graphics_build(&s)
        ui.frame_end(&ctx)
    }
    narrow,narrow_ok:=ui.widget_rect(&ctx,popup)
    if testing.expect(t,narrow_ok) {
        testing.expectf(t,narrow.w<=420,"narrow popup %.1f > 420",narrow.w)
        card,card_ok:=ui.widget_rect(&ctx,ui.id_derive(&ctx,popup,"graphics_section",1))
        if testing.expect(t,card_ok) {
            testing.expectf(t,card.x+card.w<=narrow.x+narrow.w+0.5,"narrow section overflows popup (%.1f > %.1f)",card.x+card.w,narrow.x+narrow.w)
        }
    }
}
