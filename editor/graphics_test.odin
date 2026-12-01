package editor

import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"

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
    Case :: struct {label:string, change:proc(g:^erender.Graphics_Settings), choice:string, rate:bool}
    cases:=[?]Case{
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=0},"Native",false},
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=1440},"1440",false},
        {"Resolution",proc(g:^erender.Graphics_Settings) {g.resolution=600},"",false},
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='o',1='f',2='f'}},"Off",false},
        {"Antialiasing",proc(g:^erender.Graphics_Settings) {g.antialiasing={0='x'}},"TAA",false},
        {"Geometry detail",proc(g:^erender.Graphics_Settings) {g.geometry_detail=0.5},"0.5",false},
        {"Geometry detail",proc(g:^erender.Graphics_Settings) {g.geometry_detail=2.5},"",false},
        {"Small objects",proc(g:^erender.Graphics_Settings) {g.object_size=4},"4",false},
        {"Scattered detail density",proc(g:^erender.Graphics_Settings) {g.scatter_density=0.4},"0.4",false},
        {"Textures",proc(g:^erender.Graphics_Settings) {g.textures=.Ultra},"8K",false},
        {"Wind",proc(g:^erender.Graphics_Settings) {g.wind_distance=0},"Off",false},
        {"Frame limit",proc(g:^erender.Graphics_Settings) {g.frame_limit=0},"Off",true},
        {"Frame generation",proc(g:^erender.Graphics_Settings) {g.frame_generation=false},"Off",true},
        {"Show FPS",proc(g:^erender.Graphics_Settings) {g.show_fps=true},"On",true},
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
            testing.expectf(t,row.rate==c.rate,"%s goes to the card of the frame rate: %v",c.label,row.rate)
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
