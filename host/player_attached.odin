package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "mirai:platform"

// The reader can stay blocked until the process exits. It owns no reference
// to the application or its textures. EOF ends every attached player.
@(private)
Player_Attached :: struct {
    reader:^thread.Thread,
    lock:sync.Mutex,
    closed:bool,
    input:bool,
    pending:[65536]u8,
    count:int,
    pad:platform.Gamepad_State,
}

@(private)
attached_open :: proc(a:^Player_Attached,input:bool) -> bool {
    a.input=input
    a.reader=thread.create(proc(t:^thread.Thread) {
        a:=(^Player_Attached)(t.data)
        buffer:[4096]u8
        for {
            n,error:=os.read(os.stdin,buffer[:])
            sync.mutex_lock(&a.lock)
            defer sync.mutex_unlock(&a.lock)
            if n<=0 || error!=nil {a.closed=true;return}
            if !a.input {continue}
            // Never drop half a command or a release and leave a control held.
            if n>len(a.pending)-a.count {a.closed=true;return}
            a.count+=copy(a.pending[a.count:],buffer[:n])
        }
    })
    if a.reader==nil {return false}
    a.reader.data=a
    thread.start(a.reader)
    return true
}

@(private)
attached_frame :: proc(a:^Player_Attached,app:^App,s:^Player_Surface) -> bool {
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    if a.closed {return false}
    if !a.input {return true}
    end:=a.count
    for end>0 && a.pending[end-1]!='\n' {end-=1}
    text:=string(a.pending[:end])
    // One sample can connect, tap every button and move all axes.
    PAD_EVENTS :: 1+2*len(platform.Gamepad_Button)+len(platform.Gamepad_Axis)
    for line in strings.split_lines_iterator(&text) {
        surface_event(app,s,&a.pad,line)
        if platform.input_injection_room(app.platform)<=PAD_EVENTS+1 {end-=len(text);break}
    }
    player_gamepad_apply(app.platform,&a.pad)
    if end>0 {a.count=copy(a.pending[:],a.pending[end:a.count])}
    return true
}
