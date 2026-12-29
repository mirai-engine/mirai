package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:project"

PLAY_AUDIT_USAGE :: "play audit [project] [--copy] [--preset Low|Medium|High|Ultra] [--ticks n] [--budget-ms MS] [--explore] [--timeout S] [--release] [--store folder]"
PLAY_AUDIT_TICKS :: 300 // the most play.audit runs before its checks

Play_Timeout :: struct {startup,rpc_ms:int}

// The startup wait and each RPC take the supplied timeout in seconds.
play_timeout_take :: proc(args:[]string) -> (rest:[]string,timeout:Play_Timeout,problem:string) {
    remaining:=make([dynamic]string,context.temp_allocator)
    timeout={startup=180,rpc_ms=3600000}
    given:=false
    for i:=0;i<len(args);i+=1 {
        value,matched,ok:=option_value(args,&i,"--timeout")
        if !matched {append(&remaining,args[i]);continue}
        seconds,number:=strconv.parse_int(value,10)
        if !ok || !number || seconds<=0 || seconds>int(max(i32))/1000 || given {
            return nil,{},"give --timeout once as a positive number of seconds"
        }
        timeout,given={startup=seconds,rpc_ms=seconds*1000},true
    }
    return remaining[:],timeout,""
}

Play_Audit_Options :: struct {
    folder,preset:string,
    copy,explore,budget_set:bool,
    ticks:int,
    budget_ms:f64,
}

// What play audit takes besides the build mode and the store; problem says
// what is wrong, "" when nothing is.
play_audit_options :: proc(args:[]string) -> (options:Play_Audit_Options,problem:string) {
    options.folder="."
    given:=false
    for i:=0;i<len(args);i+=1 {
        if value,matched,ok:=option_value(args,&i,"--preset");matched {
            if !ok || options.preset!="" || !graphics_preset_valid(value) {
                return {},"give --preset once as Low, Medium, High or Ultra"
            }
            options.preset=value
            continue
        }
        if value,matched,ok:=option_value(args,&i,"--ticks");matched {
            ticks,number:=strconv.parse_int(value,10)
            if !ok || !number || ticks<0 || ticks>PLAY_AUDIT_TICKS {return {},fmt.tprintf("--ticks is a number of ticks from 0 to %d",PLAY_AUDIT_TICKS)}
            options.ticks=ticks
            continue
        }
        if value,matched,ok:=option_value(args,&i,"--budget-ms");matched {
            ms,number:=strconv.parse_f64(value)
            if !ok || !number || math.is_nan(ms) || math.is_inf(ms,0) || ms<0 {return {},"--budget-ms is a non-negative number of milliseconds (0 turns it off)"}
            options.budget_ms,options.budget_set=ms,true
            continue
        }
        switch args[i] {
        case "--copy":    options.copy=true
        case "--explore": options.explore=true
        case:
            if !positional(args[i]) {return {},fmt.tprintf("'%s' is not an option of play audit",args[i])}
            if given {return {},fmt.tprintf("'%s' is one argument too many: play audit takes one project",args[i])}
            options.folder,given=args[i],true
        }
    }
    return options,""
}

