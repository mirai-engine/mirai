#+build windows
package audio

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import vmem "core:mem/virtual"
import mixer "mirai:audio"
import "mirai:platform"
import win32 "core:sys/windows"

// The share of a chunk of 256 frames of the mixer (mirai:audio) that its hot loops take:
// the thread that renders is sampled (platform/sampler.odin, which the mixer's own
// package cannot import) and each sample goes to the procedure whose source lines hold the instruction that ran.
// The share is of the time of mixer_render. A call of each alone is audio's benchmark_candidates_alone.
// Build with -debug for the lines:
// mirai test engine/audio bench_candidates --no-gpu --release -debug -define:AUDIO_BENCHMARK=true

@(private="file") CANDIDATE_PERIOD_US :: 500
@(private="file") CANDIDATE_SAMPLES :: 100_000

// The source lines of a procedure: from `name ::` at the start of a line to the first line after it that starts
// with }, the procedures nested in it included. A sample is of a candidate when the instruction that ran is in its
// lines, or in the lines of a procedure inlined into it: each inlined frame is read (DbgHelp's inline traces),
// since the line table of a function gives inlined code the line of its outermost call. DbgHelp makes this file
// Windows only.
@(private="file")
Candidate :: struct {label,file:string,first,last:int}

@(private="file")
candidate :: proc(label,file,source,name:string) -> (c:Candidate) {
    c.label,c.file=label,file
    rest:=source
    line:=0
    for text in strings.split_lines_iterator(&rest) {
        line+=1
        if c.first==0 {
            if strings.has_prefix(text,name) && strings.has_prefix(text[len(name):]," ::") {c.first=line}
            continue
        }
        if strings.has_prefix(text,"}") {c.last=line;break}
    }
    return
}

@(private="file")
Candidate_Line :: struct {file:string,line:int}

@(private="file")
Candidate_Sampling :: struct {
    sampler:platform.Sampler,
    threads:[1]platform.Sampler_Thread,
    samples:[]platform.Stack_Sample,
}

@(private="file")
candidate_clock :: proc "contextless" (data:rawptr) -> i64 {return time.tick_now()._nsec}

// Samples this thread until candidate_stop.
@(private="file")
candidate_start :: proc(s:^Candidate_Sampling) -> bool {
    s.samples=make([]platform.Stack_Sample,CANDIDATE_SAMPLES)
    s.threads[0]={os_id=sync.current_thread_id()}
    return platform.sampler_start(&s.sampler,{threads=s.threads[:],period_us=CANDIDATE_PERIOD_US,samples=s.samples,clock=candidate_clock})
}

foreign import dbghelp "system:Dbghelp.lib"

@(private="file",default_calling_convention="system")
foreign dbghelp {
    SymAddrIncludeInlineTrace :: proc(hProcess:win32.HANDLE,Address:win32.DWORD64) -> win32.DWORD ---
    SymQueryInlineTrace :: proc(hProcess:win32.HANDLE,StartAddress:win32.DWORD64,StartContext:win32.DWORD,StartRetAddress,CurAddress:win32.DWORD64,CurContext,CurFrameIndex:^win32.DWORD) -> win32.BOOL ---
    SymGetLineFromInlineContextW :: proc(hProcess:win32.HANDLE,dwAddr:win32.DWORD64,InlineContext:win32.ULONG,qwModuleBaseAddress:win32.DWORD64,pdwDisplacement:^win32.DWORD,Line:^win32.IMAGEHLP_LINEW64) -> win32.BOOL ---
}

// The lines of the instruction at address, the innermost inlined procedure's first, then its function's.
@(private="file")
candidate_lines :: proc(symbols:^platform.Sampler_Symbols,address:uintptr,allocator:=context.allocator) -> []Candidate_Line {
    out:=make([dynamic]Candidate_Line,allocator)
    base :: proc(file:string) -> string {
        at:=strings.last_index_any(file,"/\\")
        return file[at+1:] if at>=0 else file
    }
    process:=symbols.native.process
    at:=win32.DWORD64(address)
    if count:=SymAddrIncludeInlineTrace(process,at);count>0 {
        inline_context,index:win32.DWORD
        if SymQueryInlineTrace(process,at,0,at,at,&inline_context,&index) {
            for i in 0..<count {
                line:win32.IMAGEHLP_LINEW64
                line.SizeOfStruct=size_of(line)
                displacement:win32.DWORD
                if !SymGetLineFromInlineContextW(process,at,inline_context+i,0,&displacement,&line) {continue}
                file:=([^]u16)(line.FileName)
                length:=0
                for file[length]!=0 {length+=1}
                name,_:=win32.utf16_to_utf8(file[:length],allocator)
                append(&out,Candidate_Line{base(name),int(line.LineNumber)})
            }
        }
    }
    if symbol,ok:=platform.sampler_symbol(symbols,address,false,allocator);ok && symbol.line>0 {
        append(&out,Candidate_Line{base(symbol.file),symbol.line})
    }
    return out[:]
}

