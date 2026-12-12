package multiplayer_editor

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:editor"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/subprocess"
import multiplayer "plugins:multiplayer/runtime"

// The server has no tile. Only the invitation travels back over its pipe.
Dedicated_Server :: struct {
    handle:subprocess.Process,
    output:editor.Process_Output,
    deadline:u64, // platform clock, ns
    library:u64,  // code_fingerprint of the library the server loaded (Build_State.sources)
}

@(private)
dedicated_command :: proc(s:^editor.Session,scene:string,port:int) -> []string {
    args:=make([dynamic]string,context.temp_allocator)
    append(&args,editor.engine_program_here(s,"mirai-player"),"--attached","--dedicated")
    append(&args,"--project",s.project_root,"--scene",scene,"--server",fmt.tprintf("%d",port),"--invite","lan")
    return args[:]
}

// The server places its players itself: a place Play from here asked does not reach it.
@(private)
dedicated_start :: proc(s:^editor.Session,n:^Net_Play) -> string {
    s.play_asked={}
    command:=dedicated_command(s,editor.play_copy_file(s,editor.PLAY_SCENE),n.port)
    if !os.is_file(command[0]) {return "The player program is missing"}
    child,error:=subprocess.start({command=command,working_dir=s.project_root},pipes=.Merged)
    if error!=nil {return "The dedicated server could not start"}
    n.server={handle=child,deadline=platform.clock_ns()+30_000_000_000,library=s.build.sources}
    return ""
}

// EOF lets the server notify clients before release forces a stalled child to exit.
@(private)
dedicated_close :: proc(server:^Dedicated_Server) {
    if server.handle.pid==0 {return}
    subprocess.stdin_close(&server.handle)
    _,_=subprocess.wait(&server.handle,100*time.Millisecond)
    subprocess.release(&server.handle)
    server^={}
}

@(private)
Dedicated_Read :: struct {
    n:^Net_Play,
    error:string,
}

// Only a whole line is an invitation, and no line that carries one reaches the console.
@(private)
dedicated_line :: proc(user:rawptr,line:string,whole:bool) {
    read:=(^Dedicated_Read)(user)
    if !strings.contains(line,multiplayer.INVITATION_PREFIX) {
        if line!="" {log.infof("server: %s",line)}
        return
    }
    if !whole || read.error!="" || !strings.has_prefix(line,multiplayer.INVITATION_PREFIX) {return}
    invite,error:=wire.invite_decode(line[len(multiplayer.INVITATION_PREFIX):])
    if error!=.None || int(invite.lan.port)!=read.n.port {
        read.error="Invalid dedicated server invitation"
        return
    }
    read.n.invite=invite.key
}

// What the server printed, its invitation, and why it is gone. Seen exited, all it printed is read.
@(private)
dedicated_poll :: proc(n:^Net_Play) -> string {
    server:=&n.server
    state,error:=subprocess.wait(&server.handle,0)
    read:=Dedicated_Read{n=n}
    editor.process_output_read(&server.handle,&server.output,&read,dedicated_line)
    if state.exited {return fmt.tprintf("The dedicated server exited with code %d",state.exit_code)}
    if read.error!="" {return read.error}
    if error!=nil && error!=os.General_Error.Timeout {return "Lost the dedicated server process"}
    if n.invite.secret==0 && platform.clock_ns()>=server.deadline {
        return "The dedicated server did not send an invitation within 30 seconds"
    }
    return ""
}

// The first client plays the Play scene the server read, whatever the
// document became since, on the library the server loaded.
@(private)
dedicated_first :: proc(s:^editor.Session,n:^Net_Play) -> string {
    b:=s.build
    if b.phase==.Running || b.reload || b.sources!=n.server.library {return "The code of the project changed while the dedicated server was starting"}
    if s.mode!=.Edit {return "The editor left Edit while the dedicated server was starting"}
    source:asset.Asset
    defer asset.asset_close(&source)
    if !editor.play_copy_open(s,&source) {return "The Play scene of the dedicated server could not be opened"}
    if !editor.play_start(s,players=1,snapshot=&source) {return "The first player could not start"}
    return ""
}

// Once the server listens, its first client; then the others.
@(private)
dedicated_update :: proc(s:^editor.Session,n:^Net_Play) -> bool {
    if error:=dedicated_poll(n);error!="" {
        net_play_stop(s)
        net_play_reason(s,n,error)
        return false
    }
    if n.phase==.Running {return true}
    if n.invite.secret==0 {return false}
    if error:=dedicated_first(s,n);error!="" {
        net_play_end(s,n,error)
        return false
    }
    if s.processes.count>0 {launch(s,n)} else {n.phase=.Running}
    return false
}