// mirai play audit: the preflight of a game in a headless editor. It plays
// the project in its session (or in one it opens on the project, or on a copy
// with --copy, and closes), lets the bot of play.explore play it with
// --explore, runs play.audit with --ticks and reads engine.diagnostics; then
// prints a line per flag with its fix, and PASS or FAIL. Exit 0 without
// errors, 1 with one (an Error flag, a violation of severity Error of the bot
// or a validation error of the GPU), 2 when it cannot run.
cmd_play_audit :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    store_root,taken:=store_root_take(&rest,"play audit")
    if !taken {return 2}
    remaining,timeout,timeout_problem:=play_timeout_take(rest)
    if timeout_problem!="" {fmt.eprintfln("mirai play audit: %s",timeout_problem);return 2}
    options,problem:=play_audit_options(remaining)
    if problem!="" {fmt.eprintfln("mirai play audit: %s. Usage: mirai %s",problem,PLAY_AUDIT_USAGE);return 2}
    if !os.is_file(project.path(options.folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai play audit: %s is not a project (%s is missing); give the project first",options.folder,project.PROJECT_FILE)
        return 2
    }
    folder:=project.path_absolute(options.folder)
    opened:=folder
    file:api.Port_File
    owned:=false
    copy_lock:workspace.Lock
    defer workspace.lock_release(&copy_lock)
    defer if owned {
        session_close(opened,file,true,"play audit")
        // Windows deletes no file a process holds open, its lock among them.
        workspace.lock_release(&copy_lock)
        if options.copy {session_copy_remove(opened,"play audit")}
    }
    if options.copy {
        scratch_sweep_say(folder,"play audit")
        copy,lock,copy_problem:=session_copy(folder,read_only_assets=true)
        if copy_problem!="" {fmt.eprintfln("mirai play audit: %s",copy_problem);return 2}
        opened,copy_lock=copy,lock
        given:=[2]string{"--store",store_root}
        code:int
        if file,code=session_open(root,opened,mode,false,timeout.startup,given[:] if store_root!="" else nil);code!=0 {
            workspace.lock_release(&copy_lock)
            session_copy_remove(opened,"play audit")
            return 2
        }
        owned=true
    } else {
        reused:bool
        code:int
        if file,reused,code=session_borrow(root,folder,mode,"play audit",store_root,timeout.startup);code!=0 {return 2}
        owned=!reused
    }
    return play_audit_run(file.port,options,folder,timeout.rpc_ms)
}

// The audit of the game in the editor at port: Play is started and stopped
// again when the editor was in Edit.
play_audit_run :: proc(port:int,options:Play_Audit_Options,folder:string,timeout_ms:int) -> int {
    Empty :: struct {}
    status_text,known:=session_call("play audit",port,"engine.status",Empty{},timeout_ms)
    if !known {return 2}
    status:struct {mode:string}
    _=json.unmarshal_string(status_text,&status,allocator=context.temp_allocator)
    started:=false
    defer if started {session_call("play audit",port,"play.stop",Empty{},timeout_ms)}
    if status.mode=="Edit" {
        if _,ok:=session_call("play audit",port,"play.start",Empty{},timeout_ms);!ok {return 2}
        started=true
    }
    if options.preset!="" {
        params:=struct{preset:string}{options.preset}
        if _,ok:=session_call("play audit",port,"play.preset",params,timeout_ms);!ok {return 2}
    }
    errors,warnings:=0,0
    if options.explore {
        text,ok:=session_call("play audit",port,"play.explore",Empty{},timeout_ms)
        if !ok {return 2}
        Violation :: struct {kind,severity,code,text:string,tick:u64}
        explored:struct {ran:int,stopped:string,violations:[]Violation,repros:[]string}
        if json.unmarshal_string(text,&explored,allocator=context.temp_allocator)!=nil {fmt.eprintfln("mirai play audit: play.explore answered %s",text);return 2}
        fmt.printfln("explore: %d ticks, stopped by %s",explored.ran,explored.stopped)
        for v in explored.violations {
            if v.severity=="Error" {errors+=1} else {warnings+=1}
            fmt.printfln("%s explore %s at tick %d%s%s",v.severity=="Error"?"ERROR":"WARN",v.kind,v.tick,v.code!=""?" ":"",v.code!=""?v.text:"")
        }
        for repro in explored.repros {fmt.printfln("  repro: %s",repro)}
    }
    text:string
    ok:bool
    if options.budget_set {
        text,ok=session_call("play audit",port,"play.audit",struct {ticks:int,frame_ms_budget:f64}{options.ticks,options.budget_ms},timeout_ms)
    } else {
        text,ok=session_call("play audit",port,"play.audit",struct {ticks:int}{options.ticks},timeout_ms)
    }
    if !ok {return 2}
    audit:Play_Audit_Report
    if json.unmarshal_string(text,&audit,allocator=context.temp_allocator)!=nil {fmt.eprintfln("mirai play audit: play.audit answered %s",text);return 2}
    for f in audit.flags {
        fmt.printfln("%s %s %s%s%s: %s",strings.to_upper(f.severity,context.temp_allocator),f.area,f.code,f.entity!=""?" ":"",f.entity,f.message)
        if f.fix!="" {fmt.printfln("  fix: %s",f.fix)}
    }
    if diagnosed,read:=session_call("play audit",port,"engine.diagnostics",struct {limit:int}{1},timeout_ms);read {
        diagnostics:struct {validation:struct {errors:int,messages:[]string}}
        if json.unmarshal_string(diagnosed,&diagnostics,allocator=context.temp_allocator)==nil && diagnostics.validation.errors>0 {
            errors+=1
            fmt.printfln("ERROR Render render.validation: %d validation errors of the GPU",diagnostics.validation.errors)
            for message in diagnostics.validation.messages[:min(len(diagnostics.validation.messages),3)] {fmt.printfln("  %s",message)}
        }
    }
    graphics,read:=session_call("play audit",port,"graphics.status",Empty{},timeout_ms)
    if !read {return 2}
    preset,_:=api.json_string(api.json_member(graphics,"preset"))
    if preset!="" {fmt.printfln("preset: %s",preset)}
    if options.preset!="" && !graphics_preset_is(preset,options.preset) {
        fmt.eprintfln("mirai play audit: requested %s but the game ended the audit at %s",options.preset,preset)
        errors+=1
    }
    summary,passed:=play_audit_summary(&audit,folder,errors,warnings)
    fmt.println(summary)
    return passed?0:1
}