// Stops sampling; of the samples, how many ran in each candidate, and the lines and functions that took the most
// of them (the innermost lines, to see what the candidates leave out). Every sample counts, whether or not its stack
// unwinds: a procedure without unwind data ends the unwinding at its frame, so a test by the stack (the samples
// inside a step) would leave out the samples of such procedures. The caller samples only what it measures.
@(private="file")
candidate_stop :: proc(s:^Candidate_Sampling,candidates:[]Candidate,hits:[]int) -> (inside:int) {
    platform.sampler_stop(&s.sampler)
    defer delete(s.samples)
    arena:vmem.Arena
    if vmem.arena_init_growing(&arena)!=nil {return}
    defer vmem.arena_destroy(&arena)
    allocator:=vmem.arena_allocator(&arena)
    symbols:platform.Sampler_Symbols
    if !platform.sampler_symbols_open(&symbols) {return}
    defer platform.sampler_symbols_close(&symbols)
    names:=make(map[uintptr]string,allocator=allocator)
    known:=make(map[uintptr][]Candidate_Line,allocator=allocator)
    lines:=make(map[Candidate_Line]int,allocator=allocator)
    procedures:=make(map[string]int,allocator=allocator) // by the function that ran, inlined code in it
    for &sample in s.samples[:s.sampler.count] {
        if sample.depth==0 {continue}
        if _,ok:=names[sample.frames[0]];!ok {
            symbol,_:=platform.sampler_symbol(&symbols,sample.frames[0],false,allocator)
            names[sample.frames[0]]=symbol.name
        }
        inside+=1
        top,ok:=known[sample.frames[0]]
        if !ok {
            top=candidate_lines(&symbols,sample.frames[0],allocator)
            known[sample.frames[0]]=top
        }
        if len(top)>0 {lines[top[0]]+=1}
        procedures[names[sample.frames[0]]]+=1
        for c,i in candidates {
            for l in top {
                if l.file==c.file && l.line>=c.first && l.line<=c.last {hits[i]+=1;break}
            }
        }
    }
    Count :: struct {at:Candidate_Line,count:int}
    most:=make([dynamic]Count,allocator=allocator)
    for at,count in lines {append(&most,Count{at,count})}
    slice.sort_by(most[:],proc(a,b:Count) -> bool {return a.count>b.count})
    for l in most[:min(len(most),12)] {fmt.printfln("    %5.1f %%  %s:%d",100*f64(l.count)/f64(max(inside,1)),l.at.file,l.at.line)}
    for name,count in procedures {if count*50>=inside {fmt.printfln("    %5.1f %%  %s, the function",100*f64(count)/f64(max(inside,1)),name)}}
    files:=make(map[string]int,allocator=allocator)
    for at,count in lines {files[at.file]+=count}
    for file,count in files {if count*50>=inside {fmt.printfln("    %5.1f %%  %s, all of it",100*f64(count)/f64(max(inside,1)),file)}}
    if s.sampler.lost>0 || s.sampler.failed>0 {fmt.printfln("    %d samples lost, %d failed",s.sampler.lost,s.sampler.failed)}
    return
}

// Where spatial voice i is in run: around the listener, ahead, drifting, or 20 times as far (benchmark_test.odin's bench_place).
@(private="file")
candidate_place :: proc(i,run:int,far:bool) -> [3]f32 {
    near:=[3]f32{f32(i%5)*0.5-1+f32(run%100)*0.005,f32(i%3)*0.3-0.3,-1.5-f32(i%4)*0.25}
    return near*20 if far else near
}

@(private="file") AUDIO_BENCHMARK :: #config(AUDIO_BENCHMARK,false)

