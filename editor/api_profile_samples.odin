package editor

import "core:fmt"
import "core:slice"
import "core:strconv"
import "mirai:editor/api"
import "mirai:platform"
import "mirai:std/base"

// profile.samples: which functions the time of a capture went to, from the
// stacks profile.capture samples with samples:true, overall or inside one
// zone. A sample counts in the function on top of its stack (self) and once in
// every function of its stack (inclusive); it is inside a zone when that zone
// was open on its thread when it was taken, and one inside none is counted
// apart: a worker waiting for jobs is no time of the frame's work.

Api_Profile_Samples_Params :: struct {
    id:int `mirai:"optional,min=0,label=Capture; 0 is the last one"`,
    zone:[64]u8 `mirai:"optional,text,label=Only the samples taken inside this zone, or inside a zone it holds; empty: all of them"`,
    thread:[16]u8 `mirai:"optional,text,label=main, workers, or the number of one thread as threads gives it; empty: all"`,
    top:int `mirai:"optional,min=1,max=64,clamp,label=Functions listed"`,
    function:[PROFILE_FUNCTION_NAME]u8 `mirai:"optional,text,label=A function as it names them: its callers and callees too"`,
}
// A function next to another in the stacks: right outside it (a caller) or
// right inside it (a callee).
Api_Profile_Edge :: struct {
    name:string,
    samples:int `mirai:"label=Stacks with both, the one right inside the other: once each"`,
    share:f32 `mirai:"label=samples over the inclusive samples of the function asked about"`,
}
Api_Profile_Function :: struct {
    name:string `mirai:"label=The procedure, or its address when the module has no symbols"`,
    module:string `mirai:"optional,label=The file of the module of its code: two modules may have procedures of one name"`,
    file:string `mirai:"optional,label=Where it begins: the file of its first instruction"`,
    line:int `mirai:"optional,label=And its line, its declaration"`,
    self:int `mirai:"label=Samples it was on top of the stack in: its own time"`,
    inclusive:int `mirai:"label=Samples it was anywhere in the stack of, once each: with what it calls"`,
    self_ms:f32 `mirai:"label=Per frame: self samples times the period"`,
    inclusive_ms:f32 `mirai:"label=Per frame, as self_ms"`,
    share:f32 `mirai:"label=self over the samples asked for"`,
}
Api_Profile_Thread_Samples :: struct {
    thread:int `mirai:"label=0 the main one, the workers after it"`,
    samples:int,
}
Api_Profile_Samples :: struct {
    id:int,
    samples:int `mirai:"label=Taken inside a zone, of what was asked for: the functions are of these"`,
    outside:int `mirai:"label=Taken inside no zone: threads waiting for work, mostly; in no function"`,
    lost:int `mirai:"label=Samples the capture had no room for"`,
    period_us:int,
    clock:string `mirai:"label=cpu: a thread is sampled as it runs (Linux, TASK_CLOCK); wall: every period, a waiting thread too (Windows). Compare captures of one clock"`,
    stopped_us:f32 `mirai:"label=Per sample, the thread sampled stood still this long: what sampling costs it"`,
    unwind_us:f32 `mirai:"label=Per sample, unwinding its stack on the sampler's thread"`,
    functions:[]Api_Profile_Function `mirai:"label=By self, the most first"`,
    ignored:[]string `mirai:"optional,label=Names profile.ignore leaves out: functions among them are not listed"`,
    ignored_samples:int `mirai:"optional,label=Samples whose function on top is ignored: left out of samples and the shares"`,
    callers:[]Api_Profile_Edge `mirai:"optional,label=Of function: who calls it, the most first"`,
    callees:[]Api_Profile_Edge `mirai:"optional,label=Of function: what it calls, the most first"`,
    threads:[]Api_Profile_Thread_Samples `mirai:"label=The threads sampled and how many of the samples asked for each has: thread takes the number"`,
}

// Names an address of a sample; returned: a return address. ok false: no symbol.
Profile_Symbolize :: #type proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool)

