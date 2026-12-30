package editor

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:core"
import "mirai:editor/api"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// A play scenario is a gameplay test written once as a file of the project
// and played again whenever: it plays a scene from its first tick, runs its
// steps in order as calls of the play methods with their params, and stops
// the game. Nothing but its steps advances the game, so the same file plays
// the same ticks every time.
//
//   {"scene": "scenes/main.scene", "start": {"players": 1}, "steps": [
//     {"name": "walk", "method": "play.step", "params": {"for": "1s", "keys": ["W"]}},
//     {"method": "play.check", "params": {"conditions": [...]}}]}
//
// A step fails when its call fails, when its result says passed false (the
// conditions of play.check) or when play.step with until runs out of ticks
// before they hold; the scenario ends at its first failed step. The params
// of each step are those of its method, checked against its schema before
// the game starts.

SCENARIO_FOLDER :: "tests/scenarios"
SCENARIO_EXTENSION :: ".mirai"
API_SCENARIO_STEPS :: 2048
API_SCENARIO_FILES :: 256
API_SCENARIO_FILE_BYTES :: 1<<20
API_SCENARIO_TEXT :: 512

Api_Play_Scenario_Params :: struct {
    capture_on_fail:bool `mirai:"optional,label=Save a game image on failure when possible"`,
    path:[API_PATH_BYTES]u8 `mirai:"optional,text,label=A scenario file or a folder of them (its .mirai files) absolute or under the project; empty: tests/scenarios"`,
    rollback:bool `mirai:"optional,label=Restore and replay each standalone fixed tick and fail on the first different World state"`,
    gpu_wait:int `mirai:"optional,min=0,max=3600,unit=s,label=Longest each step waits for the GPU work of other programs before it fails; 0: no limit"`,
    include_step_results:bool `mirai:"optional,label=Include full method results for passing steps; false omits them (keeping capture paths and full failing step results)"`,
}

// What play.scenario.run writes.
Api_Play_Scenario_Result :: struct {
    passed:bool `mirai:"label=Every scenario passed"`,
    total:int `mirai:"label=Scenarios it ran"`,
    failed:int `mirai:"label=Scenarios that failed"`,
    scenarios:[]Api_Scenario_Report `mirai:"label=One per file in the order of their names"`,
}
Api_Scenario_Report :: struct {
    evidence:Api_Scenario_Evidence `mirai:"optional,label=State at the first failed step"`,
    path:string `mirai:"label=The file: relative to the project when it is inside"`,
    scene:string `mirai:"label=The scene it played as the file names it; empty: the one open"`,
    steps:int `mirai:"label=Steps of the file"`,
    ran:[]Api_Scenario_Step `mirai:"label=The steps it ran in order up to the first that failed"`,
    passed:bool,
    failure:string `mirai:"label=What failed first and why; empty when it passed"`,
    tick:u64 `mirai:"label=The tick of the game when it stopped"`,
    rollback_ticks:u64 `mirai:"optional,label=Fixed ticks compared with a rollback replay"`,
}
Api_Scenario_Evidence :: struct {
    tick:u64,
    seconds:f64,
    step_index:int `mirai:"label=Zero-based index in steps"`,
    step_name:string,
    method:string,
    problems:[]Api_Play_History_Event `mirai:"label=Latest 16 active problems at the failure tick"`,
    peer:serial.Json `mirai:"optional,label=Selected network peer from play.network.status.run"`,
    recent_events:[]Api_Play_History_Event `mirai:"label=Latest 16 events in the last 60 ticks"`,
    entities:int `mirai:"label=Living entities"`,
    player_position:[]f32 `mirai:"optional,label=Focused body world position in meters (x y z)"`,
    camera_position:[]f32 `mirai:"optional,label=View position in meters (x y z)"`,
    capture_path:string `mirai:"optional,label=Image saved by capture_on_fail"`,
}
Api_Scenario_Step :: struct {
    name:string `mirai:"optional,label=The name the file gives it"`,
    method:string,
    result:serial.Json `mirai:"optional,label=What the method answered as it answers a call; omitted for passing steps unless include_step_results is true (capture keeps its path); always present for failing steps (null when the call failed)"`,
    passed:bool,
    tick:u64 `mirai:"label=The tick of the game after it"`,
    error:string `mirai:"label=Why the call failed; empty when it answered"`,
}

