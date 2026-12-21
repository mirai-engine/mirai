package build

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// What the last compile of a library took, kept beside its stamp: its wall
// time, the processor time of the compiler and of the linker it waited for,
// and the most memory the compiler held at once (bytes; 0 when the system did
// not say). The scheduler charges a compile its last peak and starts the
// longest first.
Compile_Usage :: struct {
    wall,cpu:time.Duration,
    peak:i64,
}

// The file of the usage of what a stamp stamps.
compile_usage_file :: proc(stamp:string,allocator:=context.temp_allocator) -> string {
    return strings.concatenate({strings.trim_suffix(stamp,".stamp"),".usage"},allocator)
}

// ok is false when the file is missing or is not three numbers.
compile_usage_read :: proc(file:string) -> (usage:Compile_Usage,ok:bool) {
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil {return}
    fields:=strings.fields(string(data),context.temp_allocator)
    if len(fields)!=3 {return}
    values:[3]i64
    for field,i in fields {
        values[i]=strconv.parse_i64(field) or_return
        if values[i]<0 {return}
    }
    return {wall=time.Duration(values[0]),cpu=time.Duration(values[1]),peak=values[2]},true
}

compile_usage_write :: proc(file:string,usage:Compile_Usage) {
    _=os.write_entire_file(file,fmt.tprintf("%d %d %d\n",i64(usage.wall),i64(usage.cpu),usage.peak))
}

// What a compiler that exited took.
@(private)
compile_usage_of :: proc(c:^Compile) -> Compile_Usage {
    return {wall=time.tick_since(c.started),cpu=c.process.cpu,peak=c.process.peak}
}

// Up to how many compilers at once Compile_Summary tells apart; more count
// as that many.
COMPILES_COUNTED :: 32

// What the compilers of a build took together: how long it ran each number
// of them at once, and its longest compile. The zero value is none.
Compile_Summary :: struct {
    count:int,
    cpu:time.Duration,
    peak:i64,                             // the largest peak of one
    at:[COMPILES_COUNTED+1]time.Duration, // at[n]: the time n compilers ran at once
    longest:time.Duration,
    longest_name:string,
    retried:int,                          // compiles that ran out of memory or crashed and ran again alone
    budget:i64,                           // the memory the compiles were charged against at the end (Compile_Room); 0 unknown
    running:int,
    since:time.Tick,                      // the last change of running
}

// A compiler starts (+1) or ends (-1).
@(private)
compile_summary_change :: proc(s:^Compile_Summary,delta:int) {
    now:=time.tick_now()
    if s.running>0 {s.at[min(s.running,COMPILES_COUNTED)]+=time.tick_diff(s.since,now)}
    s.running=max(s.running+delta,0)
    s.since=now
}

// A compiler ended, named after what it built.
@(private)
compile_summary_end :: proc(s:^Compile_Summary,name:string,usage:Compile_Usage,allocator:=context.allocator) {
    compile_summary_change(s,-1)
    s.count+=1
    s.cpu+=usage.cpu
    s.peak=max(s.peak,usage.peak)
    if usage.wall>s.longest {
        s.longest=usage.wall
        delete(s.longest_name,allocator)
        s.longest_name=strings.clone(name,allocator)
    }
}

// One line on what the compilers of a build took; "" when none ran.
compile_summary_text :: proc(s:Compile_Summary,allocator:=context.allocator) -> string {
    if s.count==0 {return ""}
    b:=strings.builder_make(allocator)
    fmt.sbprintf(&b,"%d compiles, %.1f s of processor, peak %.1f GiB; at once",s.count,time.duration_seconds(s.cpu),f64(s.peak)/(1<<30))
    first:=true
    for d,n in s.at {
        if n==0 || d<50*time.Millisecond {continue}
        fmt.sbprintf(&b,"%s %d%s: %.1f s",first?"":",",n,n==COMPILES_COUNTED?"+":"",time.duration_seconds(d))
        first=false
    }
    fmt.sbprintf(&b,"; longest %s %.1f s",s.longest_name,time.duration_seconds(s.longest))
    if s.budget>0 {fmt.sbprintf(&b,"; memory budget %.1f GiB",f64(s.budget)/(1<<30))}
    if s.retried>0 {fmt.sbprintf(&b,"; %d ran out of memory or crashed and ran again alone",s.retried)}
    return strings.to_string(b)
}