// The symbols of this process that profile_symbols_open opened for this call,
// which context.user_ptr carries down to here (none: modules and offsets).
profile_symbolize :: proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool) {
    closed:platform.Sampler_Symbols
    symbols:=(^platform.Sampler_Symbols)(context.user_ptr)
    if symbols==nil {symbols=&closed}
    symbol,found:=platform.sampler_symbol(symbols,address,returned)
    return symbol.name,symbol.file,symbol.line,found
}

// Opens symbols for what profile_symbolize names in the context set from
// here on: profile_symbols_open(&symbols); defer platform.sampler_symbols_close(&symbols).
profile_symbols_open :: proc(symbols:^platform.Sampler_Symbols) -> rawptr {
    platform.sampler_symbols_open(symbols)
    return symbols
}

// The code was reloaded after c began: the addresses of its samples may hold
// other code now, which their names would be of.
profile_code_reloaded :: proc(s:^Session,c:^Profile_Capture) -> bool {return c.run.library_generation!=s.library_generation}

profile_code_reloaded_text :: proc(c:^Profile_Capture) -> string {
    return fmt.tprintf("The code was reloaded after capture %d began: the addresses of its samples may now hold other code. Capture again",c.id)
}

@(private)
api_profile_samples :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Profile_Samples_Params)
    c:=api_profile_get(s,call,p.id)
    if c==nil {return}
    if profile_code_reloaded(s,c) {api.call_fail(call,api.INVALID_PARAMS,profile_code_reloaded_text(c));return}
    symbols:platform.Sampler_Symbols
    context.user_ptr=profile_symbols_open(&symbols)
    defer platform.sampler_symbols_close(&symbols)
    ignored:=profile_ignored_names(&s.profiles)
    out,error:=profile_samples_out(c,base.text_get(p.zone[:]),base.text_get(p.thread[:]),p.top if p.top>0 else 8,profile_symbolize,ignored)
    out.ignored=ignored
    if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    if function:=base.text_get(p.function[:]);function!="" {
        out.callers,out.callees,error=profile_samples_edges(c,base.text_get(p.zone[:]),base.text_get(p.thread[:]),function,PROFILE_EDGES,profile_symbolize)
        if error!="" {api.call_fail(call,api.INVALID_PARAMS,error);return}
    }
    api.call_result(call,Api_Profile_Samples)^=out
}

// ignored (profile.ignore): the samples whose function on top is one of them
// leave the count and the shares, and those functions the list.
profile_samples_out :: proc(c:^Profile_Capture,zone,thread:string,top:int,symbolize:Profile_Symbolize,ignored:[]string=nil) -> (out:Api_Profile_Samples,error:string) {
    context.allocator=context.temp_allocator
    inside,outside,problem:=profile_samples_inside(c,zone,thread)
    if problem!="" {return {},problem}
    out.id,out.lost,out.period_us=c.id,c.samples_lost,c.sample_period_us
    out.clock="cpu" when ODIN_OS==.Linux else "wall"
    if taken:=len(c.samples);taken>0 {
        out.stopped_us=f32(f64(c.sample_stopped_ns)/f64(taken)/1000)
        out.unwind_us=f32(f64(c.sample_unwind_ns)/f64(taken)/1000)
    }
    out.samples,out.outside=len(inside),outside
    Count :: struct {self,inclusive:int}
    counts:=make(map[string]Count)
    names:Profile_Symbol_Names
    seen:[platform.SAMPLE_FRAMES]string
    per_thread:=make(map[int]int)
    for index in inside {
        sample:=&c.samples[index]
        if len(ignored)>0 && len(sample.frames)>0 && profile_name_in(ignored,profile_symbol_name(&names,symbolize,sample.frames[0],false)) {
            out.samples-=1
            out.ignored_samples+=1
            continue
        }
        per_thread[sample.thread]+=1
        unique:=0
        for address,i in sample.frames {
            name:=profile_symbol_name(&names,symbolize,address,i>0)
            if i==0 {
                count:=counts[name]
                count.self+=1
                counts[name]=count
            }
            if slice.contains(seen[:unique],name) {continue}
            seen[unique]=name
            unique+=1
            count:=counts[name]
            count.inclusive+=1
            counts[name]=count
        }
    }
    frames:=f64(max(len(c.frames),1))
    period_ms:=f64(c.sample_period_us)/1000
    list:=make([dynamic]Api_Profile_Function)
    for name,count in counts {
        if profile_name_in(ignored,name) {continue}
        f:=Api_Profile_Function{name=name,self=count.self,inclusive=count.inclusive,
            self_ms=profile_ms(f64(count.self)*period_ms/frames),inclusive_ms=profile_ms(f64(count.inclusive)*period_ms/frames),
            share=profile_ms(f64(count.self)/f64(max(out.samples,1)))}
        if place,found:=names.places[name];found {f.file,f.line=place.file,place.line}
        f.module=names.modules[name]
        append(&list,f)
    }
    slice.sort_by(list[:],proc(a,b:Api_Profile_Function) -> bool {
        if a.self!=b.self {return a.self>b.self}
        if a.inclusive!=b.inclusive {return a.inclusive>b.inclusive}
        return a.name<b.name // the same order every time: counts is a map
    })
    out.functions=list[:min(len(list),top)]
    threads:=make([dynamic]Api_Profile_Thread_Samples)
    for thread,samples in per_thread {append(&threads,Api_Profile_Thread_Samples{thread,samples})}
    slice.sort_by(threads[:],proc(a,b:Api_Profile_Thread_Samples) -> bool {return a.thread<b.thread})
    out.threads=threads[:]
    return
}