// A scenario file; the params of a step are those of its method.
Scenario :: struct {
    scene:string `mirai:"optional"`,
    start:serial.Json `mirai:"optional"`,
    network:struct {
        clients:int,
        dedicated:bool `mirai:"optional"`,
        latency_ms:int `mirai:"optional"`,
        jitter_ms:int `mirai:"optional"`,
        loss_percent:f64 `mirai:"optional"`,
    } `mirai:"optional"`,
    steps:[]Scenario_Step,
}
Scenario_Step :: struct {
    player:int `mirai:"transient"`,
    name:string `mirai:"optional"`,
    method:string,
    params:serial.Json `mirai:"optional"`,
}

@(private)
api_play_scenario_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="play.scenario.run",summary="Plays the scenarios of the project, gameplay tests written as files: each plays its scene from the first tick, runs its steps (calls of play.input, play.step, play.check, capture, the other play methods, and scene.write and scene.inspect with world Game) and stops; says per step whether it passed, at which tick and (on failure, capture path, or with include_step_results) what its method answered.",params=type_info_of(Api_Play_Scenario_Params),result=type_info_of(Api_Play_Scenario_Result),run=api_play_scenario_run})
}


// Reads the text of a scenario file; problem says what is wrong and where.
// The methods of its steps are checked by api_scenario_check.
@(private)
scenario_parse :: proc(text:string,allocator:=context.allocator) -> (sc:Scenario,problem:string) {
    if problem=serial.text_decode(text,&sc,allocator);problem!="" {return {},fmt.aprintf("the file: %s",problem,allocator=allocator)}
    if len(sc.steps)==0 {return {},`steps: give the steps in order, as [{"method": "play.step", "params": {"for": 60}}, {"method": "play.check", "params": {"conditions": [...]}}]`}
    if len(sc.steps)>API_SCENARIO_STEPS {return {},fmt.aprintf("steps: %d steps, and a scenario takes %d at most: split it into several files",len(sc.steps),API_SCENARIO_STEPS,allocator=allocator)}
    if n:=sc.network;n!={} || api.json_member(text,"network")!="" {
        if sc.start!="" {return {},"network replaces start: give only one"}
        if n.clients<1 || n.clients>=PLAYER_PROCESSES {return {},"network.clients must be 1 to 3"}
        if n.latency_ms<0 || n.latency_ms>500 {return {},"network.latency_ms must be 0 to 500 one way"}
        if n.jitter_ms<0 || n.jitter_ms>10000 {return {},"network.jitter_ms must be 0 to 10000"}
        if !(n.loss_percent>=0 && n.loss_percent<=100) {
            return {},"network.loss_percent must be 0 to 100"
        }
        sc.start=serial.Json(fmt.aprintf(`{{"players":%d,"online":%d,"ping_ms":%d}}`,
            n.dedicated?0:1,n.clients,n.latency_ms*2,allocator=allocator))
    }
    if sc.start=="" {sc.start="{}"}
    if !strings.has_prefix(string(sc.start),"{") {return {},"start: give the params of play.start as an object, as {\"players\": 1}"}
    for &step,i in sc.steps {
        if step.method=="" {return {},fmt.aprintf("steps[%d]: give its method, as \"method\": \"play.step\"",i,allocator=allocator)}
        if step.params=="" {step.params="{}"}
        if !strings.has_prefix(string(step.params),"{") {return {},fmt.aprintf("steps[%d]: params: give the params of %s as an object",i,step.method,allocator=allocator)}
    }
    return
}

