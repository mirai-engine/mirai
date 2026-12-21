package editor

import "core:fmt"
import "core:log"
import "mirai:host"
import "mirai:platform"

// What the editor does once its GPU stopped working (host.app_gpu_failure):
// it starts again with its documents as they are (restart), so a reset of
// the GPU costs a moment and none of the work. An editor that a failure
// started (--gpu-lost) and whose GPU fails again within GPU_FAILURE_AGAIN_NS
// of being ready would loop on the same work: it ends with EDITOR_GPU_LOST,
// naming where the GPU stopped.

GPU_FAILURE_AGAIN_NS :: u64(60_000_000_000)

// The record of a GPU submission of the editor that is late, in the .mirai
// folder of the project (host.App_Desc.gpu_late_record): one a session left
// is reported by the next one.
GPU_LATE_RECORD :: "gpu_late.txt"

Gpu_Failure_Reaction :: enum u8 {None, Restarted, Ended}

@(private)
gpu_failure_react :: proc(s:^Session) {
    if s.gpu_failure!=.None || s.quit {return}
    failure,text:=host.app_gpu_failure(s.app)
    if failure==.None {return}
    again:=s.gpu_lost_before!="" && platform.clock_ns()-s.ready_ns<GPU_FAILURE_AGAIN_NS
    if !again {
        notify(s,"The GPU stopped working: the editor starts again with the documents as they are")
        if restart(s,{"--gpu-lost",text}) {s.gpu_failure=.Restarted;return}
    }
    s.gpu_failure=.Ended
    ended:=fmt.tprintf("the editor ends: %s",text)
    if again {ended=fmt.tprintf("the editor ends: the GPU stopped working again %d s after the editor started again for it, so the same work stops it: %s",(platform.clock_ns()-s.ready_ns)/1_000_000_000,text)}
    log.error(ended)
    fmt.eprintfln("mirai: %s",ended)
    s.quit=true
}

// What a failure of the GPU left of the editor before this one, which it
// started, and a submission to the GPU that the last session of the project
// never saw finish (a screen that froze, a machine that reset).
@(private)
gpu_failure_notify :: proc(s:^Session) {
    if late:=host.app_gpu_late_before(s.app);late!="" {
        log.warnf("the last session of this project stopped on the GPU and never saw it finish: %s",late)
        notify(s,"The last session stopped on the GPU: the console names the frame and its passes")
    }
    if s.gpu_lost_before=="" {return}
    log.warnf("the editor started again because the GPU of the one before stopped working: %s",s.gpu_lost_before)
    notify(s,"The editor started again because the GPU stopped working")
}

// A headless editor measures, captures and plays the project for whoever
// drives it: with the shaders it started with failed, or lacking a stage a
// pass asks for, it would measure frames without them. It ends before its API
// opens, or after the frame that found it, with EDITOR_SHADERS, naming them.
// Shaders an edit of its session published fail alone and show (host.app_shaders_problem).
@(private)
shaders_failure_react :: proc(s:^Session) -> bool {
    if !s.headless || s.shaders_failed || s.app==nil || s.app.shaders.reloads>0 {return false}
    problem:=host.app_shaders_problem(s.app)
    if problem=="" {return false}
    s.shaders_failed=true
    log.errorf("the editor ends: %s",problem)
    fmt.eprintfln("mirai: the headless editor ends, since what it would measure lacks shaders of the project: %s. Generate them again once their sources are fixed (mirai shaders --project)",problem)
    s.quit=true
    return true
}