Play_Audit_Report :: struct {
    passed:bool,
    flags:[]struct {severity,area,code,entity,message,fix:string},
    total_errors,total_warnings,truncated:int,
    summary:struct {
        entities,mesh_entities,blend_entities,textures_pending,problems,ui_buttons_visible,rigs,host_memory:int,
        mouse_captured,keyboard_consumed:bool,
        frame_luma,gpu_ms,gpu_used_mb,gpu_budget_mb,camera_player_distance:f32,
    },
}

// Exploration and GPU validation are separate checks outside the capped audit.
play_audit_summary :: proc(audit:^Play_Audit_Report,folder:string,extra_errors,extra_warnings:int) -> (string,bool) {
    passed:=audit.passed && extra_errors==0
    errors:=extra_errors+audit.total_errors
    warnings:=extra_warnings+audit.total_warnings
    truncated:=fmt.tprintf(" (+%d truncated)",audit.truncated) if audit.truncated>0 else ""
    s:=audit.summary
    gpu_text:=fmt.tprintf(", gpu %.2f ms",s.gpu_ms) if s.gpu_ms>0 else ""
    vram_text:=""
    if s.gpu_used_mb>0 || s.gpu_budget_mb>0 || s.host_memory>0 {
        spill:=fmt.tprintf(" (%d spilled)",s.host_memory) if s.host_memory>0 else ""
        vram_text=fmt.tprintf(", vram %.0f/%.0f MB%s",s.gpu_used_mb,s.gpu_budget_mb,spill)
    }
    cam_text:=fmt.tprintf(", cam %.2f m",s.camera_player_distance) if s.camera_player_distance>0 else ""
    return fmt.tprintf("%s %s: %d error%s, %d warning%s%s; %d entities, %d meshes (%d blended), %d rigs watched, %d problems, %d textures pending, %d buttons on screen, mouse %s, frame luminance %.3f%s%s%s",
        passed?"PASS":"FAIL",folder,errors,errors==1?"":"s",warnings,warnings==1?"":"s",truncated,
        s.entities,s.mesh_entities,s.blend_entities,s.rigs,s.problems,s.textures_pending,s.ui_buttons_visible,s.mouse_captured?"held":"free",s.frame_luma,gpu_text,vram_text,cam_text),passed
}
