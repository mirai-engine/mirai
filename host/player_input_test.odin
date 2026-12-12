package host

import "core:testing"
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
