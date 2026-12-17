package host

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:core"
import "mirai:platform"
import "mirai:ui"

// A shipped game's menu is driven from the script: keys and buttons reach the
// UI, and the pointer stays where the script left it so a release lands on the
// widget that was pressed.
@(test)
the_script_of_the_player_drives_the_ui :: proc(t:^testing.T) {
    script:=new(Player_Script,context.temp_allocator)
    line,parsed:=player_script_parse("# a menu\n3 3 Enter\n5 5 pointer:120.5,40 mouse:Left\n9 9 pointer:7,8\n",script)
    testing.expectf(t,parsed,"line %d",line)

    pressed:=player_script_input(script,3)
    held:=ui.Input{pointer_absent=true}
    player_script_ui(&held,pressed,{},false)
    testing.expect(t,.Enter in held.keys_pressed && .Enter in held.keys_down && .Enter in held.keys_repeated)
    testing.expect(t,held.pointer_absent,"no pointer until the script places one")

    for c in ([]struct{frame:int,pointer:[2]f32,points:bool}{
        {4,{},false},
        {5,{120.5,40},true},
        {6,{120.5,40},true},
        {9,{7,8},true},
        {100,{7,8},true},
    }) {
        pointer,points:=player_script_pointer(script,c.frame)
        testing.expectf(t,pointer==c.pointer && points==c.points,"frame %d: %v %v",c.frame,pointer,points)
    }

    click:=ui.Input{pointer_absent=true,keys_down={.Tab}}
    pointer,points:=player_script_pointer(script,5)
    player_script_ui(&click,player_script_input(script,5),pointer,points)
    testing.expect(t,.Left in click.pressed && .Left in click.down)
    testing.expect_value(t,click.clicks,u8(1))
    testing.expect_value(t,click.pointer,[2]f32{120.5,40})
    testing.expect(t,!click.pointer_absent)
    testing.expect(t,.Tab in click.keys_down,"what the devices gave stays")

    release:=ui.Input{}
    pointer,points=player_script_pointer(script,6)
    player_script_ui(&release,player_script_input(script,6),pointer,points)
    testing.expect(t,.Left in release.released && release.pointer==[2]f32{120.5,40})

    for wrong in ([]string{"1 1 pointer:1","1 1 pointer:a,2","1 1 pointer:nan,2","1 1 pointer:1,inf"}) {
        _,valid:=player_script_parse(wrong,script)
        testing.expectf(t,!valid,"'%s' is not a line",wrong)
    }
}

@(test)
paced_script_plays_every_tap_during_catch_up :: proc(t:^testing.T) {
    script:=new(Player_Script,context.temp_allocator)
    _,parsed:=player_script_parse("10 11 S look:2,0\n12 12 E mouse:Left pointer:21,38\n13 15 W\n",script)
    if !testing.expect(t,parsed) {return}
    frame:=Frame_Script{clocked=script,at=10,input=player_script_input(script,10)}
    tick:=core.Input{keys_down={.A}}
    core.input_join(&tick,frame.input)
    for n in 1..=4 {
        input_settle(&tick)
        player_script_next(&frame,&tick,n)
        testing.expect(t,.A in tick.keys_down)
        testing.expect_value(t,.S in tick.keys_down,n==1)
        testing.expect_value(t,tick.mouse_delta.x,n==1 ? f32(2):0)
        testing.expect_value(t,.E in tick.keys_pressed,n==2)
        testing.expect_value(t,.E in tick.keys_released,n==3)
        testing.expect_value(t,.Left in tick.mouse_down,n==2)
        testing.expect_value(t,.Left in tick.mouse_released,n==3)
        testing.expect_value(t,.W in tick.keys_down,n>=3)
        if n>=2 {testing.expect_value(t,tick.mouse_position,[2]f32{21,38})}
    }
}