// Whether a scenario may call a method; why not when it may not.
@(private)
scenario_method_refusal :: proc(name:string) -> string {
    switch {
    case name=="play.start" || name=="play.stop": return "the scenario starts the game before its steps and stops it after them: leave it out (start takes the params of play.start)"
    case strings.has_prefix(name,"play.scenario."): return "a scenario does not run scenarios"
    case !strings.has_prefix(name,"play.") && name!="capture" && name!="scene.write" && name!="scene.inspect": return "a scenario plays the game: its steps are play methods (play.input, play.step, play.check...), capture, and scene.write and scene.inspect with world Game"
    }
    return ""
}

// Checks every step names a method a scenario may call with params its
// schema takes, before the game starts; problem names the first that does not.
@(private)
api_scenario_check :: proc(server:^api.Server,sc:^Scenario,allocator:=context.allocator) -> (problem:string) {
    for &step,i in sc.steps {
        method:=api.method_find(server,step.method)
        if method==nil {return fmt.aprintf("steps[%d].method: %q is not a method of this editor; engine.describe lists them",i,step.method,allocator=allocator)}
        if refusal:=scenario_method_refusal(step.method);refusal!="" {return fmt.aprintf("steps[%d].method: %s: %s",i,step.method,refusal,allocator=allocator)}
        if world:[1]string;strings.has_prefix(step.method,"scene.") && (!api.object_values(allocator,string(step.params),{"world"},world[:]) || world[0]!=`"Game"`) {
            return fmt.aprintf(`steps[%d].params: a scenario plays the game: give %s "world": "Game"`,i,step.method,allocator=allocator)
        }
        mark:=base.arena_mark(&server.scratch)
        _,shaped,error,read:=api.params_read(server,method,string(step.params))
        if read && sc.network.clients>0 {
            step.player=scenario_player(shaped)
            if step.player<0 || step.player>sc.network.clients {
                base.arena_rewind(&server.scratch,mark)
                return fmt.aprintf("steps[%d].params.player: expected 0 to %d",i,sc.network.clients,allocator=allocator)
            }
        }
        base.arena_rewind(&server.scratch,mark)
        if !read {return fmt.aprintf("steps[%d].params: %s",i,error.message,allocator=allocator)}
        if method.params==serial.TYPE_NONE && !api.json_valid(allocator,string(step.params)) {return fmt.aprintf("steps[%d].params: not valid JSON",i,allocator=allocator)}
    }
    if start:=api.method_find(server,"play.start");start!=nil {
        mark:=base.arena_mark(&server.scratch)
        _,_,error,read:=api.params_read(server,start,string(sc.start))
        base.arena_rewind(&server.scratch,mark)
        if !read {return fmt.aprintf("start: %s",error.message,allocator=allocator)}
    }
    return ""
}

@(private)
scenario_player :: proc(params:string) -> int {
    player,_:=strconv.parse_int(api.json_member(params,"player"),10)
    return player
}

// Owner 0 is the interactive window. Negative IDs cannot belong to a turn.
// CLI scenarios need the same detached, tick-driven runs as a turn.
@(private)
api_play_owner :: proc(s:^Session,call:^api.Call) -> int {
    owner:=ai_task_of_call(s,call)
    if st:=api_state(s);owner==0 && st!=nil && st.network_scenario {return -1}
    return owner
}

// The scenario files path names: the file, or the files of a folder in the
// order of their names; problem says why there are none.
@(private)
scenario_files :: proc(root,path:string,allocator:=context.allocator) -> (files:[]string,problem:string) {
    given:=path
    if given=="" {
        if root=="" {return nil,"path: give the scenario file or folder; the editor has no project to look in"}
        given=SCENARIO_FOLDER
    }
    file,wrong:=api_file_path(root,given,allocator)
    if wrong!="" {return nil,wrong}
    if !os.is_dir(file) {
        if !os.is_file(file) {return nil,fmt.aprintf("%s is not there: write the scenario there, or give the path of one",file,allocator=allocator)}
        found:=make([]string,1,allocator)
        found[0]=file
        return found,""
    }
    entries,error:=os.read_all_directory_by_path(file,allocator)
    if error!=nil {return nil,fmt.aprintf("%s could not be read: %s",file,os.error_string(error),allocator=allocator)}
    list:=make([dynamic]string,allocator)
    for entry in entries {
        if entry.type!=.Directory && !base.name_hidden(entry.name) && strings.has_suffix(entry.name,SCENARIO_EXTENSION) {append(&list,project.path(file,entry.name,allocator=allocator))}
    }
    if len(list)==0 {return nil,fmt.aprintf("%s has no scenarios: write them as %s files there",file,SCENARIO_EXTENSION,allocator=allocator)}
    if len(list)>API_SCENARIO_FILES {return nil,fmt.aprintf("%s has %d scenarios and a call runs %d at most: run its files by parts",file,len(list),API_SCENARIO_FILES,allocator=allocator)}
    slice.sort(list[:])
    return list[:],""
}

