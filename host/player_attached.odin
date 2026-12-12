package host

import "core:bytes"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "mirai:platform"

@(private)
ATTACHED_LINE :: 4096 // bytes; no command is this long

// The reader can stay blocked until the process exits. It owns no reference
// to the application or its textures. EOF ends every attached player. While
// pending is full the reader waits for the frame to take lines, so the pipe
// fills and its writer retries from the editor's bounded queue.
@(private)
Player_Attached :: struct {
    reader:^thread.Thread,
    lock:sync.Mutex,
    room:sync.Cond, // the frame took lines
    closed:bool,
    input:bool,
    skipping:bool, // a line grew past ATTACHED_LINE: the reader drops it up to its newline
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
            if n<=0 || error!=nil {
                sync.mutex_lock(&a.lock)
                a.closed=true
                sync.mutex_unlock(&a.lock)
                return
            }
            attached_take(a,buffer[:n])
        }
    })
    if a.reader==nil {return false}
    a.reader.data=a
    thread.start(a.reader)
    return true
}

// What the reader read, once pending has room for it.
@(private)
attached_take :: proc(a:^Player_Attached,data:[]u8) {
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    if !a.input {return}
    data:=data
    for {
        if a.skipping {
            newline:=bytes.index_byte(data,'\n')
            if newline<0 {data=nil} else {data,a.skipping=data[newline+1:],false}
        }
        if len(data)<=len(a.pending)-a.count {break}
        sync.cond_wait(&a.room,&a.lock)
    }
    a.count+=copy(a.pending[a.count:],data)
}

@(private)
attached_frame :: proc(a:^Player_Attached,app:^App,s:^Player_Surface) -> bool {
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    if a.closed {return false}
    if !a.input {return true}
    defer sync.cond_signal(&a.room)
    end:=a.count
    for end>0 && a.pending[end-1]!='\n' {end-=1}
    // Longer than any command: hostile input, not a line to wait for.
    if a.count-end>ATTACHED_LINE {a.count,a.skipping=end,true}
    text:=string(a.pending[:end])
    // One sample can connect, tap every button and move all axes.
    PAD_EVENTS :: 1+2*len(platform.Gamepad_Button)+len(platform.Gamepad_Axis)
    for line in strings.split_lines_iterator(&text) {
        if len(line)<=ATTACHED_LINE {surface_event(app,s,&a.pad,line)}
        if platform.input_injection_room(app.platform)<=PAD_EVENTS+1 {end-=len(text);break}
    }
    player_gamepad_apply(app.platform,&a.pad)
    if end>0 {a.count=copy(a.pending[:],a.pending[end:a.count])}
    return true
}
