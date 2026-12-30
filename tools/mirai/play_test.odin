package main

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

PLAY_TEST_USAGE :: "play test [project] [scenario... [--rollback] [--gpu | --no-gpu] | " +
    "--packaged [--clients N] " +
    "[--ticks N] [--latency MS] [--jitter MS] [--loss PCT]] [--timeout S] [--release] [--store folder]"

// The folder and extension of the scenarios of a project, as the editor reads
// them (editor/api_play_scenario.odin).
PLAY_SCENARIO_FOLDER :: "tests/scenarios"
PLAY_SCENARIO_EXTENSION :: ".mirai"

// mirai play test: plays the scenarios of a project, gameplay tests written as
// files, in a headless editor: the session of the project (mirai session), or
// a CPU session followed by a GPU session for steps that need it. --gpu runs
// everything on a GPU and --no-gpu skips GPU scenarios unless named explicitly.
// Name a scenario in tests/scenarios or give its path. Omit names for the whole
// folder. Prints a line
// per scenario and, for one that fails, the step and what its method
// answered. Exit 0 when all pass, 1 when one fails, 2 when they cannot run.
cmd_play_test :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    store_root,taken:=store_root_take(&rest,"play test")
    if !taken {return 2}
    remaining,timeout,timeout_problem:=play_timeout_take(rest)
    if timeout_problem!="" {fmt.eprintfln("mirai play test: %s",timeout_problem);return 2}
    gpu,no_gpu:=slice.contains(remaining,"--gpu"),slice.contains(remaining,"--no-gpu")
    if gpu && no_gpu {
        fmt.eprintln("mirai play test: --gpu and --no-gpu are mutually exclusive")
        return 2
    }
    if slice.contains(remaining,"--packaged") {
        return play_packaged(root,remaining,mode,store_root,timeout.startup)
    }
    folder:="."
    names:=make([dynamic]string,context.temp_allocator)
    rollback,first:=false,true
    for arg in remaining {
        if arg=="--rollback" {rollback=true;continue}
        if arg=="--gpu" || arg=="--no-gpu" {continue}
        if !positional(arg) {return argument_unknown("play test",arg)}
        if first {
            first=false
            if os.is_file(project.path(arg,project.PROJECT_FILE,allocator=context.temp_allocator)) {folder=arg;continue}
        }
        append(&names,arg)
    }
    if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai play test: %s is not a project (%s is missing); give the project first",folder,project.PROJECT_FILE)
        return 2
    }
    folder=project.path_absolute(folder,context.temp_allocator)
    files,problem:=play_scenario_files(folder,names[:])
    if problem!="" {fmt.eprintfln("mirai play test: %s",problem);return 2}

    cpu_files,gpu_files,skipped:=play_scenario_batches(files,gpu,no_gpu)
    if len(names)>0 && len(skipped)>0 {
        fmt.eprintfln("mirai play test: %s needs a GPU; remove --no-gpu",skipped[0])
        return 2
    }
    if no_gpu {
        // Its calls wait for the GPU work of others, whatever the scenarios ask.
        if open,alive:=session_find(folder);alive && open.device!="" {
            fmt.eprintfln("mirai play test: the open session (pid %d) uses the GPU; close it with "+
                          "mirai session stop %s or remove --no-gpu",open.pid,folder)
            return 2
        }
    }
    for path in skipped {fmt.printfln("SKIP %s (needs GPU)",path)}
    failed:=0
    for batch,i in ([2][]string{cpu_files,gpu_files}) {
        if len(batch)==0 {continue}
        // session_borrow checks for an answering editor before opening one. Reuse it
        // in the requested order, checking its device before running even the first step.
        needs_gpu:=i==1
        file,reused,code:=session_borrow(root,folder,mode,"play test",store_root,
                                         timeout.startup,no_gpu=!needs_gpu)
        if code!=0 {return code}
        defer if !reused {session_close(folder,file,true)}
        paths:=batch
        if reused && !needs_gpu && len(gpu_files)>0 {paths,needs_gpu=files,true}
        if needs_gpu && file.device=="" {
            fmt.eprintfln("mirai play test: the open session has no GPU and the scenarios need "+
                          "one; close it with mirai session stop %s",folder)
            return 2
        }
        failures,ran:=play_scenario_run(folder,file,paths,rollback,timeout)
        if !ran {return 2}
        failed+=failures
        if reused {break}
    }
    total:=len(files)-len(skipped)
    detail:=len(skipped)>0?fmt.tprintf(" (%d skipped)",len(skipped)):""
    fmt.printfln("%d of %d scenarios passed%s.",total-failed,total,detail)
    return failed>0?1:0
}