@(private)
api_play_scenario_run :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Play_Scenario_Params)
    files,problem:=scenario_files(s.project_root,base.text_get(params.path[:]),call.allocator)
    if problem!="" {api.call_fail(call,api.INVALID_PARAMS,problem);return}
    st:=api_state(s)
    st.gpu_wait=time.Duration(params.gpu_wait)*time.Second
    defer st.gpu_wait=0
    result:=api.call_result(call,Api_Play_Scenario_Result)
    result.scenarios=make([]Api_Scenario_Report,len(files),call.allocator)
    for file,i in files {
        result.scenarios[i]=api_scenario_play(s,call,file,params)
        if !result.scenarios[i].passed {result.failed+=1}
    }
    result.passed,result.total=result.failed==0,len(files)
}

// Plays one scenario file; its report.
@(private)
api_scenario_play :: proc(s:^Session,call:^api.Call,file:string,
    params:^Api_Play_Scenario_Params) -> (report:Api_Scenario_Report) {
    server:=call.server
    report.path=file
    if root:=s.project_root;root!="" && strings.has_prefix(file,root) && len(file)>len(root) && file[len(root)]=='/' {report.path=file[len(root)+1:]}
    sc:Scenario
    text,read_error:=os.read_entire_file(file,call.allocator)
    switch {
    case read_error!=nil:
        report.failure=fmt.aprintf("the file could not be read: %s",os.error_string(read_error),allocator=call.allocator)
    case len(text)>API_SCENARIO_FILE_BYTES:
        report.failure=fmt.aprintf("the file has %d bytes and a scenario takes %d at most: split it",len(text),API_SCENARIO_FILE_BYTES,allocator=call.allocator)
    case:
        if sc,report.failure=scenario_parse(string(text),call.allocator);report.failure=="" {report.failure=api_scenario_check(server,&sc,call.allocator)}
    }
    report.scene,report.steps=sc.scene,len(sc.steps)
    if report.failure=="" {
        check:host.Rollback_Check
        report.ran,report.failure,report.tick=api_scenario_steps(
            s,call,&sc,params.rollback?&check:nil,params,&report)
        report.rollback_ticks=check.checked
        host.rollback_check_destroy(s.app,&check)
    }
    report.passed=report.failure==""
    return
}

// Runs a method of the API inside this call with params as JSON, answering
// into a writer of its own; what it answered, kept in buffer.
api_scenario_call :: proc(server:^api.Server,name,params:string,buffer:[]u8) -> (answer:string,error:api.Error,ok:bool) {
    method:=api.method_find(server,name)
    if method==nil {return "",{api.METHOD_NOT_FOUND,fmt.tprintf("%s is not a method of this editor",name),""},false}
    w:serial.Writer
    serial.writer_init_fixed(&w,buffer)
    mark:=base.arena_mark(&server.scratch)
    error,ok=api.method_execute(server,method,params,&w)
    error.message=strings.clone(error.message,context.temp_allocator)
    base.arena_rewind(&server.scratch,mark)
    server.image=""
    return string(serial.writer_bytes(&w)),error,ok
}