PROFILE_EDGES :: 16 // callers and callees of a function listed

// The callers and the callees of function in the samples of zone and thread,
// as Luke Stackwalker's callers of a function: each stack with function
// counts once for the function right outside it and once for the one right
// inside it (none when it is on top), the most first.
profile_samples_edges :: proc(c:^Profile_Capture,zone,thread,function:string,top:int,symbolize:Profile_Symbolize) -> (callers,callees:[]Api_Profile_Edge,error:string) {
    context.allocator=context.temp_allocator
    inside,_,problem:=profile_samples_inside(c,zone,thread)
    if problem!="" {return nil,nil,problem}
    names:Profile_Symbol_Names
    outer:=make(map[string]int)
    inner:=make(map[string]int)
    holding:=0
    seen_outer,seen_inner:[platform.SAMPLE_FRAMES]string
    for index in inside {
        frames:=c.samples[index].frames
        found:=false
        outers,inners:=0,0
        for address,i in frames {
            if profile_symbol_name(&names,symbolize,address,i>0)!=function {continue}
            found=true
            if i+1<len(frames) {
                name:=profile_symbol_name(&names,symbolize,frames[i+1],true)
                if !slice.contains(seen_outer[:outers],name) {seen_outer[outers]=name;outers+=1;outer[name]+=1}
            }
            if i>0 {
                name:=profile_symbol_name(&names,symbolize,frames[i-1],i-1>0)
                if !slice.contains(seen_inner[:inners],name) {seen_inner[inners]=name;inners+=1;inner[name]+=1}
            }
        }
        if found {holding+=1}
    }
    if holding==0 {return nil,nil,fmt.tprintf("No sample of capture %d has %q in its stack: profile.samples lists the functions",c.id,function)}
    list :: proc(counts:map[string]int,holding,top:int) -> []Api_Profile_Edge {
        edges:=make([dynamic]Api_Profile_Edge)
        for name,samples in counts {append(&edges,Api_Profile_Edge{name,samples,profile_ms(f64(samples)/f64(holding))})}
        slice.sort_by(edges[:],proc(a,b:Api_Profile_Edge) -> bool {return a.samples!=b.samples?a.samples>b.samples:a.name<b.name})
        return edges[:min(len(edges),top)]
    }
    return list(outer,holding,top),list(inner,holding,top),""
}

// Names of addresses, each symbolized once, and where each name is.
Profile_Symbol_Names :: struct {
    names:map[[2]uintptr]string, // (address, returned) -> name
    places:map[string]Profile_Place,
    modules:map[string]string, // name -> the module of its code
}
Profile_Place :: struct {file:string,line:int}

