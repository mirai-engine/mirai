package main

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:editor/api"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

PLAY_TEST_USAGE :: "play test [project] [scenario... [--rollback] [--gpu] | --packaged [--clients N] " +
    "[--ticks N] [--latency MS] [--jitter MS] [--loss PCT]] [--timeout S] [--release] [--store folder]"

// The folder and extension of the scenarios of a project, as the editor reads
// them (editor/api_play_scenario.odin).
PLAY_SCENARIO_FOLDER :: "tests/scenarios"
PLAY_SCENARIO_EXTENSION :: ".mirai"

// mirai play test: plays the scenarios of a project, gameplay tests written as
// files, in a headless editor: the session of the project (mirai session), or
// one it opens for them and closes, which takes a GPU only for a scenario that
// needs one (play_scenario_gpu) or with --gpu. A scenario is named by its name in
// tests/scenarios or by its path; none: all of tests/scenarios. Prints a line
// per scenario and, for one that fails, the step and what its method
// answered. Exit 0 when all pass, 1 when one fails, 2 when they cannot run.
cmd_play_test :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    store_root,taken:=store_root_take(&rest,"play test")
    if !taken {return 2}
    remaining,timeout,timeout_problem:=play_timeout_take(rest)
    if timeout_problem!="" {fmt.eprintfln("mirai play test: %s",timeout_problem);return 2}
    if slice.contains(remaining,"--packaged") {
        return play_packaged(root,remaining,mode,store_root,timeout.startup)
    }
    folder:="."
    names:=make([dynamic]string,context.temp_allocator)
    rollback,gpu,first:=false,false,true
    for arg in remaining {
        if arg=="--rollback" {rollback=true;continue}
        if arg=="--gpu" {gpu=true;continue}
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
    folder=project.path_absolute(folder)
    files,problem:=play_scenario_files(folder,names[:])
    if problem!="" {fmt.eprintfln("mirai play test: %s",problem);return 2}

    if !gpu {gpu=play_scenarios_gpu(files)}

    file,reused,code:=session_borrow(root,folder,mode,"play test",store_root,timeout.startup,no_gpu=!gpu)
    if code!=0 {return code}
    defer if !reused {session_close(folder,file,true)}
    if gpu && file.device=="" {
        fmt.eprintfln("mirai play test: the open session has no GPU and the scenarios need one; close it with mirai session stop %s",folder)
        return 2
    }

    Step :: struct {method,name:string,passed:bool,tick:u64,result:json.Value,error:string}
    Report :: struct {
        path:string,passed:bool,failure:string,tick,rollback_ticks:u64,steps:int,ran:[]Step,
        evidence:struct {peer:json.Value,recent_events:[]json.Value},
    }
    Result :: struct {scenarios:[]Report}
    failed:=0
    scratch:virtual.Arena
    defer virtual.arena_destroy(&scratch)
    for path in files {
        // Requests, HTTP buffers and parsed results live for exactly one scenario.
        context.temp_allocator=virtual.arena_allocator(&scratch)
        defer free_all(context.temp_allocator)
        params,_:=json.marshal(struct{path:string,rollback:bool}{path,rollback},allocator=context.temp_allocator)
        response,err,called:=api.rpc_call(file.port,"play.scenario.run",string(params),1,timeout.rpc_ms,
            context.temp_allocator,watch={file.pid,session_log_path(folder),"mirai play test"})
        if !called {
            fmt.eprintfln("mirai play test: %s: %s",path,api.error_text(err,context.temp_allocator))
            return 2
        }
        result:Result
        if json.unmarshal_string(response,&result,allocator=context.temp_allocator)!=nil || len(result.scenarios)!=1 {
            fmt.eprintfln("mirai play test: %s: the editor answered %s",path,response)
            return 2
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
    fmt.printfln("%d of %d scenarios passed.",len(files)-failed,len(files))
    return failed>0?1:0
}

// Whether some scenario of files needs a GPU. One that cannot be read needs
// none: the editor says what is wrong with it.
play_scenarios_gpu :: proc(files:[]string) -> bool {
    for path in files {
        text,error:=os.read_entire_file(path,context.temp_allocator)
        if error==nil && play_scenario_gpu(string(text)) {return true}
    }
    return false
}

// Whether a step of a scenario needs the renderer, or the mixer, which a
// headless editor has with it: a method that is not one of those the game
// alone answers, a play.step that draws, or the exposure of the view.
play_scenario_gpu :: proc(text:string) -> bool {
    Step :: struct {method:string,params:serial.Json `mirai:"optional"`}
    scenario:struct {steps:[]Step}
    if serial.text_decode(text,&scenario,context.temp_allocator,skip_unknown=true)!="" {return false}
    for step in scenario.steps {
        switch step.method {
        case "play.step":
            Segment :: struct {draw:bool `mirai:"optional"`}
            asked:struct {draw:bool `mirai:"optional"`,segments:[]Segment `mirai:"optional"`}
            if step.params!="" {_=serial.text_decode(string(step.params),&asked,context.temp_allocator,skip_unknown=true)}
            if asked.draw {return true}
            for segment in asked.segments {if segment.draw {return true}}
        case "play.check","play.view","play.input","play.pause","play.status","play.push","play.seek","play.history",
             "play.events","play.player","play.ui","play.join","play.network.status","scene.write","scene.inspect":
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

// What a run of scenarios opens its session with: no GPU while the game alone
// answers every step of every file, one when any step of any file draws or
// hears.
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
        {"audit",`{"method":"play.audit"}`,true},
        {"exposure",`{"method":"play.check","params":{"conditions":[{"view":"ev100","compare":"Less","value":9}]}}`,true},
        {"plugin",`{"method":"play.unknown"}`,true},
    }
    files:[len(cases)]string
    for c,i in cases {
        files[i]=fmt.tprintf("%s/%s.mirai",folder,c.name)
        text:=fmt.tprintf(`{{"scene":"a.scene","start":{{"players":1}},"steps":[%s]}}`,c.steps)
        if !testing.expect(t,os.write_entire_file(files[i],transmute([]u8)text)==nil) {return}
        testing.expectf(t,play_scenarios_gpu(files[i:i+1])==c.gpu,"%s takes a GPU: %v",c.name,!c.gpu)
    }
    broken:=fmt.tprintf("%s/broken.mirai",folder)
    testing.expect(t,os.write_entire_file(broken,transmute([]u8)string(`{"steps":[`))==nil)
    testing.expect(t,!play_scenarios_gpu({broken}) && !play_scenarios_gpu({files[0],files[1],files[2],files[3]}))
    testing.expect(t,play_scenarios_gpu({files[0],broken,files[4]}))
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
    o,problem:=packaged_options({"demo","--packaged","--clients=3","--ticks","120",
        "--latency","20","--jitter=10","--loss","2.5"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,o,Packaged_Play{"demo",3,120,20,10,2.5})
    o,problem=packaged_options({"--packaged"})
    testing.expect_value(t,problem,"")
    testing.expect_value(t,o,Packaged_Play{folder=".",clients=1,ticks=60})
    for args in ([][]string{
        {"--packaged","--packaged"},{"--packaged","--rollback"},{"demo","scenario"},
        {"--clients","0"},{"--clients=4"},{"--clients=2","--clients=2"},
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