// Whether a step whose method answered held: not when its answer says passed
// false (the conditions of play.check), nor when play.step with until ran out
// of its ticks before they hold, nor when a drive ended without arriving; why not.
@(private)
scenario_step_held :: proc(params,answer:string) -> (held:bool,why:string) {
    values:[4]string
    api.object_values(context.temp_allocator,answer,{"passed","met","drive","failure"},values[:])
    detail,_:=api.json_string(values[3])
    asked:[2]string
    api.object_values(context.temp_allocator,params,{"until","drive"},asked[:])
    switch {
    case values[0]=="false": return false,detail if detail!="" else "did not hold"
    case asked[1]!="":
        if !api_drive_held(values[2]) {return false,fmt.tprintf("the drive did not arrive: %s",values[2])}
    case asked[0]!="" && values[1]=="false":
        if detail!="" {return false,fmt.tprintf("timed out: %s",detail)}
        return false,"until did not hold within its ticks"
    }
    return true,""
}

// Result kept for a scenario step: full when asked or when it failed,
// {"path":...} for a passing capture, and omitted ("") for other passing steps.
@(private)
scenario_step_result :: proc(method,answer:string,passed,answered,include_step_results:bool,allocator:=context.allocator) -> serial.Json {
    if !answered {return "null"}
    if include_step_results || !passed {return serial.Json(strings.clone(answer,allocator))}
    if method=="capture" {
        path:[1]string
        if api.object_values(context.temp_allocator,answer,{"path"},path[:]) && path[0]!="" {
            return serial.Json(fmt.aprintf(`{{"path":%s}}`,path[0],allocator=allocator))
        }
    }
    return ""
}

@(private)
scenario_problem :: proc(
    h:^Run_History,w:core.World_Ref,p:^core.Problem,tick:u64,
) -> History_Event {
    if h!=nil {
        for i:=h.event_count-1;i>=0;i-=1 {
            e:=history_event_at(h,i)
            if e.tick<=tick && e.delta==0 && e.entity==p.entity && e.code==p.code &&
               e.message==p.text {return e^}
        }
    }
    return history_problem(w,p,tick)
}

// The run can be freed as soon as the step returns. Keep no references to it.
@(private)
api_scenario_evidence :: proc(s:^Session,call:^api.Call,r:^Run,step:^Api_Scenario_Step,
    index:int,capture:bool,path:string) -> (out:Api_Scenario_Evidence) {
    tick:=step.tick
    out.tick,out.step_index,out.step_name,out.method=tick,index,step.name,step.method
    if r==nil {return}
    w:=run_ref(s,r)
    read:=core.world_read(w)
    if t:=core.world_storage_read_of(read,core.Time);t.ptr!=nil {out.seconds=t.seconds}
    out.entities=core.world_entities(w).alive
    a:=call.allocator
    _,body:=play_focused(w)
    if pos,placed:=history_position(w,body);placed {out.player_position=slice.clone(pos[:],a)}
    if view:=core.world_storage_read_of(read,core.View);view.ptr!=nil {
        out.camera_position=slice.clone(view.position[:],a)
    }
    active:=core.problems_list(host.app_world_storage(s.app,w.data,core.Problems))
    problems:=slice.clone(active,context.temp_allocator)
    slice.sort_by(problems,proc(a,b:core.Problem) -> bool {return a.last>b.last})
    out.problems=make([]Api_Play_History_Event,min(len(problems),16),a)
    for &event,i in out.problems {
        problem:=scenario_problem(r.history,w,&problems[i],tick)
        event=api_history_event(&problem,a)
    }
    out.recent_events,_=api_history_events(r.history,tick-min(tick,59),tick,16,a)
    if capture && s.app.renderer!=nil {
        params:=fmt.aprintf(`{{"of":"Game","player":%d,"path":".mirai/captures/scenario-%016x.png"}}`,
            r.player,base.hash64(transmute([]u8)path),allocator=a)
        buffer:[4096]u8
        if answer,_,ok:=api_scenario_call(call.server,"capture",params,buffer[:]);ok {
            fields:[1]string
            api.object_values(context.temp_allocator,answer,{"path"},fields[:])
            if file,valid:=api.json_string(fields[0]);valid {out.capture_path=strings.clone(file,a)}
        }
    }
    return
}

