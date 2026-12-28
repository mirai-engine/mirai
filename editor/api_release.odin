package editor

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import sdl "vendor:sdl3"
import "core:strings"
import "mirai:editor/api"
import "mirai:online"
import "mirai:project"
import "mirai:std/subprocess"

Api_Release_Params :: struct {
    server:string `mirai:"optional,label=Pinned host:port#key. Defaults to the last server, MIRAI_KAI_SERVER or the official server"`,
    visibility:string `mirai:"optional,label=Publish as public or private. Private on first publish unless requested"`,
    mode:string `mirai:"optional,label=Build mode: dev or release. Defaults to release for public and dev for private"`,
    target:string `mirai:"optional,label=Build all or a comma-separated list of desktop targets"`,
    shipped:string `mirai:"optional,label=Publish a previously shipped directory instead of building"`,
    additional:[online.Release_Target]string `mirai:"optional,label=Extra shipped directories in Linux, Windows and macOS order"`,
    play_service:string `mirai:"optional,label=Play service host and port"`,
    drop_targets:bool `mirai:"optional,label=Remove previously published platforms omitted from this update"`,
    allow_duplicate_name:bool `mirai:"optional,label=Publish a separate public game with the same name"`,
    release:string `mirai:"optional,label=Release ID for play or rollback. Play defaults to the head"`,
    install_root:string `mirai:"optional,label=Parent folder for installs and saves"`,
    no_launch:bool `mirai:"optional,label=Install and verify without launching"`,
}

Api_Release_Result :: struct {
    game_id,release_id,visibility,mode,action,server:string,
    can_play,update_needed:bool,
    releases:[]string,
    installed_dir,saves_dir,publisher,build_dir:string,
    download_bytes:[4]i64,
    published:[3]bool,
}

release_api_register :: proc(s:^Session,st:^Api_State) {
    for entry in ([]struct{name,summary:string,flags:api.Method_Flags}{
        {"release.status","Returns the local release and whether its inputs changed.",{.Read_Only}},
        {"release.build","Builds selected desktop games locally. Defaults to all.",{}},
        {"release.open_folder","Opens the local game builds folder.",{.As_User}},
        {"release.publish","Builds and publishes all desktop targets by default.",{.Destructive}},
        {"release.play","Verifies and installs a published game, then launches unless no_launch.",{.As_User}},
        {"release.rollback","Moves the game channel to the specified release.",{.Destructive}},
        {"release.list","Lists release IDs and the current channel head.",{.Read_Only}},
    }) {
        api_register(s,st,{name=entry.name,summary=entry.summary,flags=entry.flags,
            params=type_info_of(Api_Release_Params),result=type_info_of(Api_Release_Result),
            run=api_release})
    }
}