// The hot loops in the scenarios of audio's benchmark_mixing_ten_milliseconds, by chunks of 256 frames: 64 voices
// sending half of themselves to the room reverb of each model, and 64 spatial voices near the listener at each
// Eq_Depth.
@(test)
bench_candidates :: proc(t:^testing.T) {
    if !AUDIO_BENCHMARK {return}
    network_source:=#load("../../audio/reverb_network.odin",string)
    direct_source:=#load("../../audio/direct.odin",string)
    candidates:=[]Candidate{
        candidate("hadamard, inlined","reverb_network.odin",network_source,"hadamard"),
        candidate("eq_stages","direct.odin",direct_source,"eq_stages"),
    }
    for c in candidates {testing.expectf(t,c.first>0 && c.last>c.first,"%s: lines %d-%d",c.label,c.first,c.last)}
    FRAMES :: mixer.CHUNK_FRAMES
    RUNS :: 40000
    COUNT :: 64
    out:=make([]f32,FRAMES*2)
    defer delete(out)
    times:=make([]f64,RUNS)
    defer delete(times)
    // Near voices in sight need no EQ: the far ones (air) and the occluded ones run theirs.
    Case :: struct {name:string,reverb:bool,model:mixer.Reverb_Model,depth:mixer.Eq_Depth,far,occluded:bool}
    cases:=[]Case{
        {"Room_Reverb",true,.Network,.Steam_Audio,false,false},{"Room_Reverb",true,.Plate,.Steam_Audio,false,false},
        {"Speakers_Far",false,.Plate,.Steam_Audio,true,false},{"Speakers_Far",false,.Plate,.Deep,true,false},
        {"Speakers_Occluded",false,.Plate,.Steam_Audio,false,true},{"Speakers_Occluded",false,.Plate,.Deep,false,true},
    }
    for c in cases {
        m,error:=mixer.mixer_create({voice_capacity=COUNT,command_capacity=16384,output=.Speakers,eq_depth=c.depth,reverb_model=c.model})
        if !testing.expect_value(t,error,mixer.Error.None) {return}
        defer mixer.mixer_destroy(m)
        if c.reverb {testing.expect(t,mixer.reverb_set(m,{room_size=0.125,wet=1,width=1}))}
        RATE :: 48000
        wave:=make([]f32,RATE)
        defer delete(wave)
        for &x,i in wave {x=0.01*math.sin_f32(f32(i)*0.05)}
        mono,made:=mixer.sound_create(m,wave,1,RATE)
        if !testing.expect_value(t,made,mixer.Error.None) {return}
        voices:=make([]mixer.Voice,COUNT,context.temp_allocator)
        for &voice,i in voices {
            desc:=mixer.VOICE_DEFAULT
            desc.loop=true
            desc.pan=f32(i%9)/4-1
            desc.offset=f64(i)*0.003
            if c.reverb {desc.reverb=0.5} else {desc.spatial=true;desc.doppler=1;desc.position=candidate_place(i,0,c.far)}
            if c.occluded {desc.occlusion=1}
            voice=mixer.voice_play(m,mono,desc)
        }
        mixer.mixer_render(m,out)
        sampling:Candidate_Sampling
        if !testing.expect(t,candidate_start(&sampling)) {return}
        total:=f64(0)
        began:=time.tick_now()
        for &sample,run in times {
            if !c.reverb {
                for voice,i in voices {mixer.voice_set_position(m,voice,candidate_place(i,run,c.far),{1,0,0})}
                mixer.listener_set(m,{f32(run%50)*0.01,0,0},1)
            }
            start:=time.tick_now()
            mixer.mixer_render(m,out)
            sample=f64(time.duration_microseconds(time.tick_since(start)))
            total+=sample
        }
        wall:=time.duration_microseconds(time.tick_since(began))
        hits:=make([]int,len(candidates))
        defer delete(hits)
        slice.sort(times)
        fmt.printfln("BENCH candidates %s %v %v, %d voices: a chunk of %d frames %.1f us median (best %.1f)",c.name,c.model,c.depth,COUNT,FRAMES,times[RUNS/2],times[0])
        inside:=candidate_stop(&sampling,candidates,hits)
        // The samples cover the loop (wall), moving the voices too; the chunks took total of it.
        fmt.printfln("  the chunks: %.1f %% of the loop sampled",100*total/wall)
        for candidate,i in candidates {
            spent:=f64(hits[i])/f64(max(inside,1))*wall
            fmt.printfln("  %-40s %5.1f %% of the chunk (%d of %d samples), %.1f us a chunk",candidate.label,100*spent/total,hits[i],inside,spent/RUNS)
        }
    }
}