// Both ends step together. Only the client conditions the two directions of its link.
@(private)
scenario_link :: proc(s:^Session,r:^Run,sc:^Scenario) -> bool {
    st:=api_state(s)
    for &info,i in s.info.storages {
        if info.name!="Session_Request" || st.storage_types[i]==serial.TYPE_NONE {continue}
        request:=core.world_storage_at(run_ref(s,r),i)
        if request==nil {return false}
        data:=mem.byte_slice(request,info.info.size)
        patch:=`{"open":{"stepped":true}}`
        if r.player>0 {
            patch=fmt.tprintf(`{{"open":{{"stepped":true,"jitter":%.17g,"loss":%.17g}}}}`,
                f64(sc.network.jitter_ms)/1000,sc.network.loss_percent/100)
        }
        reader:serial.Text_Reader
        serial.text_reader_init(&reader,patch,context.temp_allocator)
        defer serial.text_reader_destroy(&reader)
        return serial.text_read(&reader,&st.schema,st.storage_types[i],data)
    }
    return false
}

@(private)
scenario_peers :: proc(s:^Session,owner:int,sc:^Scenario) -> string {
    // Network.role is still Standalone until the first tick. Only record events.
    saved:=s.play_history
    s.play_history=nil
    defer s.play_history=saved
    for player in 0..=sc.network.clients {
        r:=run_player(s,owner,player)
        if r==nil {return "network: missing peer after play.start"}
        if history_of(s,r,scenario=true)==nil {return "No memory for network scenario history"}
        if !scenario_link(s,r,sc) {
            return "network: multiplayer Session_Request does not support stepped links"
        }
    }
    return ""
}

