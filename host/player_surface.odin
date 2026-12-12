package host

import "core:fmt"
import "core:strconv"
import "core:strings"
import audio "mirai:audio"
import "mirai:platform"
import "mirai:rhi"

// A player whose image another process shows: the editor that opened it puts
// it in its viewport (--surface). Without a window it draws each frame into
// the next of SURFACE_RING shared textures and says on stdout which one is
// ready, in lines that start with SURFACE_PREFIX:
//
//   mirai-input                              the stdin reader is ready
//   mirai-surface <width> <height> <id>...  the textures; again after a resize
//   mirai-frame <index>                     the texture the last frame finished
//   mirai-relative <0|1>                    the game asks for the mouse relative or not
//
// Its input comes on stdin, one event a line, in points of its image:
//
//   key <key> <down> <repeat> | text <codepoint> | wheel <dx> <dy>
//   button <button> <down> <clicks> <x> <y> | motion <x> <y> <dx> <dy>
//   pad off | pad <family> <down> <pressed> <released> <six axes> (also --gamepad-stdin)
//   focus <0|1> | size <width> <height>   (pixels)
//
// It is heard only while it has the focus.
//
// The end of stdin ends the player: the one that showed it is gone.

SURFACE_RING :: 3
SURFACE_PREFIX :: "mirai-"
SURFACE_FORMAT :: rhi.Format.BGRA8_Srgb // the UI samples it as the colors of the screen

@(private)
Player_Surface :: struct {
    textures:[SURFACE_RING]rhi.Texture,
    shared:[SURFACE_RING]rhi.Shared_Texture,
    next:int,
    size:[2]i32,         // pixels of the textures
    density:f32,
    relative,announced:bool,
}

@(private)
surface_textures_free :: proc(app:^App,s:^Player_Surface) {
    if app.device!=nil {rhi.device_wait_idle(app.device)}
    for &texture in s.textures {
        if texture!=0 {rhi.texture_destroy(app.device,texture)}
        texture=0
    }
    app.output=0
}

// The ring the size of the drawable, and its line.
@(private)
surface_textures :: proc(app:^App,s:^Player_Surface,size:[2]i32) -> bool {
    surface_textures_free(app,s)
    if app.device==nil || size.x<=0 || size.y<=0 {return false}
    for i in 0..<SURFACE_RING {
        s.textures[i],s.shared[i]=rhi.texture_create_shared(app.device,{width=u32(size.x),height=u32(size.y),format=SURFACE_FORMAT,usage={.Color_Target,.Sampled},name="surface"})
        if s.textures[i]==0 {
            fmt.eprintfln("mirai: %s",rhi.device_error(app.device))
            return false
        }
    }
    s.size,s.next,s.announced=size,0,false
    return true
}

@(private)
surface_frame_begin :: proc(app:^App,s:^Player_Surface) {
    if !s.announced {
        line:=strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&line,"%ssurface %d %d",SURFACE_PREFIX,s.size.x,s.size.y)
        for id in s.shared {fmt.sbprintf(&line," %d",u64(id))}
        fmt.println(strings.to_string(line))
        s.announced=true
    }
    app.output=s.textures[s.next]
}

// After it: the texture is ready once the GPU is done with it.
@(private)
surface_frame_end :: proc(app:^App,s:^Player_Surface) {
    if app.output==0 {return}
    rhi.device_wait_idle(app.device)
    fmt.printfln("%sframe %d",SURFACE_PREFIX,s.next)
    s.next=(s.next+1)%SURFACE_RING
    if relative:=platform.window_relative_mouse(app.platform);relative!=s.relative {
        s.relative=relative
        fmt.printfln("%srelative %d",SURFACE_PREFIX,relative?1:0)
    }
    // A resize takes effect once the drawable has the new size.
    if app.drawable!=s.size && app.drawable.x>0 && app.drawable.y>0 {
        if !surface_textures(app,s,app.drawable) {app.quit=true}
    }
}

