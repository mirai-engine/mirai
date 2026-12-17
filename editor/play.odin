package editor

import "mirai:core"
import "mirai:host"
import "mirai:platform"
import "mirai:ui"

play_paused :: proc "contextless" (s:^Session) -> bool {return s.mode==.Paused || s.mode==.Simulation_Paused}

// The game of the user is seen through its own camera: while it plays, and while play.step or
// play.record holds it paused, so that its interfaces take the pointer as the image shows them.
play_viewed :: proc "contextless" (s:^Session) -> bool {return s.mode==.Play || s.mode==.Paused && s.play_stepped}

// The editor shows the game of the user, playing or paused: the panels behave
// as in a game, and the chat opens only while it is paused.
play_shown :: proc "contextless" (s:^Session) -> bool {return s.mode==.Play || s.mode==.Paused}

play_release_input :: proc(s:^Session) {
    if s.mode!=.Play || s.play_input_released {return}
    s.play_input_released=true
    s.play_capture_click=false
    s.app.game_mouse_off=true
    platform.window_set_relative_mouse(s.app.platform,false)
}

play_chat_set :: proc(s:^Session,open:bool) {
    if s.ai==nil || !play_shown(s) {return}
    open:=open && s.mode==.Paused
    ai_chat_show(s.ai,open)
    if s.play_chat_open==open {return}
    s.play_chat_open=open
    l:=&s.gui.layout
    if open {
        s.play_chat_input_released,s.play_input_released=s.play_input_released,true
        s.play_chat_over_profiler=l.left_open && library_tab_shown(s)==.Profiler
        library_select(s,.Ai)
    } else {
        // The Profiler the chat opened over comes back; else the panel folds.
        if s.play_chat_over_profiler {l.library_tab=.Profiler} else {l.left_open=false}
        s.play_chat_over_profiler=false
        ai_chat_focus(s.ai,false)
        if s.gui.ctx!=nil {s.gui.ctx.edit={};ui.popup_close(s.gui.ctx)}
        s.play_input_released=s.play_chat_input_released
        s.play_capture_click=false
    }
}

// The click that recaptures the scene never reaches the game; Tab toggles the chat while it is paused.
play_input_update :: proc(s:^Session) {
    app,g:=s.app,s.gui
    frame:=platform.input_frame(app.platform)
    app.game_mouse_off=true
    if simulating(s) || s.mode==.Watch {
        app.game_input_blocked=true
        if s.mode==.Watch {_=platform.input_tick_take(app.platform)}
        return
    }
    if s.mode==.Play || s.mode==.Paused {
        if s.mode==.Paused && .Tab in frame.keys_pressed && app.ui_input.modifiers=={} && s.gui.modal==.None && s.gui.ctx!=nil && !s.gui.ctx.modal_open && s.gui.ctx.popup.count==0 {
            play_chat_set(s,!s.play_chat_open)
            app.ui_input.keys_pressed-={.Tab}
            app.ui_input.keys_repeated-={.Tab}
        } else if s.ai!=nil && ai_chat_open(s.ai)!=s.play_chat_open {play_chat_set(s,ai_chat_open(s.ai))}
    }
    app.game_input_blocked=s.mode!=.Play && !s.viewport.hovered
    if s.mode!=.Play {
        app.game_input_blocked=app.game_input_blocked || s.play_chat_open
        // What the mouse and the keys do while the game is paused is for the
        // editor: a game that resumes does not get it all in its first tick.
        if s.mode==.Paused {_=platform.input_tick_take(app.platform)}
        return
    }
    interrupted:=platform.mouse_capture_blocked(frame.window)
    if .F1 in frame.keys_pressed || frame.window.mouse_interrupted ||
       interrupted && s.play_capture_click {
        play_release_input(s)
    }
    if s.play_capture_click && frame.mouse_down=={} {
        host.app_mouse_discard(app)
        s.play_capture_click=false
    }
    if s.play_input_released && !s.play_chat_open && !player_processes_captured(s) && !interrupted &&
       .F1 not_in frame.keys_pressed && .Left in frame.mouse_pressed && frame.mouse_inside &&
       g.modal==.None && g.ctx!=nil && g.ctx.popup.count==0 && g.ctx.edit.id==0 {
        point:=app.ui_input.pointer/(app.ui_input.scale>0?app.ui_input.scale:f32(1))
        over_panel:=false
        panels:=[?]ui.Rect{g.rects.bar,g.rects.left,g.rects.right,g.rects.bottom}
        for rect in panels {
            if ui.rect_contains(rect,point) {over_panel=true;break}
        }
        if !over_panel && play_scene_contains(app,frame.mouse_position) &&
           player_process_at(s,point)==0 {
            s.play_input_released=false
            s.play_capture_click=true
        }
    }
    app.game_input_blocked=s.play_input_released || s.play_capture_click
    app.game_mouse_off=s.play_input_released
    if app.game_input_blocked {platform.input_tick_discard_keyboard_mouse(app.platform)}
}

// The Tab of a game that has the keys, in Play with the input on its view, is
// its own: it does not move the focus of the editor's panels. With the input
// released (F1, the chat) the panel that has the focus keeps it.
play_tab_take :: proc(s:^Session) {
    if s.mode!=.Play || s.app.game_input_blocked {return}
    s.app.ui_input.keys_down-={.Tab}
    s.app.ui_input.keys_pressed-={.Tab}
    s.app.ui_input.keys_repeated-={.Tab}
}

// Resuming plays on from the newest frame the game played; with here, from
// the frame its history went back to, dropping the frames after it. stepped:
// play.step keeps the game view. A user pause starts the free camera there once,
// even when switching from play.step or a view held by camera.set.
play_pause :: proc(s:^Session,paused:bool,here:=false,stepped:=false) {
    if paused && !stepped && play_viewed(s) {
        if game:=core.world_storage_of(shown_world(s),core.View);game!=nil && game.camera!=core.NONE {
            s.paused_view=game^
        }
        viewport_pause(s,s.paused_view)
    }
    s.play_stepped=paused && stepped
    // A pause or resume of the user gives the view back to the game: no camera.set holds it past them.
    if !stepped {s.play_camera_held=false}
    if !playing(s) {return}
    r:=run_find(s,0)
    if paused && (s.mode==.Play || s.mode==.Simulate) {
        platform.window_set_relative_mouse(s.app.platform,false)
        s.mode=simulating(s)?.Simulation_Paused:.Paused
        if r!=nil && r.history!=nil {r.history.held=true}
    } else if !paused && play_paused(s) {
        s.paused_view={}
        play_chat_set(s,false)
        if r!=nil {history_resume(s,r,here)}
        s.mode=simulating(s)?.Simulate:.Play
    }
}

// The editor holds the pointer, and shows its own cursor, unless the game has
// the input and the pointer is on the scene it draws: on the bars, off the
// window, out of Play, paused or with the input released, the editor's.
editor_holds_pointer :: proc(s:^Session) -> bool {
    app:=s.app
    if app.game_input_blocked || app.game_mouse_off {return true}
    frame:=platform.input_frame(app.platform)
    if !frame.mouse_inside {return true}
    return !play_scene_contains(app,frame.mouse_position)
}

@(private)
play_scene_contains :: proc "contextless" (app:^host.App,point:[2]f32) -> bool {
    scene:=host.app_scene_points(app)
    return scene.z<=0 || scene.w<=0 || ui.rect_contains({scene.x,scene.y,scene.z,scene.w},point)
}