@(test)
a_player_takes_one_controller_from_its_editor_with_or_without_a_surface :: proc(t:^testing.T) {
    for embedded in ([2]bool{false,true}) {
        p,error:=platform.create({headless=true})
        if !testing.expect_value(t,error,platform.Error.None) {return}
        defer platform.destroy(p)
        app:=App{platform=p}
        surface:Player_Surface
        a:=Player_Attached{input=true}
        feed :: proc(a:^Player_Attached,line:string) {a.count+=copy(a.pending[a.count:],line)}
        step :: proc(t:^testing.T,a:^Player_Attached,app:^App,s:^Player_Surface) -> ^platform.Input_Frame {
            testing.expect(t,attached_frame(a,app,s))
            platform.frame_begin(app.platform)
            return platform.input_frame(app.platform)
        }
        s:=embedded?&surface:nil
        buffer:[256]u8
        pad:=platform.Gamepad_State{connected=true,family=.PlayStation,down={.South},pressed={.South}}
        pad.axes[.Left_X],pad.axes[.Right_Y],pad.axes[.Left_Trigger]=-0.75,0.5,1
        feed(&a,"key 0 1 0\nbutton 0 1 1 0 0\n")
        line:=player_gamepad_line(buffer[:],pad)
        feed(&a,line[:5])
        f:=step(t,&a,&app,s)
        testing.expect(t,!f.gamepads[0].connected && (.A in f.keys_down)==embedded)
        feed(&a,line[5:])
        step(t,&a,&app,s)
        testing.expect_value(t,f.gamepads[0],pad)
        testing.expect(t,f.device.gamepad && f.device.slot==0 && .Accept in ui_input_from_platform(f).pad)
        for other in f.gamepads[1:] {testing.expect(t,other=={})}
        feed(&a,"focus 0\npad 99 0 0 0 0 0 0 0 0 0\npad 1 0 0 0 nan 0 0 0 0 0\n")
        step(t,&a,&app,s)
        testing.expect(t,!f.mouse_inside && f.keys_down=={} && f.mouse_down=={} && f.gamepads[0].down=={.South})
        testing.expect(t,f.gamepads[0].pressed=={} && .South in platform.input_tick_take(p).gamepads[0].pressed)
        pad.pressed,pad.released={.East},{.East}
        feed(&a,player_gamepad_line(buffer[:],pad))
        step(t,&a,&app,s)
        testing.expect_value(t,f.gamepads[0],pad)
        feed(&a,player_gamepad_line(buffer[:],{}))
        step(t,&a,&app,s)
        testing.expect(t,!f.gamepads[0].connected && !f.device.gamepad && f.gamepads[0].axes=={})
        testing.expect(t,f.gamepads[0].down=={} && .South in f.gamepads[0].released)
        step(t,&a,&app,s)
        testing.expect(t,f.gamepads[0].released=={})
    }
}

// More input than pending holds arrives before the first frame reads any: the
// reader waits for room instead of ending the player, every key and the tap
// arrive in order, and a line longer than any command is dropped alone.
@(test)
an_attached_player_waits_for_room_instead_of_losing_input :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    app:=App{platform=p}
    surface:Player_Surface
    a:=new(Player_Attached,context.temp_allocator)
    a.input=true
    KEYS :: 4000 // lines before and after the long one
    Feed :: struct {a:^Player_Attached,stream:[]u8,done:bool}
    stream:=strings.builder_make(context.temp_allocator)
    for i in 0..<KEYS {strings.write_string(&stream,i%2==0?"key 0 1 0\n":"key 0 0 0\n")}
    for _ in 0..<70000 {strings.write_byte(&stream,'x')}
    strings.write_byte(&stream,'\n')
    buffer:[256]u8
    strings.write_string(&stream,player_gamepad_line(buffer[:],{connected=true,pressed={.South},released={.South}}))
    for i in 0..<KEYS {strings.write_string(&stream,i%2==0?"key 0 1 0\n":"key 0 0 0\n")}
    feed:=Feed{a=a,stream=stream.buf[:]}
    testing.expect(t,len(feed.stream)>2*len(a.pending))
    reader:=thread.create_and_start_with_poly_data(&feed,proc(f:^Feed) {
        for at:=0;at<len(f.stream);at+=4096 {attached_take(f.a,f.stream[at:min(at+4096,len(f.stream))])}
        sync.atomic_store(&f.done,true)
    })
    defer thread.destroy(reader)
    keys,downs:=0,0
    tapped:=false
    for _ in 0..<100000 {
        testing.expect(t,attached_frame(a,&app,&surface))
        platform.frame_begin(p)
        for event in platform.input_events(p) {
            if e,ok:=event.(platform.Key_Event);ok {
                testing.expect(t,e.key==.A && e.down==(keys%2==0))
                keys+=1
                if e.down {downs+=1}
            }
        }
        if .South in platform.input_frame(p).gamepads[0].pressed {tapped=true}
        sync.mutex_lock(&a.lock)
        empty:=a.count==0
        sync.mutex_unlock(&a.lock)
        if sync.atomic_load(&feed.done) && empty {break}
        time.sleep(10*time.Microsecond)
    }
    thread.join(reader)
    testing.expect_value(t,keys,2*KEYS)
    testing.expect_value(t,downs,KEYS)
    testing.expect(t,tapped,"the tap after the long line arrived")
    testing.expect(t,!a.closed && !a.skipping)
}
