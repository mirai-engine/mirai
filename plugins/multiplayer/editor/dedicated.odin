package multiplayer_editor

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:editor"
import "mirai:editor/history"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/subprocess"
import multiplayer "plugins:multiplayer/runtime"

// The server has no tile. Only the invitation travels back over its pipe.
Dedicated_Server :: struct {
    handle:subprocess.Process,
    deadline:u64, // platform clock, ns
    document:u64,
    line:[editor.PLAYER_PROCESS_LINE]u8,
    length:int,
}

@(private)
dedicated_command :: proc(s:^editor.Session,scene:string,port:int) -> []string {
    args:=make([dynamic]string,context.temp_allocator)
    append(&args,editor.engine_program_here(s,"mirai-player"),"--attached","--dedicated")
    if s.store.root!="" {append(&args,"--store",s.store.root)}
    append(&args,"--project",s.project_root,"--scene",scene,"--server",fmt.tprintf("%d",port),"--invite","lan")
    return args[:]
}

@(private)
dedicated_start :: proc(s:^editor.Session,n:^Net_Play) -> string {
    command:=dedicated_command(s,editor.play_copy_file(s,editor.PLAY_SCENE),n.port)
    if !os.is_file(command[0]) {return "The player program is missing"}
    child,error:=subprocess.start({command=command,working_dir=s.project_root},pipes=.Merged)
    if error!=nil {return "The dedicated server could not start"}
    n.server={handle=child,deadline=platform.clock_ns()+30_000_000_000,document=history.edits_scene_state(s.edits)}
    return ""
}

@(private)
dedicated_close :: proc(server:^Dedicated_Server) {
    if server.handle.pid==0 {return}
    subprocess.stdin_close(&server.handle)
    _,_=subprocess.wait(&server.handle,250*time.Millisecond)
    subprocess.release(&server.handle)
    server^={}
}

// Read complete lines only. A partial or oversized log line cannot become a readiness signal.
@(private)
dedicated_output :: proc(n:^Net_Play,bytes:[]u8) -> string {
    server:=&n.server
    for b in bytes {
        if b!='\n' {
            if server.length<len(server.line) {
                server.line[server.length]=b
                server.length+=1
            }
            continue
        }
        line:=strings.trim_right_space(string(server.line[:server.length]))
        server.length=0
        if !strings.has_prefix(line,multiplayer.INVITATION_PREFIX) {
            if line!="" {log.infof("server: %s",line)}
            continue
        }
        invite,error:=wire.invite_decode(line[len(multiplayer.INVITATION_PREFIX):])
        if error!=.None || int(invite.lan.port)!=n.port {return "Invalid dedicated server invitation"}
        n.invite=invite.key
    }
    return ""
}

@(private)
dedicated_poll :: proc(n:^Net_Play) -> string {
    server:=&n.server
    buffer:[4096]u8
    for {
        count,open:=subprocess.read(&server.handle,.Stdout,buffer[:])
        if error:=dedicated_output(n,buffer[:count]);error!="" {return error}
        if count<len(buffer) || !open {break}
    }
    state,error:=subprocess.wait(&server.handle,0)
    if state.exited {return fmt.tprintf("The dedicated server exited with code %d",state.exit_code)}
    if error!=nil && error!=os.General_Error.Timeout {return "Lost the dedicated server process"}
    if n.invite.secret==0 && platform.clock_ns()>=server.deadline {
        return "The dedicated server did not send an invitation within 30 seconds"
    }
    return ""
}

// The first client copies the same document as the server, once the server is listening.
@(private)
dedicated_update :: proc(s:^editor.Session,n:^Net_Play) -> bool {
    if error:=dedicated_poll(n);error!="" {
        net_play_stop(s)
        net_play_reason(s,n,error)
        return false
    }
    if n.phase==.Running {return true}
    if n.invite.secret==0 {return false}
    if s.mode!=.Edit || history.edits_scene_state(s.edits)!=n.server.document {
        net_play_end(s,n,"The scene changed while the dedicated server was starting")
        return false
    }
    if !editor.play_start(s) {
        net_play_end(s,n,"The first player could not start")
        return false
    }
    if s.processes.count>0 {launch(s,n)} else {n.phase=.Running}
    return false
}
