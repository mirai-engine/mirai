package editor

import "core:fmt"
import "core:log"
import "mirai:editor/api"

// What the editor offers besides its window: the agent API, the shared
// session and the prefab records of the document. The editor opens them with
// the arguments it was given, serves them once per frame between frames and
// closes them with itself.

// False when the API was asked for and did not open. Without it the registry
// of the methods opens all the same, listening on no port: the menus, the
// shortcuts and the buttons of the editor run its methods.
@(private)
services_open :: proc(s:^Session,options:Options,owner:^Editor_Window) -> (api_ok:bool) {
    api_ok=true
    manual:=options.headless && options.frames==0
    if st:=owner.api;st!=nil {
        if s.api==nil || !api.server_methods_reset(&st.server) {return false}
        s.api.state,owner.api=st,nil
        st.step_frames=0
        api_registrations(s,st)
        if st.refused>0 {
            fmt.eprintfln("mirai: %d methods did not register: %s",st.refused,st.refusal)
            return false
        }
        api_disk_baseline(s)
        if s.live==nil {api_port_file_refresh(s)}
    } else if options.no_api {
        if opened,problem:=api_open(s,0,false,listen=false);opened!=.None {
            fmt.eprintfln("mirai: the methods of the editor could not be registered, so its menus and shortcuts run nothing: %s",problem)
            api_ok=false
        }
    } else {
        port:=options.api_port>0?options.api_port:api.DEFAULT_PORT
        if options.api_port_any {port=0}
        opened,problem:=api_open(s,port,manual)
        if opened==.Server && options.api_port==0 && !options.api_port_any {
            log.warnf("the API port %d is taken: the system picks another",port)
            opened,problem=api_open(s,0,manual)
        }
        switch opened {
        case .None: fmt.eprintfln("mirai: API at 127.0.0.1:%d",api_port(s))
        case .Methods,.No_Storage: fmt.eprintfln("mirai: the agent API could not open: %s",problem)
        case .Server:
            fmt.eprintfln("mirai: the agent API could not open: %s",problem)
            api_open(s,0,false,listen=false)
        }
        api_ok=opened==.None
    }
    if options.share!=0 {
        collab_start_asked(s,.Host,max(options.share,0),"",options.name)
    } else if options.join!="" {
        collab_start_asked(s,.Guest,0,options.join=="-"?"":options.join,options.name)
    }
    return
}

@(private)
services_poll :: proc(s:^Session) {
    collab_update(s)
    // What the person asked for in the frame, then what the agents ask: one call at a time.
    commands_run(s)
    api_poll(s)
}

@(private)
services_close :: proc(s:^Session,owner:^Editor_Window) {
    collab_close(s)
    if st:=api_state(s);owner!=nil && st!=nil {
        // The reflected schema may have been rebuilt with this application's allocator.
        api_schema_free(st)
        owner.api,s.api.state=st,nil
    } else {api_close(s)}
    prefabs_free(s)
}