play_scenario_run :: proc(folder:string,file:api.Port_File,files:[]string,rollback:bool,
                          timeout:Play_Timeout) -> (failed:int,ok:bool) {
    Step :: struct {method,name:string,passed:bool,tick:u64,result:json.Value,error:string}
    Report :: struct {
        path:string,passed:bool,failure:string,tick,rollback_ticks:u64,steps:int,ran:[]Step,
        evidence:struct {peer:json.Value,recent_events:[]json.Value},
    }
    Result :: struct {scenarios:[]Report}
    scratch:virtual.Arena
    defer virtual.arena_destroy(&scratch)
    for path in files {
        // Requests, HTTP buffers and parsed results live for exactly one scenario.
        context.temp_allocator=virtual.arena_allocator(&scratch)
        defer free_all(context.temp_allocator)
        params,_:=json.marshal(struct{path:string,rollback:bool,gpu_wait:int}{path,rollback,min(timeout.startup,3600)},allocator=context.temp_allocator)
        response,err,called:=api.rpc_call(file.port,"play.scenario.run",string(params),1,timeout.rpc_ms,
            context.temp_allocator,watch={file.pid,session_log_path(folder),"mirai play test"})
        if !called {
            fmt.eprintfln("mirai play test: %s: %s",path,api.error_text(err,context.temp_allocator))
            return failed,false
        }
        result:Result
        if json.unmarshal_string(response,&result,allocator=context.temp_allocator)!=nil || len(result.scenarios)!=1 {
            fmt.eprintfln("mirai play test: %s: the editor answered %s",path,response)
            return failed,false
        }
        report:=result.scenarios[0]
        if report.passed {
            detail:=rollback?fmt.tprintf(", %d rollback ticks",report.rollback_ticks):""
            fmt.printfln("PASS %s (%d steps, tick %d%s)",report.path,report.steps,report.tick,detail)
            continue
        }
        failed+=1
        fmt.printfln("FAIL %s: %s",report.path,report.failure)
        if report.evidence.peer!=nil || len(report.evidence.recent_events)>0 {
            evidence,_:=json.marshal(report.evidence,allocator=context.temp_allocator)
            fmt.printfln("  %s",string(evidence))
        }
        if len(report.ran)>0 {
            last:=report.ran[len(report.ran)-1]
            if last.error!="" {continue}
            if fields,object:=last.result.(json.Object);object {
                if failure,ok:=fields["failure"].(json.String);ok && failure!="" {continue}
            }
            answer,_:=json.marshal(last.result,allocator=context.temp_allocator)
            fmt.printfln("  %s answered %s",last.method,string(answer))
        }
    }
    return failed,true
}

// Preserve order within each session. Unreadable files go to the editor for diagnostics.
play_scenario_batches :: proc(files:[]string,gpu,no_gpu:bool) ->
                         (cpu_files,gpu_files,skipped:[]string) {
    if gpu {return nil,files,nil}
    cpu:=make([dynamic]string,context.temp_allocator)
    drawn:=make([dynamic]string,context.temp_allocator)
    for path in files {
        text,error:=os.read_entire_file(path,context.temp_allocator)
        if error==nil && play_scenario_gpu(string(text)) {
            append(&drawn,path)
        } else {
            append(&cpu,path)
        }
    }
    if no_gpu {return cpu[:],nil,drawn[:]}
    return cpu[:],drawn[:],nil
}