// Plays the scene of a scenario and its steps, writing a report per step to
// out, and stops the game; the first failure, in buffer, and the last tick.
@(private)
api_scenario_steps :: proc(s:^Session,call:^api.Call,sc:^Scenario,check:^host.Rollback_Check,
    params:^Api_Play_Scenario_Params,scenario:^Api_Scenario_Report) -> (
    ran:[]Api_Scenario_Step,failure:string,tick:u64,
) {
    server:=call.server
    owner:=ai_task_of_call(s,call)
    answer_buffer:[4096]u8
    fail :: proc(call:^api.Call,format:string,args:..any) -> string {return fmt.aprintf(format,..args,allocator=call.allocator)}
    if run_find(s,owner)!=nil {return nil,fail(call,"a game is already playing: stop it (play.stop) and run the scenario again"),0}
    if check!=nil && sc.network.clients>0 {return nil,"Rollback needs a standalone game",0}
    if sc.scene!="" {
        target:=scene_file(s,sc.scene)
        if target=="" {return nil,fail(call,"scene: %q is not a path of a file",sc.scene),0}
        if !os.is_file(target) {return nil,fail(call,"scene: %s is not there",target),0}
        if !project.path_same(target,document_file(s.document)) {
            if owner!=0 {
                return nil,fail(call,"scene: the scenario plays %s and the document is %s; a turn does not open another scene: run it with mirai play test, or ask the user to open that scene",sc.scene,document_path(s.document)),0
            }
            path,_:=serial.text_encode(struct{path:string}{target},.Line,context.temp_allocator)
            if _,error,ok:=api_scenario_call(server,"scene.open",string(path),answer_buffer[:]);!ok {
                return nil,fail(call,"scene: %s could not be opened: %s",sc.scene,error.message),0
            }
        }
    }
    st:=api_state(s)
    st.network_scenario=sc.network.clients>0
    defer st.network_scenario=false
    owner=api_play_owner(s,call)
    _,error,ok:=api_scenario_call(server,"play.start",string(sc.start),answer_buffer[:])
    if !ok {return nil,fail(call,"play.start: %s",error.message),0}
    started:=run_find(s,owner)
    id:=started!=nil?started.id:0
    defer {
        api_scenario_call(server,"play.stop","{}",answer_buffer[:])
        if owner==0 && id!=0 && s.replay.id==id {replay_free(s)}
    }
    if st.network_scenario {
        if problem:=scenario_peers(s,owner,sc);problem!="" {return nil,problem,0}
    } else if started!=nil {
        history_of(s,started,scenario=true)
    }
    if check!=nil {
        r,_:=api_play_run(s,call)
        if r==nil {return nil,"Rollback needs a local game",0}
        net:=core.world_storage_read_of(core.world_read(run_ref(s,r)),core.Network)
        if net.ptr!=nil && net.role!=.Standalone {return nil,"Rollback needs a standalone game",0}
        if !host.rollback_check_init(s.app,check) {return nil,"No memory for a rollback snapshot",0}
        r.rollback=check
    }
    defer if r:=run_find(s,owner);r!=nil {r.rollback=nil}
    // Each step rewinds the scratch it used, and the frames it runs free the
    // temporary memory: what it leaves is kept after the rewind.
    steps:=make([dynamic]Api_Scenario_Step,call.allocator)
    answer:serial.Writer
    serial.writer_init(&answer,0,s.app.allocator)
    defer serial.writer_destroy(&answer)
    for &step,i in sc.steps {
        if api_stop_asked(s) {return steps[:],"cancelled",tick}
        api.server_progress(server,fmt.tprintf("step %d of %d: %s",i+1,len(sc.steps),step.name!=""?step.name:step.method),i,len(sc.steps))
        method:=api.method_find(server,step.method)
        serial.writer_reset(&answer)
        mark:=base.arena_mark(&server.scratch)
        step_error,answered:=api.method_execute(server,method,string(step.params),&answer)
        server.image=""
        why:=strings.clone(step_error.message,context.temp_allocator)
        held:=answered
        if answered {held,why=scenario_step_held(string(step.params),string(serial.writer_bytes(&answer)))}
        r,_:=api_play_run(s,call,step.player)
        if r!=nil {
            if t:=core.world_storage_read_of(core.world_read(run_ref(s,r)),core.Time);t.ptr!=nil {tick=t.tick}
        } else if held {
            held,why=false,"the game stopped"
        }
        if check!=nil && check.failed {
            held,why=false,"No memory to save or restore a rollback snapshot"
            if check.expected!=check.actual {
                location:=check.difference
                if check.step!="" {location=fmt.tprintf("%s, step %s",location,check.step)}
                if check.entity!=core.NONE {location=fmt.tprintf("%s, entity %d",location,check.entity)}
                why=fmt.tprintf("rollback diverged at tick %d in %s (straight %016x, replay %016x)",
                    check.tick,location,check.expected,check.actual)
            }
        }
        base.arena_rewind(&server.scratch,mark)
        if !held {
            label:=step.name!=""?step.name:step.method
            if st.network_scenario {label=fmt.tprintf("%s (player %d)",label,step.player)}
            failure=fail(call,"steps[%d] %s (tick %d): %s",i,label,tick,why)
        }
        report:=Api_Scenario_Step{
            name=step.name,
            method=step.method,
            result=scenario_step_result(step.method,string(serial.writer_bytes(&answer)),
                held,answered,params.include_step_results,call.allocator),
            passed=held,
            tick=tick,
        }
        if !answered {report.error=strings.clone(why,call.allocator)}
        append(&steps,report)
        if !held {
            scenario.evidence=api_scenario_evidence(
                s,call,r,&report,i,params.capture_on_fail,scenario.path)
            if st.network_scenario {
                query:=fmt.tprintf(`{{"player":%d}}`,step.player)
                data:=make([]u8,64<<10,context.temp_allocator)
                if status,_,ok:=api_scenario_call(server,"play.network.status",query,data);ok {
                    peer:=api.json_member(status,"run")
                    scenario.evidence.peer=serial.Json(strings.clone(peer,call.allocator))
                }
            }
            break
        }
    }
    if check!=nil && check.checked==0 && failure=="" {failure="No fixed ticks to check for rollback"}
    return steps[:],failure,tick
}
