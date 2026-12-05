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

// The rows of the Graphics popup come from the tags of the fields of the
// settings of the machine, and each one names the choice a value is at.
@(test)
graphics_rows_are_the_tagged_fields_of_the_settings_of_the_machine :: proc(t:^testing.T) {
    storages:=[1]core.Storage_Info{{name="Graphics_Settings",type=erender.Graphics_Settings,info=type_info_of(erender.Graphics_Settings),setting=.Machine}}
    info:=core.World_Info{storages=storages[:]}
    s:=Session{info=&info}
    defer free_all(context.temp_allocator)
    rows:=graphics_rows_of(&s)
    if !testing.expect_value(t,len(rows),14) {return}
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
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='o',1='f',2='f'}},"Off","Resolution"},
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='x'}},"TAA","Resolution"},
        {"Light probes",proc(g:^erender.Graphics_Settings) {g.light_probes=.Ultra},"Ultra","Lighting"},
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
    testing.expect(t,base.make_directory_all(root)==nil && base.make_directory_all(engine)==nil)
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