// Whether a step of a scenario needs the renderer, or the mixer, which a
// headless editor has with it: a method that is not one of those the game
// alone answers, a step that draws or writes an image, or the exposure of the view.
play_scenario_gpu :: proc(text:string) -> bool {
    Step :: struct {method:string,params:serial.Json `mirai:"optional"`}
    Ticks :: struct {
        draw:bool `mirai:"optional"`,
        segments:[]struct {draw:bool `mirai:"optional"`} `mirai:"optional"`,
    }
    draws :: proc(ticks:Ticks) -> bool {
        for segment in ticks.segments {if segment.draw {return true}}
        return ticks.draw
    }
    scenario:struct {steps:[]Step}
    if serial.text_decode(text,&scenario,context.temp_allocator,skip_unknown=true)!="" {return false}
    for step in scenario.steps {
        switch step.method {
        case "play.step":
            asked:Ticks
            if step.params!="" {_=serial.text_decode(string(step.params),&asked,context.temp_allocator,skip_unknown=true)}
            if draws(asked) {return true}
        case "play.observe","play.qa.report":
            asked:struct {path,filmstrip:string `mirai:"optional"`,step:Ticks `mirai:"optional"`}
            if step.params!="" {_=serial.text_decode(string(step.params),&asked,context.temp_allocator,skip_unknown=true)}
            if asked.path!="" || asked.filmstrip!="" || draws(asked.step) {return true}
        // play.audit leaves out what it reads of the frame without a renderer.
        case "play.check","play.view","play.input","play.pause","play.status","play.push","play.seek","play.history",
             "play.events","play.player","play.ui","play.join","play.network.status","play.preset","play.audit",
             "play.explore","play.qa.start","scene.write","scene.inspect":
        case: return true
        }
        if strings.contains(string(step.params),"ev100") {return true}
    }
    return false
}

// The scenario files of names: a name of tests/scenarios (with or without
// its extension) or a path; none: every file of tests/scenarios, by name.
play_scenario_files :: proc(folder:string,names:[]string) -> (files:[]string,problem:string) {
    scenarios:=project.path(folder,PLAY_SCENARIO_FOLDER,allocator=context.temp_allocator)
    list:=make([dynamic]string,context.temp_allocator)
    if len(names)==0 {
        entries,error:=os.read_all_directory_by_path(scenarios,context.temp_allocator)
        if error!=nil {return nil,fmt.tprintf("%s has no scenarios: write them as %s files there",scenarios,PLAY_SCENARIO_EXTENSION)}
        for entry in entries {
            if entry.type!=.Directory && strings.has_suffix(entry.name,PLAY_SCENARIO_EXTENSION) {append(&list,project.path(scenarios,entry.name,allocator=context.temp_allocator))}
        }
        if len(list)==0 {return nil,fmt.tprintf("%s has no scenarios: write them as %s files there",scenarios,PLAY_SCENARIO_EXTENSION)}
        slice.sort(list[:])
        return list[:],""
    }
    for name in names {
        path:=name
        if !strings.contains_any(name,"/\\") {
            path=project.path(scenarios,strings.has_suffix(name,PLAY_SCENARIO_EXTENSION)?name:strings.concatenate({name,PLAY_SCENARIO_EXTENSION},context.temp_allocator),allocator=context.temp_allocator)
        }
        path=project.path_absolute(path,context.temp_allocator)
        if !os.is_file(path) {return nil,fmt.tprintf("%s: %s is not there",name,path)}
        append(&list,path)
    }
    return list[:],""
}