@(private)
surface_event :: proc(app:^App,s:^Player_Surface,pad:^platform.Gamepad_State,line:string) {
    parts:[5+len(platform.Gamepad_Axis)]string
    rest,count:=line,0
    for word in strings.fields_iterator(&rest) {
        if count==len(parts) {return}
        parts[count]=word
        count+=1
    }
    fields:=parts[:count]
    if len(fields)==0 {return}
    if fields[0]=="pad" {
        if next,ok:=player_gamepad_read(fields);ok {
            if next.connected {
                next.pressed+=pad.pressed
                next.released+=pad.released
            }
            pad^=next
        }
        return
    }
    if s==nil {return}
    number :: proc(fields:[]string,i:int) -> f32 {
        if i>=len(fields) {return 0}
        value,_:=strconv.parse_f32(fields[i])
        return value
    }
    p:=app.platform
    switch fields[0] {
    case "key":
        key:=int(number(fields,1))
        if key<0 || key>int(max(platform.Key)) {return}
        _=platform.input_inject(p,platform.Key_Event{key=platform.Key(key),down=number(fields,2)!=0,repeat=number(fields,3)!=0})
    case "text":
        _=platform.input_inject(p,platform.Text_Event{codepoint=rune(number(fields,1))})
    case "button":
        button:=int(number(fields,1))
        if button<0 || button>int(max(platform.Mouse_Button)) {return}
        _=platform.input_inject(p,platform.Mouse_Button_Event{button=platform.Mouse_Button(button),down=number(fields,2)!=0,clicks=u8(number(fields,3)),position={number(fields,4),number(fields,5)}})
    case "motion":
        _=platform.input_inject(p,platform.Mouse_Motion_Event{position={number(fields,1),number(fields,2)},delta={number(fields,3),number(fields,4)}})
    case "wheel":
        _=platform.input_inject(p,platform.Mouse_Wheel_Event{delta={number(fields,1),number(fields,2)}})
    case "focus":
        focused:=number(fields,1)!=0
        _=platform.input_inject(p,platform.Window_Event{kind=focused?.Focus_Gained:.Focus_Lost})
        if !focused {_=platform.input_inject(p,platform.Window_Event{kind=.Mouse_Left})}
        // Only the player with the focus is heard: the others would sound at once.
        if app.mixer!=nil {_=audio.bus_set_mute(app.mixer,audio.BUS_MASTER,!focused)}
    case "size":
        size:=[2]i32{i32(number(fields,1)),i32(number(fields,2))}
        if size.x<=0 || size.y<=0 || size==s.size {return}
        density:=s.density>0?s.density:1
        platform.window_set_size(p,{max(i32(f32(size.x)/density+0.5),1),max(i32(f32(size.y)/density+0.5),1)})
    }
}

// One whole sample on change. A tap can begin and end between editor frames.
player_gamepad_line :: proc(buffer:[]u8,g:platform.Gamepad_State) -> string {
    if !g.connected {return "pad off\n"}
    a:=g.axes
    return fmt.bprintf(buffer,"pad %d %d %d %d %g %g %g %g %g %g\n",
        int(g.family),transmute(u32)g.down,transmute(u32)g.pressed,transmute(u32)g.released,
        a[.Left_X],a[.Left_Y],a[.Right_X],a[.Right_Y],a[.Left_Trigger],a[.Right_Trigger])
}

@(private)
player_gamepad_read :: proc(fields:[]string) -> (g:platform.Gamepad_State,ok:bool) {
    if len(fields)==2 && fields[1]=="off" {return {},true}
    if len(fields)!=5+len(platform.Gamepad_Axis) {return {},false}
    family:=strconv.parse_int(fields[1],10) or_return
    if family<0 || family>int(max(platform.Gamepad_Family)) {return {},false}
    g.connected,g.family=true,platform.Gamepad_Family(family)
    for buttons,i in ([3]^platform.Gamepad_Buttons{&g.down,&g.pressed,&g.released}) {
        mask:=strconv.parse_int(fields[2+i],10) or_return
        if mask<0 || mask>=1<<len(platform.Gamepad_Button) {return {},false}
        buttons^=transmute(platform.Gamepad_Buttons)u32(mask)
    }
    for axis in platform.Gamepad_Axis {
        value:=strconv.parse_f32(fields[5+int(axis)]) or_return
        if !(abs(value)<=1) {return {},false}
        g.axes[axis]=value
    }
    return g,true
}

// The child sees a single local controller. Reconcile with the last frame so
// a full injection queue delays a release instead of losing it.
@(private)
player_gamepad_apply :: proc(p:^platform.Platform,g:^platform.Gamepad_State) {
    last:=platform.input_frame(p).gamepads[0]
    if last.connected!=g.connected || g.connected && last.family!=g.family {
        _=platform.input_inject(p,platform.Gamepad_Device_Event{connected=g.connected,family=g.family})
    }
    if !g.connected {return}
    for button in platform.Gamepad_Button {
        down:=button in g.down
        if down==(button in last.down) {
            if button not_in g.pressed || button not_in g.released {continue}
            _=platform.input_inject(p,platform.Gamepad_Button_Event{button=button,down=!down})
        }
        _=platform.input_inject(p,platform.Gamepad_Button_Event{button=button,down=down})
    }
    g.pressed,g.released={},{}
    for axis in platform.Gamepad_Axis {
        if last.axes[axis]!=g.axes[axis] {
            _=platform.input_inject(p,platform.Gamepad_Axis_Event{axis=axis,value=g.axes[axis]})
        }
    }
}