// The editor owns the workspace lock. Its direct child runs the same command as offline use.
api_release :: proc(s:^Session,call:^api.Call) {
    v:=release_view(s)
    if !s.has_project || v==nil || !collab_can_open(s) || watching(s) {
        api.call_fail(call,api.NOT_NOW,"Open a local project to manage game releases")
        return
    }
    st:=api_state(s)
    person:=st!=nil && st.person
    if !person && !call.can_wait {
        api.call_fail(call,api.INVALID_REQUEST,"Send release requests individually")
        return
    }
    if call.kept!=0 {
        if call.kept!=v.ticket {
            api.call_fail(call,api.SERVER_ERROR,"Release request interrupted. Check release.status.")
            return
        }
        call.waits=!release_finish(s,v,call)
        return
    }
    if v.process.pid!=0 {
        api.call_fail(call,api.NOT_NOW,"Wait for the game release operation to finish")
        return
    }
    p:=api.call_params(call,Api_Release_Params)
    verb:=strings.trim_prefix(call.method.name,"release.")
    if verb=="rollback" && len(p.release)!=32 {
        api.call_fail(call,api.INVALID_PARAMS,"Pass release from release.list")
        return
    }
    if verb=="open_folder" {
        dir:=game_build_folder(s.project_root)
        if !os.is_dir(dir) || !sdl.OpenURL(strings.clone_to_cstring(game_folder_url(dir),context.temp_allocator)) {
            api.call_fail(call,api.SERVER_ERROR,"Cannot open the game builds folder")
            return
        }
        api.call_result(call,Api_Release_Result).build_dir=strings.clone(dir,call.allocator)
        return
    }
    if verb=="build" || verb=="publish" || verb=="rollback" {
        if !collab_can_configure(s) || kai_job_holds_project(s) || s.settings_project.unsaved ||
           s.app!=nil && !files_flush(s,true) {
            api.call_fail(call,api.NOT_NOW,"Finish edits and leave Play or Live before building or publishing")
            return
        }
    }
    if p.mode!="" && p.mode!="dev" && p.mode!="release" {
        api.call_fail(call,api.INVALID_PARAMS,"mode must be dev or release")
        return
    }
    a:=context.temp_allocator
    tool:=project.path(s.engine_root,"bin","mirai"+project.EXECUTABLE_SUFFIX,allocator=a)
    command:=make([dynamic]string,a)
    if verb=="build" {
        if p^!=(Api_Release_Params{target=p.target,mode=p.mode}) {
            api.call_fail(call,api.INVALID_PARAMS,"release.build only accepts target and mode")
            return
        }
        append(&command,tool,"build","game",s.project_root)
        if p.target=="" {append(&command,"--target","all")}
        if p.mode=="release" {append(&command,"--release")}
    } else {
        append(&command,tool,"release",verb)
        if verb=="rollback" {append(&command,p.release)}
        append(&command,"--project",s.project_root)
        if verb=="publish" && p.mode!="" {append(&command,p.mode=="release"?"--release":"--dev")}
    }
    if s.store.root!="" {append(&command,"--store",s.store.root)}
    if p.server!="" {append(&command,"--server",p.server)}
    if p.visibility!="" {append(&command,"--visibility",p.visibility)}
    if p.target!="" {append(&command,"--target",p.target)}
    if p.shipped!="" {append(&command,"--shipped",p.shipped)}
    names:=online.RELEASE_TARGETS
    for dir,target in p.additional {
        if dir!="" {append(&command,"--shipped",fmt.tprintf("%s=%s",names[target],dir))}
    }
    if p.play_service!="" {append(&command,"--play-service",p.play_service)}
    if p.drop_targets {append(&command,"--drop-targets")}
    if p.allow_duplicate_name {append(&command,"--allow-duplicate-name")}
    if p.release!="" && verb!="rollback" {append(&command,"--release",p.release)}
    if p.install_root!="" {append(&command,"--install-root",p.install_root)}
    if p.no_launch {append(&command,"--no-launch")}
    child,e:=subprocess.start({command=command[:],working_dir=s.project_root},pipes=.Separate)
    if e!=nil {api.call_failf(call,api.SERVER_ERROR,"Cannot start %s: %v",tool,e);return}
    subprocess.stdin_close(&child)
    v.process,v.verb,v.person=child,verb,person
    v.used,v.errors,v.overflow=0,0,false
    v.ticket+=1
    if !person {call.kept,call.waits=v.ticket,true}
}

release_finish :: proc(s:^Session,v:^Release_View,call:^api.Call) -> bool {
    state,err:=subprocess.wait(&v.process,0)
    for stream in subprocess.Stream {
        buf,n:=v.output[:],&v.used
        if stream==.Stderr {buf,n=v.diagnostics[:],&v.errors}
        count,_:=subprocess.read(&v.process,stream,buf[n^:])
        n^+=count
        if n^==len(buf) {
            discard:[4096]u8
            for {
                more,_:=subprocess.read(&v.process,stream,discard[:])
                if more==0 {break}
                if stream==.Stdout {v.overflow=true}
            }
        }
    }
    if err==.Timeout {return false}
    subprocess.release(&v.process)
    editor_ui_wake(s)
    a:=context.temp_allocator
    if call!=nil {a=call.allocator}
    result:Api_Release_Result
    why:=""
    if v.verb=="build" || v.verb=="publish" {v.checked=false}
    if err!=nil || state.exit_code!=0 {
        why=strings.trim_space(string(v.diagnostics[:v.errors]))
        if why=="" {why=fmt.tprintf("Game release failed (%v, exit %d)",err,state.exit_code)}
    } else if v.verb=="build" {
        result.build_dir=project.path(s.project_root,".mirai","ship",allocator=a)
        result.action="Build"
    } else if v.overflow || json.unmarshal(v.output[:v.used],&result,allocator=a)!=nil {
        why="Invalid response from mirai release. Rebuild the CLI."
    }
    if why!="" {
        if call!=nil {api.call_fail(call,api.SERVER_ERROR,why)} else {notify(s,why)}
        return true
    }
    release_view_update(v,result)
    if v.verb=="status" || v.verb=="build" {
        v.built=os.is_dir(game_build_folder(s.project_root))
    }
    if v.person && v.verb=="build" {notify(s,"Selected builds are ready")}
    if v.person && v.verb=="list" && v.count==0 {notify(s,"No other releases yet")}
    if call!=nil {api.call_result(call,Api_Release_Result)^=result}
    return true
}

@(private)
game_build_folder :: proc(root:string) -> string {
    return project.path(root,".mirai","ship",allocator=context.temp_allocator)
}

@(private)
game_folder_url :: proc(path:string) -> string {
    a:=context.temp_allocator
    escaped,_:=strings.replace_all(net.percent_encode(path,a),"%2F","/",a)
    when ODIN_OS==.Windows {
        escaped,_=strings.replace_all(escaped,"%3A",":",a)
        if !strings.has_prefix(escaped,"/") {escaped=fmt.tprintf("/%s",escaped)}
    }
    return fmt.tprintf("file://%s",escaped)
}