@(test)
a_run_of_scenarios_takes_a_gpu_only_for_a_step_that_needs_one :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"scenarios")
    if folder=="" {return}
    Case :: struct {name,steps:string,gpu:bool}
    cases:=[?]Case{
        {"walk",`{"method":"play.step","params":{"for":"1s","keys":["W"]}},{"method":"play.check","params":{"conditions":[{"no_problems":true}]}}`,false},
        {"edit",`{"name":"capture","method":"scene.write","params":{"world":"Game","entities":[{"name":"draw"}]}},{"method":"scene.inspect","params":{"world":"Game"}}`,false},
        {"bare",`{"method":"play.status"}`,false},
        {"undrawn",`{"method":"play.step","params":{"draw":false,"segments":[{"ticks":2,"draw":false}]}}`,false},
        {"drawn",`{"method":"play.step","params":{"for":2,"draw":true}}`,true},
        {"segment",`{"method":"play.step","params":{"segments":[{"ticks":2},{"ticks":2,"draw":true}]}}`,true},
        {"image",`{"method":"play.step"},{"method":"capture","params":{"path":"a.png"}}`,true},
        {"record",`{"method":"play.record"}`,true},
        {"sound",`{"method":"play.audio"}`,true},
        {"audit",`{"method":"play.audit","params":{"ticks":60}}`,false},
        {"explore",`{"method":"play.explore","params":{"for":600}}`,false},
        {"preset",`{"method":"play.preset","params":{"preset":"Low"}}`,false},
        {"qa",`{"method":"play.qa.start"},{"method":"play.observe","params":{"targets":["Seat"],"step":{"for":30,"keys":["W"],"segments":[{"ticks":2}]}}},{"method":"play.qa.report"}`,false},
        {"observed",`{"method":"play.observe","params":{"path":"a.png"}}`,true},
        {"observe_drawn",`{"method":"play.observe","params":{"step":{"for":2,"draw":true}}}`,true},
        {"observe_segment",`{"method":"play.observe","params":{"step":{"segments":[{"ticks":2,"draw":true}]}}}`,true},
        {"filmstrip",`{"method":"play.qa.report","params":{"violation":0,"filmstrip":"a.png"}}`,true},
        {"exposure",`{"method":"play.check","params":{"conditions":[{"view":"ev100","compare":"Less","value":9}]}}`,true},
        {"plugin",`{"method":"play.unknown"}`,true},
    }
    files:[len(cases)+1]string
    plain:=make([dynamic]string,context.temp_allocator)
    drawn:=make([dynamic]string,context.temp_allocator)
    for c,i in cases {
        files[i]=fmt.tprintf("%s/%s.mirai",folder,c.name)
        text:=fmt.tprintf(`{{"scene":"a.scene","start":{{"players":1}},"steps":[%s]}}`,c.steps)
        if !testing.expect(t,os.write_entire_file(files[i],transmute([]u8)text)==nil) {return}
        testing.expectf(t,play_scenario_gpu(text)==c.gpu,"%s takes a GPU: %v",c.name,!c.gpu)
        if c.gpu {append(&drawn,files[i])} else {append(&plain,files[i])}
    }
    broken:=fmt.tprintf("%s/broken.mirai",folder)
    testing.expect(t,os.write_entire_file(broken,transmute([]u8)string(`{"steps":[`))==nil)
    files[len(cases)]=broken
    append(&plain,broken)
    cpu,gpu,skipped:=play_scenario_batches(files[:],false,false)
    testing.expect(t,slice.equal(cpu,plain[:]) && slice.equal(gpu,drawn[:]) && len(skipped)==0)
    cpu,gpu,skipped=play_scenario_batches(files[:],false,true)
    testing.expect(t,slice.equal(cpu,plain[:]) && len(gpu)==0 && slice.equal(skipped,drawn[:]))
    cpu,gpu,skipped=play_scenario_batches(files[:],true,false)
    testing.expect(t,len(cpu)==0 && slice.equal(gpu,files[:]) && len(skipped)==0)
    cpu,gpu,skipped=play_scenario_batches(drawn[:],false,true)
    testing.expect(t,len(cpu)==0 && len(gpu)==0 && slice.equal(skipped,drawn[:]))
}

@(test)
play_test_rejects_conflicting_device_flags_and_named_gpu_steps_without_a_gpu :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    testing.expect_value(t,cmd_play_test("",{"--gpu","--no-gpu"}),2)
    folder:=base.test_folder(t,"play-test-device")
    if folder=="" {return}
    manifest:=project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)
    path:=project.path(folder,"capture.mirai",allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(manifest,"{}")==nil) {return}
    text:=`{"steps":[{"method":"capture"}]}`
    if !testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil) {return}
    testing.expect_value(t,cmd_play_test("",{folder,path,"--no-gpu"}),2)
}

// What waits for the GPU gives up at its limit, and --no-gpu never gets there: the calls of an open session
// with a device wait for the work of others.
@(test)
play_test_waits_for_the_gpu_at_most_its_timeout_and_never_without_one :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"play-test-wait")
    if folder=="" {return}
    lock,held:=workspace.lock_acquire(workspace.lock_path(folder,workspace.MEASURE_LOCK),fmt.tprintf("pid %d, bench",os.get_pid()+1))
    if !testing.expect(t,held) {return}
    defer workspace.lock_release(&lock)
    start:=time.tick_now()
    testing.expect(t,!session_draw_wait(folder,"play test",time.Millisecond),"a measurement holds the session")
    _,_,turned:=gpu_turn(folder,folder,"play test",limit=time.Millisecond)
    testing.expect(t,!turned,"a measurement holds the turn")
    path:=project.path(folder,"walk.mirai")
    for file in ([][2]string{
        {project.path(folder,project.PROJECT_FILE),"{}"},{path,`{"steps":[{"method":"play.step"}]}`},
        {project.path(folder,".mirai",api.PORT_FILE),fmt.tprintf(`{{"port":1,"pid":%d,"manual":true,"device":"card"}}`,os.get_pid())},
    }) {
        os.make_directory_all(os.dir(file[0]))
        if !testing.expect(t,os.write_entire_file(file[0],transmute([]u8)file[1])==nil) {return}
    }
    testing.expect_value(t,cmd_play_test(folder,{folder,path,"--no-gpu"}),2)
    testing.expect(t,time.tick_since(start)<10*time.Second)
}

