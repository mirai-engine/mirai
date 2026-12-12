package host

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"
import render "mirai:render"
import "mirai:std/base"

// --frames, --input and --capture run without a window unless --show-window
// asks for one, and the options that do not go together say so; a server is
// not given a --headless it does not go with.
@(test)
automation_options_imply_no_window_and_what_cannot_combine_says_so :: proc(t:^testing.T) {
    for c in ([]struct{args:[]string,headless:bool,says:string}{
        {{"--frames","3"},true,""},
        {{"--input","run.txt"},true,""},
        {{"--capture","a.png"},true,""},
        {{},false,""},
        {{"--scene","a.scene"},false,""},
        {{"--frames","3","--show-window"},false,""},
        {{"--frames","3","--show-window","--window","10,20,640,360"},false,""},
        {{"--window","10,20,640,360"},false,""},
        {{"--attached","--gamepad-stdin"},false,""},
        {{"--gamepad-stdin"},false,"--gamepad-stdin"},
        {{"--attached","--dedicated","--gamepad-stdin"},false,"--gamepad-stdin"},
        {{"--dedicated","--frames","3"},false,""},
        {{"--no-gpu","--frames","3"},true,""},
        {{"--surface","640,360,1","--frames","3"},true,""},
        {{"--frames","3","--window","10,20,640,360"},false,"--show-window"},
        {{"--show-window","--headless"},false,"--show-window"},
        {{"--show-window","--no-gpu"},false,"--show-window"},
        {{"--show-window","--surface","640,360,1"},false,"--show-window"},
        {{"--dedicated","--show-window"},false,"--dedicated"},
        {{"--dedicated","--headless"},false,"--dedicated"},
        {{"--dedicated","--capture","a.png"},false,"--dedicated"},
    }) {
        options,ok:=player_options(c.args)
        defer delete(options.arguments)
        testing.expectf(t,ok,"%v is read",c.args)
        problem:=player_options_settle(&options)
        if c.says=="" {
            testing.expectf(t,problem=="" && options.headless==c.headless,"%v: %q, headless %v",c.args,problem,options.headless)
        } else {
            testing.expectf(t,problem!="" && strings.contains(problem,c.says),"%v: %q",c.args,problem)
        }
    }
    _,ok:=player_options({"--frames","0"})
    testing.expect(t,!ok,"a number of frames below 1 is not understood")
}

// A game leaves the tools of the editor, glass and decals for later; a
// shipped one starts with the glass and decals its assets draw, by the file
// its build wrote, and never with the tools.
@(test)
a_game_leaves_for_later_the_tools_and_what_its_shipped_assets_never_draw :: proc(t:^testing.T) {
    root:=base.test_folder(t,"player-later")
    if root=="" {return}
    testing.expect_value(t,player_render_later(root),render.Render_Features{.Previews,.Debug,.Glass,.Decals})
    file:=project.path(root,project.RENDER_FEATURES_FILE,allocator=context.temp_allocator)
    for c in ([]struct{text:string,later:render.Render_Features}{
        {"",{.Previews,.Debug,.Glass,.Decals}},
        {"glass\n",{.Previews,.Debug,.Decals}},
        {"decals\nglass\nunknown\n",{.Previews,.Debug}},
        {"previews\ndebug\n",{.Previews,.Debug,.Glass,.Decals}},
    }) {
        testing.expect(t,os.write_entire_file(file,c.text)==nil)
        testing.expectf(t,player_render_later(root)==c.later,"%q: %v",c.text,player_render_later(root))
    }
}

@(test)
player_reports_frame_numbers_after_the_initial_load :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    app:=new(App)
    for c in ([]struct {times:[]f64,want:string}{
        {nil,"no frames after startup"},
        {{18,19,3,24},"longest block 37.00 ms across 2 frames from frame 2"},
        {{1,23,3,23},"worst 23.00 ms at frame 3, 2 over 60 Hz budget"},
    }) {
        got:=player_run_summary(app,c.times,97,1+len(c.times))
        testing.expect(t,strings.contains(got,"first frame 97.00 ms") && strings.contains(got,c.want),got)
    }
    _,ok:=player_options({"--frames","9223372036854775807"})
    testing.expect(t,!ok)
}