// The name of address, a return address when returned; its address when it has no symbol.
profile_symbol_name :: proc(n:^Profile_Symbol_Names,symbolize:Profile_Symbolize,address:uintptr,returned:bool) -> string {
    key:=[2]uintptr{address,uintptr(returned)}
    if name,found:=n.names[key];found {return name}
    name,file,line,ok:=symbolize(address,returned)
    if !ok || name=="" {name=fmt.tprintf("0x%x",address)}
    n.names[key]=name
    if name not_in n.modules {
        at:=address-(1 if returned else 0)
        n.modules[name]=platform.sampler_module(at)
        // Where the function is: the line of its first instruction, its
        // declaration, when its unwind data gives its start; else this one's.
        place:=Profile_Place{file,line} if ok else {}
        if begin,_,known:=platform.sampler_function(at);known {
            if _,start_file,start_line,named:=symbolize(begin,false);named && start_file!="" {place={start_file,start_line}}
        }
        if place.file!="" {n.places[name]=place}
    }
    return name
}

// The samples of c taken inside zone, or inside a zone it holds, of thread
// (main, workers, or both when empty), by their index in c.samples; outside:
// those of thread taken inside no zone at all, a thread waiting for work
// mostly. In the temporary allocator.
profile_samples_inside :: proc(c:^Profile_Capture,zone,thread:string) -> (inside:[]int,outside:int,error:string) {
    context.allocator=context.temp_allocator
    // A thread by its number (as profile.samples threads gives it), main or workers.
    number:=-1
    if thread!="" && thread!="main" && thread!="workers" {
        parsed,parsed_ok:=strconv.parse_int(thread,10)
        if !parsed_ok || parsed<0 {return nil,0,"thread is main, workers or the number of one thread"}
        number=parsed
    }
    if c.sampling_failed {
        return nil,0,fmt.tprintf("Capture %d asked for samples, but the sampler could not start on this system (Linux: perf_event_open was refused, see /proc/sys/kernel/perf_event_paranoid; macOS and ARM64: not supported yet)",c.id)
    }
    if !c.sampled {return nil,0,fmt.tprintf("Capture %d sampled no stacks: record with profile.capture samples:true",c.id)}
    wanted:=-1
    if zone!="" {
        for name,i in c.names {if name==zone {wanted=i;break}}
        if wanted<0 {return nil,0,fmt.tprintf("No zone %q in capture %d: profile.summary lists them",zone,c.id)}
    }
    // Zones and samples of each thread by time, swept together: the zones open
    // when a sample was taken are those begun before it and not ended yet.
    zones:=slice.clone(c.zones)
    slice.sort_by(zones,proc(a,b:Profile_Zone_Record) -> bool {
        if a.thread!=b.thread {return a.thread<b.thread}
        if a.start_ns!=b.start_ns {return a.start_ns<b.start_ns}
        return a.depth<b.depth
    })
    Key :: struct {thread:int,ns:i64,index:int}
    order:=make([]Key,len(c.samples))
    for sample,i in c.samples {order[i]={sample.thread,sample.ns,i}}
    slice.sort_by(order,proc(a,b:Key) -> bool {return a.thread!=b.thread?a.thread<b.thread:a.ns<b.ns})
    found:=make([dynamic]int,0,len(c.samples))
    Open :: struct {name:int,end_ns:i64}
    open:[PROFILE_DEPTH_MAX]Open
    height,next,current:=0,0,-1
    for key in order {
        sample:=&c.samples[key.index]
        if thread=="main" && sample.thread!=0 {continue}
        if thread=="workers" && sample.thread==0 {continue}
        if number>=0 && sample.thread!=number {continue}
        if sample.thread!=current {
            current,height=sample.thread,0
            for next<len(zones) && zones[next].thread<current {next+=1}
        }
        for next<len(zones) && zones[next].thread==current && zones[next].start_ns<=sample.ns {
            // A zone takes the place of its depth: what was open there or deeper ended.
            z:=zones[next]
            depth:=clamp(z.depth,0,PROFILE_DEPTH_MAX-1)
            for level in height..<depth {open[level]={name=-1}}
            open[depth]={z.name,z.start_ns+z.ns}
            height=depth+1
            next+=1
        }
        for height>0 && open[height-1].end_ns<=sample.ns {height-=1}
        // Outside every zone a thread waits for work, or runs what no zone
        // measures: counted apart, not in the functions.
        if height==0 {
            if wanted<0 {outside+=1}
            continue
        }
        held:=wanted<0
        for o in open[:height] {held||=o.name==wanted}
        if held {append(&found,key.index)}
    }
    return found[:],outside,""
}