@(test)
play_commands_share_timeout_parsing :: proc(t:^testing.T) {
    remaining,timeout,problem:=play_timeout_take({"demo","--timeout","42","scenario"})
    testing.expect_value(t,problem,"")
    testing.expect(t,slice.equal(remaining,[]string{"demo","scenario"}))
    testing.expect_value(t,timeout,Play_Timeout{42,42000})
    remaining,timeout,problem=play_timeout_take({"--timeout=42","demo","--explore"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,timeout,Play_Timeout{42,42000})
    audit,audit_problem:=play_audit_options(remaining)
    testing.expect_value(t,audit_problem,"")
    testing.expect(t,audit.explore && audit.folder=="demo")
    for args in ([][]string{{"--timeout"},{"--timeout","0"},{"--timeout=-1"},{"--timeout=9999999999"},{"--timeout=2","--timeout=3"}}) {
        _,_,problem=play_timeout_take(args)
        testing.expect(t,problem!="")
    }
}

@(test)
play_audit_uses_the_report_verdict_and_uncapped_counts :: proc(t:^testing.T) {
    report:Play_Audit_Report
    text:=`{"passed":false,"flags":[{"severity":"Warn"}],"total_errors":1,"total_warnings":70,"truncated":7}`
    if !testing.expect(t,json.unmarshal_string(text,&report,allocator=context.temp_allocator)==nil) {return}
    summary,passed:=play_audit_summary(&report,"demo",0,0)
    testing.expect(t,!passed && strings.has_prefix(summary,"FAIL demo: 1 error, 70 warnings (+7 truncated)"),summary)
    report={passed=true,total_warnings=2}
    summary,passed=play_audit_summary(&report,"demo",0,1)
    testing.expect(t,passed && strings.has_prefix(summary,"PASS demo: 0 errors, 3 warnings;"),summary)
    summary,passed=play_audit_summary(&report,"demo",1,0)
    testing.expect(t,!passed && strings.has_prefix(summary,"FAIL demo: 1 error, 2 warnings;"),summary)
}

// An explicit resolution, which a preset leaves as it is, does not make it another one.
@(test)
a_reported_preset_is_that_of_its_name_whatever_the_resolution :: proc(t:^testing.T) {
    for c in ([]struct{label,preset:string,same:bool}{
        {"Medium","Medium",true},{"Medium (Native)","Medium",true},{"Medium (1080p)","Medium",true},{"Ultra (720p)","ultra",true},
        {"High (Native)","Medium",false},{"Custom","Medium",false},{"Custom (Native)","Medium",false},{"","Medium",false},
    }) {
        testing.expectf(t,graphics_preset_is(c.label,c.preset)==c.same,"%q asked for as %s",c.label,c.preset)
    }
}

@(test)
capture_and_audit_request_the_same_graphics_presets :: proc(t:^testing.T) {
    for preset in ([]string{"Low","Medium","High","Ultra"}) {
        options,problem:=play_audit_options({"demo","--preset",preset,"--ticks","10"})
        testing.expect(t,problem=="" && options.preset==preset && options.ticks==10,problem)
        for of in ([]string{"Scene","Game"}) {
            request:=capture_request(of,"image.png",1440,900,0,preset)
            testing.expect(t,request.preset==preset && request.width==1440 && request.height==900)
        }
    }
    for args in ([][]string{{"--preset"},{"--preset","Custom"},{"--preset","Low","--preset","High"}}) {
        _,problem:=play_audit_options(args)
        testing.expect(t,problem!="")
        testing.expect_value(t,cmd_capture("",args),2)
    }
}

@(test)
packaged_play_options_bound_the_peers_and_link :: proc(t:^testing.T) {
    o,problem:=packaged_options({"demo","--packaged","--clients=8","--ticks","120",
        "--latency","20","--jitter=10","--loss","2.5"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,o,Packaged_Play{"demo",PACKAGED_CLIENTS,120,20,10,2.5})
    o,problem=packaged_options({"--packaged"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,o,Packaged_Play{folder=".",clients=1,ticks=60})
    for args in ([][]string{
        {"--packaged","--packaged"},{"--packaged","--rollback"},{"demo","scenario"},
        {"--clients","0"},{"--clients=9"},{"--clients=2","--clients=2"},
        {"--ticks","-1"},{"--ticks=0"},{"--ticks=100001"},{"--latency=10001"},
        {"--jitter=-1"},{"--loss"},{"--loss=101"},{"--loss=nan"},{"--loss=-1"},
    }) {
        _,problem=packaged_options(args)
        testing.expectf(t,problem!="","accepted %v",args)
    }
}

@(test)
packaged_status_requires_a_clean_handshake_and_continued_connection :: proc(t:^testing.T) {
    clean :: " role=Client net=Connected connections=0 joined=1 problems=0 refused=0"
    peer:Packaged_Peer
    testing.expect(t,packaged_status(&peer,
        "status tick=0 role=Client net=Connecting connections=0 joined=0 problems=0 refused=0",2,false))
    testing.expect(t,!peer.ready)
    testing.expect(t,packaged_status(&peer,"status tick=20"+clean,2,false))
    testing.expect(t,peer.ready && peer.tick==20)
    for line in ([]string{
        "status tick=10"+clean,"status tick=30"+clean+" reason=Denied_Protocol",
        "status tick=30 role=Client net=Connected connections=0 joined=1 problems=1 refused=0",
        "status tick=30 role=Client net=Disconnected connections=0 joined=1 problems=0 refused=0",
        "status tick=30 role=Client net=Connected connections=0 joined=1 problems=0 refused=1",
        "status tick=?"+clean,"status tick=30","problem net.protocol cannot join",
    }) {
        copy:=peer
        testing.expect(t,!packaged_status(&copy,line,2,false),line)
    }
    peer={}
    for count in ([]int{1,2,1}) {
        line:=fmt.tprintf("status tick=10 role=Server net=Connected connections=%d "+
            "joined=%d problems=0 refused=0",count,count)
        expected:=!peer.ready || count==2
        testing.expect_value(t,packaged_status(&peer,line,2,true),expected)
        if expected {testing.expect_value(t,peer.ready,count==2)}
    }
}

// The clients of a packaged run start once its server reports its session: one that comes while the server still
// loads its map gives up on a port nobody answers. A server and a client of a script stand for the game.
@(test)
packaged_clients_wait_for_a_server_that_still_loads :: proc(t:^testing.T) {
    when ODIN_OS!=.Windows {
        folder:=base.test_folder(t,"packaged-start")
        if folder=="" {return}
        script :: proc(t:^testing.T,path,body:string) -> bool {
            text:=fmt.tprintf("#!/bin/sh\ncd \"$(dirname \"$0\")\"\nreport() {{ echo \"status tick=$1 role=$2 net=Connected connections=$3 joined=$4 problems=0 refused=0\" >> \"$out\"; }}\nout=\"$3\"\n%s\n",body)
            return testing.expect(t,os.write_entire_file(path,transmute([]u8)text,os.perm(0o755))==nil)
        }
        server,client:=fmt.tprintf("%s/server",folder),fmt.tprintf("%s/client",folder)
        if !script(t,server,"sleep 0.4; touch serving; report 0 Server 0 0; while [ ! -e joined ]; do sleep 0.05; done; report 10 Server 1 1; sleep 0.2; report 90 Server 1 1; cat > /dev/null") {return}
        if !script(t,client,"[ -e serving ] || exit 5; touch joined; report 10 Client 0 1; sleep 0.2; report 90 Client 0 1; cat > /dev/null") {return}
        testing.expect_value(t,packaged_run({clients=1,ticks=10},server,client,20),"")
    }
}

@(test)
packaged_reader_waits_for_complete_lines_and_catches_late_problems :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"packaged")
    if folder=="" {return}
    path:=fmt.tprintf("%s/status",folder)
    p:=Packaged_Peer{path=path}
    first :: "status tick=0 role=Server net=Connected connections=0 joined=0 problems=0 refused=0\n"
    second :: "status tick=10 role=Server net=Connected connections=1 joined=1 problems=0 refused=0\n"
    for text,i in ([]string{first+second[:20],first+second,first+second+"problem test broken\n"}) {
        if !testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil) {return}
        why:=packaged_read(&p,1,true)
        testing.expect_value(t,why,i==2?"problem test broken":"")
        testing.expect_value(t,p.ready,i>0)
    }
}
