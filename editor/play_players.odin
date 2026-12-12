package editor

import "core:fmt"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:host"
import "mirai:platform"
import "mirai:ui"

// While a game with several local players plays: the number of each view
// and the one with the input outlined. The click that gives the input back
// to the game gives it to the player under it.
@(step="ui",after="editor_panels")
play_players_overlay :: proc(s:^Session) {
    if !playing(s) || simulating(s) || !s.gui.begun {return}
    w:=shown_world(s)
    control:=core.world_storage_of(w,input.Seats)
    requests:=core.world_storage_of(w,input.Seat_Requests)
    if control==nil || requests==nil {return}
    n:=control.local_count
    if n<2 {return}
    ctx:=s.gui.ctx
    frame:=platform.input_frame(s.app.platform)
    point:=s.app.ui_input.pointer/(s.app.ui_input.scale>0?s.app.ui_input.scale:f32(1))
    clicked:=s.play_capture_click && .Left in frame.mouse_pressed
    for index in 0..<n {
        pixels:=host.app_player_rect(s.app,index,n)
        density:=max(s.app.density,0.01)
        tile:=[4]f32{f32(pixels.x),f32(pixels.y),f32(pixels.z),f32(pixels.w)}/density
        top:=max(tile.y,s.gui.rects.bar.h)
        rect:=ui.Rect{tile.x,top,tile.z,tile.y+tile.w-top}
        if clicked && ui.rect_contains(rect,point) {input.focus(requests,index)}
        focused:=index==control.focus
        if focused && !s.play_input_released {ui.draw_rect_lines(ctx,rect,2,ui.tone(ctx,"accent"))}
        if ui.box(ctx,{width=ui.FIT,height=ui.FIT,padding={7,4,7,4},float={to=.Surface,offset={rect.x+rect.w-38,rect.y+8},layer=ui.LAYER_PANEL},fill=ui.tone(ctx,"panel"),radius=ui.metric(ctx,"radius_control")}) {
            ui.label(ctx,fmt.tprintf("P%d",index+1),ui.metric(ctx,"font_small"),focused?ui.tone(ctx,"accent"):ui.tone(ctx,"text_muted"))
        }
    }
}

Play_Device :: enum u8 {Automatic,Keyboard_Mouse,Gamepad_1,Gamepad_2,Gamepad_3,Gamepad_4}

#assert(PLAYER_PROCESSES==platform.GAMEPAD_CAPACITY)

// Explicit choices reserve physical slots even while unplugged. Allocate
// the remaining numbers in order so unplugging never moves another player's pad.
@(private)
play_gamepad_sources :: proc "contextless" (choices:[PLAYER_PROCESSES]Play_Device,count:int) -> (sources:host.Gamepad_Sources) {
    used:[platform.GAMEPAD_CAPACITY]bool
    choices:=choices
    visible:=choices[:clamp(count,0,len(choices))]
    for choice,i in visible {
        index:=int(choice)-int(Play_Device.Gamepad_1)
        if index<0 || index>=len(used) || used[index] {continue}
        sources[i],used[index]=u8(index+1),true
    }
    for choice,i in visible {
        if choice!=.Automatic {continue}
        for taken,k in used {
            if !taken {sources[i],used[k]=u8(k+1),true;break}
        }
    }
    return
}

@(private)
play_device_set :: proc(players:^Play_Players,slot:int,choice:Play_Device) {
    if choice>=.Gamepad_1 {
        for &other in players.devices {if other==choice {other=.Automatic}}
    }
    players.devices[slot]=choice
}

play_devices_menu :: proc(s:^Session,count:int) {
    ctx:=s.gui.ctx
    options:=[len(Play_Device)]string{0="Automatic",1="Keyboard / mouse"}
    for i in 0..<platform.GAMEPAD_CAPACITY {
        pad:platform.Gamepad_State
        if s.app!=nil && s.app.platform!=nil {pad=platform.input_frame(s.app.platform).gamepads[i]}
        name:=pad.connected?fmt.tprintf("%v",pad.family):"offline"
        options[int(Play_Device.Gamepad_1)+i]=fmt.tprintf("Gamepad %d (%s)",i+1,name)
    }
    ui.menu_header(ctx,"Input")
    for i in 0..<clamp(count,0,PLAYER_PROCESSES) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(30),padding={6,2,6,2},gap=8,align_y=.Center}) {
            ui.label(ctx,fmt.tprintf("P%d",i+1),ui.metric(ctx,"font_small"),ui.tone(ctx,"text"))
            selected:=int(s.play_players.devices[i])
            if ui.dropdown(ctx,ui.id(ctx,"run_device",i+1),{list=options[:]},&selected,{width=180}) {
                play_device_set(s.play_players,i,Play_Device(selected))
            }
        }
    }
}

// Only the user Play sees physical devices. A process gets its own sample
// before focus is considered, and its controller is removed from local input.
@(private)
play_gamepads :: proc(s:^Session) -> (local:host.Gamepad_Sources) {
    players:=s.play_players!=nil?s.play_players^:PLAY_PLAYERS_DEFAULT
    p:=s.processes
    // The seats the game of the user was made with (a guest has one); the menu's before it.
    count:=players.players
    if p!=nil && p.count>0 {count=player_tile_count(p)} else if r:=run_find(s,0);r!=nil {
        if seats:=core.world_storage_read_of(core.world_read(run_ref(s,r)),input.Run_Players);seats.ptr!=nil {count=seats.count}
    }
    local=play_gamepad_sources(players.devices,count)
    if p!=nil && p.count>0 {
        for &process,i in p.processes[:p.count] {
            slot:=p.first+i
            if process.ready && process.handle.pid!=0 {
                pad:platform.Gamepad_State
                if source:=local[slot];source!=0 {pad=platform.input_frame(s.app.platform).gamepads[source-1]}
                player_gamepad_send(&process,pad)
            }
            local[slot]=0
        }
    } else if count==1 && players.devices[0]==.Automatic {
        // The ordinary one-player game accepts every controller, including numbered bindings.
        for &source,i in local {source=u8(i+1)}
    }
    return
}
