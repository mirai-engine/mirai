package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

@(private="file")
near :: proc(a,b:f64) -> bool {return abs(a-b)<1e-9}

// A summary as profile.capture answers it, with what the comparison reads.
@(private="file")
summary_of :: proc(frame,cpu,gpu,game,shadows:f64,zones:string) -> (s:Bench_Summary) {
    text:=fmt.tprintf(`{{"id":1,"frame":{{"count":240,"p50_ms":%f,"p95_ms":%f,"cpu_ms":%f,"gpu_ms":%f}},"parts":[{{"name":"game","mean_ms":%f,"p95_ms":1}},{{"name":"audio","mean_ms":0.0001}}],"gpu":[{{"name":"shadows","mean_ms":%f}}],"zones":[%s],"notes":["Headless"]}}`,frame,frame+2,cpu,gpu,game,shadows,zones)
    serial.text_decode(text,&s,context.temp_allocator,skip_unknown=true)
    return
}

@(private="file")
line_named :: proc(lines:[]Bench_Line,section:Bench_Section,name:string) -> (l:Bench_Line,found:bool) {
    for candidate in lines {
        if candidate.section==section && candidate.name==name {return candidate,true}
    }
    return
}

// head, base, base, head: neither build always measures first nor right after the other.
@(test)
bench_pairs_alternate_which_build_measures_first :: proc(t:^testing.T) {
    order:=bench_order(4,context.temp_allocator)
    testing.expect(t,slice.equal(order,[]int{0,1,1,0,0,1,1,0}),fmt.tprint(order))
    testing.expect_value(t,len(bench_order(1,context.temp_allocator)),2)
}

@(test)
bench_options_take_the_defaults_and_say_what_is_wrong :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    o,error:=bench_options({})
    testing.expect_value(t,error,"")
    testing.expect_value(t,o.folder,".")
    testing.expect_value(t,o.base,"main")
    testing.expect_value(t,o.size,BENCH_SIZE)
    testing.expect_value(t,o.pairs,BENCH_PAIRS)
    testing.expect_value(t,o.frames,BENCH_FRAMES)

    o,error=bench_options({"demo","--base","abc123","--scene","scenes/night.scene","--camera","-2,7.5,7,0.5,0.8,-8,60","--size","1920x1080","--pairs","3","--frames","120","--warmup","0","--out","bin/x"})
    testing.expect_value(t,error,"")
    testing.expect_value(t,o.folder,"demo")
    testing.expect_value(t,o.base,"abc123")
    if testing.expect_value(t,len(o.cases),1) {
        testing.expect(t,bench_case_same(o.cases[0],{"scenes/night.scene",{-2,7.5,7,0.5,0.8,-8,60},""}),fmt.tprint(o.cases))
    }
    testing.expect_value(t,o.size,[2]int{1920,1080})
    testing.expect_value(t,o.pairs,3)
    testing.expect_value(t,o.frames,120)
    testing.expect_value(t,o.warmup,0)
    testing.expect_value(t,o.out,"bin/x")

    release,_:=bench_options({"--release"})
    _,error=bench_options({"--dev"})
    testing.expect(t,!o.release && release.release && error!="","both builds are dev unless --release says otherwise, and --dev is no option")

    wrong:=[?][]string{
        {"demo","other"},{"--pairs","1"},{"--frames","10"},{"--pairs","x"},{"--camera","1,2,3"},
        {"--camera","0,0,0,1,1,1,200"},{"--size","10x10"},{"--fast"},{"--base"},
        {"--preset","Epic"},{"--preset","Low,"},{"--preset","Low,Low"},
        {"--baseline","main.json","--base","main"},{"--baseline","main.json","--save-baseline","other.json"},
    }
    for args in wrong {
        _,error=bench_options(args)
        testing.expectf(t,error!="","%v is wrong",args)
    }
}

// One opening measures several cases: --scene and --camera again begin another
// view, a camera stays with the scene before it, and each view takes every preset.
@(test)
bench_options_make_the_cases_of_one_opening :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    one,two:=[]f64{0,0,0,1,1,1},[]f64{2,2,2,3,3,3}
    CAMERA_ONE,CAMERA_TWO :: "0,0,0,1,1,1","2,2,2,3,3,3"
    cases:=[?]struct {args:[]string,expected:[]Bench_Case}{
        {{},{{}}},
        {{"--scene","a","--scene","b"},{{scene="a"},{scene="b"}}},
        {{"--camera",CAMERA_ONE,"--scene","a"},{{"a",one,""}}},
        {{"--scene","a","--camera",CAMERA_ONE,"--camera",CAMERA_TWO,"--scene","b"},{{"a",one,""},{"a",two,""},{scene="b"}}},
        {{"--preset","Low,High"},{{preset="Low"},{preset="High"}}},
        // The start scene, which nothing opens, is measured before any other.
        {{"--camera",CAMERA_ONE,"--camera",CAMERA_TWO,"--scene","a","--preset","Low,High"},{{"",one,"Low"},{"",one,"High"},{"a",two,"Low"},{"a",two,"High"}}},
    }
    for c in cases {
        o,error:=bench_options(c.args)
        same:=error=="" && len(o.cases)==len(c.expected)
        for what,i in o.cases {same&&=i<len(c.expected) && bench_case_same(what,c.expected[i])}
        testing.expectf(t,same,"%v: %v %s",c.args,o.cases,error)
    }
    many:=make([dynamic]string)
    for _ in 0..=BENCH_CASES {append(&many,"--scene","a")}
    _,error:=bench_options(many[:])
    testing.expect(t,error!="","more cases than one opening measures")
}

// A pair another program used the GPU during is measured once more, and only it.
@(test)
a_pair_measured_beside_another_program_is_measured_once_more :: proc(t:^testing.T) {
    cases:=[?]struct {before,after:bool,attempt:int,verdict:Bench_Pair}{
        {false,false,0,.Kept},{false,false,1,.Kept},
        {true,false,0,.Again},{false,true,0,.Again},{true,true,0,.Again},
        {true,false,1,.Loaded},{false,true,1,.Loaded},
    }
    for c in cases {testing.expectf(t,bench_pair_verdict(c.before,c.after,c.attempt)==c.verdict,"%v",c)}
}

// What the base measured comes back from its file with the options it was
// measured with, and compares only with a head asked the same.
@(test)
a_saved_baseline_compares_only_with_what_it_measured :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    scratch:=base.test_folder(t,"bench-baseline")
    if scratch=="" {return}
    report:=Bench_Report{project="demo",date="2026-12-21 10:00:00 UTC",size={1280,720},scale=67,pairs=2,frames=120,warmup=90}
    report.runs={{name="head",commit="new"},{name="base",commit="old"}}
    report.cases={
        {what={"a.scene",{0,0,0,1,1,1},"Low"},rendered={{857,482},{858,483}},memory={{1,2,3},{4,5,6}}},
        {what={preset="High"}},
    }
    for &c in report.cases {
        for name,i in ([]string{"head","base","base","head"}) {append(&c.captures,Bench_Capture{name,i/2+1,serial.Json(fmt.aprintf(`{{"id":%d}}`,i))})}
    }
    path:=join(scratch,"main.json")
    write :: proc(t:^testing.T,path:string,saved:Bench_Baseline) -> bool {
        text,ok:=serial.text_encode(saved,.Pretty,sparse=true)
        return testing.expect(t,ok && os.write_entire_file(path,text)==nil)
    }
    kept:=bench_baseline_of(report)
    if !write(t,path,kept) {return}
    saved,problem:=bench_baseline_load(path)
    if !testing.expect_value(t,problem,"") {return}
    testing.expect_value(t,saved.build.commit,"old")
    if !testing.expect_value(t,len(saved.cases),2) || !testing.expect_value(t,len(saved.cases[0].captures),2) {return}
    testing.expect(t,api_id(saved.cases[0].captures[0])==1 && api_id(saved.cases[0].captures[1])==2,"the captures of the base, in order")
    testing.expect(t,saved.cases[0].rendered=={858,483} && saved.cases[0].memory=={4,5,6})

    asked,error:=bench_options({"demo","--baseline",path},&saved)
    testing.expect_value(t,error,"")
    testing.expect(t,asked.size=={1280,720} && asked.scale==67 && asked.pairs==2 && asked.frames==120 && asked.warmup==90 && len(asked.cases)==2,fmt.tprint(asked))
    testing.expect_value(t,bench_baseline_problem(saved,asked,"demo"),"")
    testing.expect(t,strings.contains(bench_baseline_problem(saved,asked,"other"),"project"))
    Case :: struct {args:[]string,says:string}
    for c in ([]Case{
        {{"--preset","High"},""},{{"--pairs","5"},""},
        {{"--preset","Medium"},"did not measure"},{{"--scene","b.scene"},"did not measure"},
        {{"--size","1920x1080"},"rendered"},{{"--scale","100"},"rendered"},
        {{"--frames","240"},"frames"},{{"--warmup","0"},"warmed up"},{{"--release"},"built"},
    }) {
        o,wrong:=bench_options(c.args,&saved)
        testing.expect_value(t,wrong,"")
        said:=bench_baseline_problem(saved,o,"demo")
        testing.expectf(t,said=="" && c.says=="" || c.says!="" && strings.contains(said,c.says),"%v: %q",c.args,said)
    }

    older:=kept
    older.version-=1
    if !write(t,path,older) {return}
    _,problem=bench_baseline_load(path)
    testing.expect(t,strings.contains(problem,"version"),problem)
    one:=kept
    one.cases=[]Bench_Baseline_Case{{what=kept.cases[0].what,captures=kept.cases[0].captures[:1]}}
    if !write(t,path,one) {return}
    for file in ([]string{path,join(scratch,"missing.json")}) {
        _,problem=bench_baseline_load(file)
        testing.expect(t,problem!="",file)
    }
}

@(private="file")
api_id :: proc(text:serial.Json) -> int {
    value:struct {id:int}
    if serial.text_decode(string(text),&value,context.temp_allocator)!="" {return -1}
    return value.id
}

// Against a baseline no capture has a pair: the change is that of the medians,
// and its range that of any two captures, however many each side has.
@(test)
bench_line_against_a_baseline_reads_the_medians :: proc(t:^testing.T) {
    l:=bench_line({section=.Frame,name="frame p50",values={{10,10.2,9.8},{11,11.4}}},false)
    testing.expect(t,near(l.delta,-1.2) && near(l.low,-1.6) && near(l.high,-0.8),fmt.tprint(l))
    testing.expect_value(t,l.pairs,2)
    testing.expect_value(t,bench_line({values={{1,2},{math.nan_f64(),math.nan_f64()}}},false).pairs,0)
}

// The median of what is there and the median of the distances to it.
@(test)
bench_stat_is_the_median_and_its_median_distance :: proc(t:^testing.T) {
    s:=bench_stat({3,1,2,math.nan_f64(),10})
    testing.expect_value(t,s.count,4)
    testing.expect(t,near(s.median,2.5),fmt.tprint(s))
    testing.expect(t,near(s.spread,1),fmt.tprint(s)) // distances 0.5 1.5 0.5 7.5
    s=bench_stat({5,7,6})
    testing.expect(t,near(s.median,6) && near(s.spread,1),fmt.tprint(s))
    testing.expect_value(t,bench_stat({math.nan_f64()}).count,0)
}

// The change of a measure is the median of the differences of its pairs,
// with the smallest and the largest; a pair where a capture lacks it does not count.
@(test)
bench_line_reads_the_change_from_the_pairs :: proc(t:^testing.T) {
    nan:=math.nan_f64()
    l:=bench_line({section=.Frame,name="frame p50",values={{10,10.2,9.8,7},{11,11.1,10.9,nan}}})
    testing.expect_value(t,l.pairs,3)
    testing.expect(t,near(l.delta,-1),fmt.tprint(l))
    testing.expect(t,near(l.low,-1.1) && near(l.high,-0.9),fmt.tprint(l))
    testing.expect(t,near(l.base.median,11),fmt.tprint(l))
    testing.expect(t,near(l.delta_pct,-100.0/11),fmt.tprint(l))
    testing.expect_value(t,l.head.count,4)
}

// The frame comes first and as it is; the functions are those every capture
// has, by how much they changed; what no build spends a microsecond on is out.
@(test)
bench_lines_keep_what_says_something :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    head:=[]Bench_Summary{
        summary_of(10,6,9,1.0,2.0,`{"name":"a","thread":"main","self_ms":1},{"name":"job","thread":"workers","self_ms":0.5},{"name":"sometimes","thread":"main","self_ms":3}`),
        summary_of(10.2,6.1,9.1,1.1,2.1,`{"name":"a","thread":"main","self_ms":1.1},{"name":"job","thread":"workers","self_ms":0.6}`),
    }
    base:=[]Bench_Summary{
        summary_of(11,7,9,1.5,2.0,`{"name":"a","thread":"main","self_ms":2},{"name":"job","thread":"workers","self_ms":0.5},{"name":"sometimes","thread":"main","self_ms":3}`),
        summary_of(11.1,7.1,9.2,1.6,2.0,`{"name":"a","thread":"main","self_ms":2.1},{"name":"job","thread":"workers","self_ms":0.5}`),
    }
    head[0].frame.over_budget,head[0].frame.longest_block.ms=4,43
    head[1].frame.over_budget,head[1].frame.longest_block.ms=2,21
    lines:=bench_lines(bench_rows(head,base))
    testing.expect_value(t,lines[0].name,"frame p50")
    testing.expect_value(t,lines[1].name,"frame p95")
    frame,_:=line_named(lines,.Frame,"frame p50")
    testing.expect(t,near(frame.delta,-0.95),fmt.tprint(frame))
    count,_:=line_named(lines,.Counts,"frames over 16.667 ms")
    block,_:=line_named(lines,.Frame,"longest block over 60 Hz")
    testing.expect_value(t,count.delta,3)
    testing.expect_value(t,block.delta,32)
    _,counts:=line_named(bench_lines(bench_rows(base,base)),.Counts,"frames over 16.667 ms")
    testing.expect(t,counts,"zero frames over budget is a measurement")
    _,audio:=line_named(lines,.Parts,"audio")
    testing.expect(t,!audio,"a part of a tenth of a microsecond says nothing")
    _,sometimes:=line_named(lines,.Zones,"sometimes")
    testing.expect(t,!sometimes,"a function that a capture lacks has no change to read")
    zones:=make([dynamic]Bench_Line)
    for l in lines {if l.section==.Zones {append(&zones,l)}}
    testing.expect_value(t,len(zones),2)
    testing.expect_value(t,zones[0].name,"a")
    testing.expect_value(t,zones[1].thread,"workers")
    shadows,_:=line_named(lines,.Passes,"shadows")
    testing.expect(t,near(shadows.base.median,2) && near(shadows.delta,0.05),fmt.tprint(shadows))
}

// The table is Markdown for a report: a dash where a
// build lacks a measure, prose within BENCH_LINE characters.
@(test)
bench_markdown_is_a_table_for_the_benchmarks :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    nan:=math.nan_f64()
    report:=Bench_Report{project="demo",date="2026-10-27 12:00:00 UTC",device="NVIDIA GeForce RTX 4070",size={1440,900},pairs=2,frames=240,warmup=600}
    report.runs={{name="head",commit="abc+changes"},{name="base",commit="def"}}
    report.comparable=true
    result:=Bench_Result{what={"scenes/night.scene",{-2,7.5,7,0.5,0.8,-8,60},"High"},comparable=true,memory={{10,200,300},{8,125,250}}}
    rows:=[]Bench_Row{
        {section=.Frame,name="frame p50",values={{10,10.2},{11,11.1}}},
        {section=.Passes,name="new pass",values={{0.5,0.5},{nan,nan}}},
        {section=.Zones,name="job",thread="workers",values={{1,1},{1.5,1.5}}},
    }
    result.lines=bench_lines(rows)
    append(&result.warnings,strings.repeat("a long warning ",12))
    report.cases={result}
    text:=bench_markdown(report)
    testing.expect(t,!strings.contains(text,"Case 1") && strings.contains(text,"preset High"),text)
    testing.expect(t,strings.contains(text,"## demo: `abc+changes` against `def`"),text)
    testing.expect(t,strings.contains(text,"| Frame, ms | base | head | Δ | Δ % | Δ per pair |"),text)
    testing.expect(t,strings.contains(text,"| frame p50 | 11.050 ± 0.050 | 10.100 ± 0.100 | -0.950 | -8.6 % | -1.000 to -0.900 |"),text)
    testing.expect(t,strings.contains(text,"| `new pass` | — | 0.500 ± 0.000 | — | — | — |"),text)
    testing.expect(t,strings.contains(text,"| `job` (workers) |"),text)
    testing.expect(t,strings.contains(text,"| head | 10.00 | 200.00 | 300.00 |"),text)
    testing.expect(t,strings.contains(text,"| base | 8.00 | 125.00 | 250.00 |"),text)
    testing.expect(t,strings.contains(text,"Warnings:"),text)
    for line in strings.split_lines(text) {
        if strings.has_prefix(line,"|") {continue}
        testing.expectf(t,strings.rune_count(line)<=BENCH_LINE,"a line of %d characters: %s",strings.rune_count(line),line)
    }
    // Each case has its own table, and a rejected one leaves those of the others.
    report.cases,report.comparable={result,{what={preset="Low"}}},false
    text=bench_markdown(report)
    first,second:=strings.index(text,"### Case 1 of 2"),strings.index(text,"### Case 2 of 2")
    testing.expect(t,first>0 && second>first && strings.contains(text[first:second],"| frame p50 |") && strings.contains(text[second:],"Comparison rejected"),text)
    // A baseline is never read as pairs.
    report.cases,report.comparable,report.baseline={result},true,"2026-10-20 09:00:00 UTC"
    text=bench_markdown(report)
    testing.expect(t,strings.contains(text,"not paired") && strings.contains(text,"2026-10-20") && strings.contains(text,"| Δ range |") && !strings.contains(text,"alternating pairs"),text)
}

@(test)
bench_rejects_partial_or_uncertified_captures :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    good:=Bench_Summary{state="Done",comparable=true,frames_requested=3,frames_recorded=3,
        frame={count=3,gpu_frames=3},conditions=`{"device":"GPU"}`}
    testing.expect_value(t,bench_problem(good,3),"")
    for i in 0..<10 {
        s:=good
        switch i {
        case 0: s.lost_zones=62885
        case 1: s.frames_recorded-=1
        case 2: s.frames_requested+=1
        case 3: s.frame.gpu_frames-=1
        case 4: s.comparable=false
        case 5: s.state="Stopped"
        case 6: s.conditions=""
        case 7: s.lost_passes=1
        case 8: s.losses={{"Cold","idle"}}
        case 9: s.lost_transfers=42
        }
        testing.expectf(t,bench_problem(s,3)!="","case %d",i)
    }
}

// Both builds, and every pair within a build, need the same captured view and cache state.
@(test)
bench_conditions_warn_when_the_builds_were_measured_apart :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    good:=`{"state":"Done","comparable":true,"frames_requested":30,"frames_recorded":30,
        "conditions":{"optimization":"Minimal","debug":false,"write_checks":false,
            "validation":false,"device_type":"Discrete","refresh_hz":0,
            "backend":"Vulkan","device":"GPU","mode":"Edit","manual":true,"headless":true,
            "window":[1628,804],"render":[1280,720],"preset":"Medium","resolution":0,
            "vsync":true,"frame_limit":60,"document":"lake.scene","entities":10,"workers":7},
        "gpu":[{"name":"resolve","mean_ms":1}],
        "run":{"engine":"abc","project":"xyz","pipeline_store":"Read","tick_before":0,
            "resized":false,"camera":{"position":[1,2,3],"forward":[0,0,-1],
            "up":[0,1,0],"fov_deg":70}},
        "frame":{"count":30,"gpu_frames":30,"mean_ms":10,"p50_ms":10,"p95_ms":11,"p99_ms":12,
            "max_ms":12,"budget_ms":16.667,"over_budget":0,
            "longest_block":{"first":-1,"frames":0,"ms":0}}}`
    head,problem:=bench_summary(good)
    if !testing.expect_value(t,problem,"") {return}
    initial:=Bench_Result{comparable=true}
    first:=bench_conditions(&initial,nil,head,"head pair 1",30)
    testing.expect_value(t,first["conditions.device"],`"GPU"`)
    testing.expectf(t,initial.comparable && len(initial.warnings)==0,"%v",initial.warnings)
    Case :: struct {from,to,warning:string,comparable:bool}
    for c in ([]Case{
        {"Read","Read","",true},
        {"abc","def","run.engine",true},
        {"xyz","qrs","run.project",true},
        {`"entities":10`,`"entities":12`,"conditions.entities",true},
        {`"workers":7`,`"workers":4`,"conditions.workers",true},
        {`"workers":7`,`"workers":7,"thermal":"Unknown"`,"",true},
        {`"workers":7`,`"workers":7,"samples":false`,"",true},
        {`"workers":7`,`"workers":7,"samples":true`,"conditions.samples",false},
        {`"workers":7`,`"workers":7,"frame_only":false`,"",true},
        {`"workers":7`,`"workers":7,"frame_only":true`,"conditions.frame_only",false},
        {`"workers":7`,`"workers":7,"frame_only":"false"`,"conditions.frame_only",false},
        {`"gpu":`,`"absent":`,"GPU passes",false},
        {`"resolve"`,`"frame"`,"GPU passes",false},
        {`"resolve"`,`"resolve"},{"name":"frame"`,"GPU passes",false},
        {`"resolve"`,`""`,"GPU passes",false},
        {`"workers":7`,`"workers":7,"thermal":"Nominal"`,"conditions.thermal",false},
        {`"workers":7`,`"workers":7,"thermal":"Serious"`,"conditions.thermal",false},
        {"Medium","Low","conditions.preset",false},
        {"Minimal","Speed","conditions.optimization",false},
        {"lake.scene","river.scene","conditions.document",false},
        {`"validation":false`,`"validation":true`,"graphics validation",false},
        {"Read","Missing","run.pipeline_store",false},
        {"[1,2,3]","[1,2,4]","run.camera",false},
        {"[1,2,3]","[1,2,3.0]","",true},
        {"[1,2,3]","[1,2]","incomplete run.camera",false},
        {`"p99_ms":12,`,"","missing or invalid frame times",false},
        {`"tick_before":0`,`"tick_before":5`,"run.tick_before",false},
        {`"tick_before":0,`,"","missing run.tick_before",false},
        {`"resized":false`,`"resized":true`,"run.resized",false},
        {`"run":`,`"absent":`,"missing or unreadable run",false},
        {`"over_budget":0,`,"","over_budget",false},
        {`"longest_block":`,`"absent":`,"longest_block",false},
        {"16.667","33.333","budget_ms",false},
        {`"frames_recorded":30`,`"frames_recorded":29`,"29 of 30",false},
    }) {
        text,_:=strings.replace_all(good,c.from,c.to)
        other,error:=bench_summary(text)
        if !testing.expect_value(t,error,"") {continue}
        report:=Bench_Result{comparable=true}
        bench_conditions(&report,first,other,"head pair 2",30)
        warnings:=strings.join(report.warnings[:],"\n")
        testing.expectf(t,report.comparable==c.comparable,"%s: %s",c.from,warnings)
        if c.comparable {
            testing.expect_value(t,len(report.warnings),0)
            if c.warning=="" {testing.expect_value(t,len(report.notes),0);continue}
            testing.expect(t,strings.contains(strings.join(report.notes[:],"\n"),c.warning))
            continue
        }
        testing.expectf(t,strings.contains(warnings,"head pair 2") &&
                       strings.contains(warnings,c.warning),"%s: %s",c.warning,warnings)
    }

    // A complete capture from a build with neither run nor budget facts cannot establish a delta.
    old,error:=bench_summary(`{"state":"Done","comparable":true,"frames_requested":30,
        "frames_recorded":30,"frame":{"count":30,"gpu_frames":30,"p50_ms":9}}`)
    testing.expect_value(t,error,"")
    old.conditions=head.conditions
    report:=Bench_Result{comparable=true}
    bench_conditions(&report,first,old,"base pair 1",30)
    markdown:=bench_markdown({cases={report}})
    for reason in ([]string{"Comparison rejected","over_budget","missing or unreadable run"}) {
        testing.expect(t,strings.contains(markdown,reason),markdown)
    }
    testing.expect(t,!report.comparable && !strings.contains(markdown,"Δ"),markdown)
}

// A project outside the engine is measured in a copy per engine checkout,
// under the generated folder of each: neither shares a folder with the other
// nor writes the project. A comparison again brings only what changed and
// what the project deleted, and keeps what each copy built.
@(test)
an_outside_project_is_measured_in_a_copy_per_engine_and_stays_untouched :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    scratch:=base.test_folder(t,"bench-outside")
    if scratch=="" {return}
    folder,head,base_checkout:=join(scratch,"games","dream"),join(scratch,"head"),join(scratch,"base")
    write :: proc(t:^testing.T,root,file,text:string) {
        path:=project.path(root,file)
        testing.expect(t,os.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,text)==nil)
    }
    read :: proc(root,file:string) -> string {
        data,_:=os.read_entire_file(project.path(root,file),context.temp_allocator)
        return string(data)
    }
    // Every file of a folder with its size and time; those of folders change with what is in them.
    listing :: proc(folder:string) -> string {
        b:=strings.builder_make(context.temp_allocator)
        walker:=os.walker_create(folder)
        defer os.walker_destroy(&walker)
        for info in os.walker_walk(&walker) {
            if info.type==.Regular {fmt.sbprintfln(&b,"%s %d %v",info.fullpath,info.size,info.modification_time)}
        }
        return strings.to_string(b)
    }
    files:=[]string{project.PROJECT_FILE,"game/game.odin","assets/a.scene","assets/old.tex",".mirai/api.json",".mirai/editor.dll"}
    for file in files {write(t,folder,file,file)}
    original,held,_,_:=workspace.lock_take(workspace.writer_path(folder),"editor of the project")
    if !testing.expect(t,held) {return}
    defer workspace.lock_release(&original)
    before:=listing(folder)

    copies:=[2]string{bench_copy(head,folder),bench_copy(base_checkout,folder)}
    testing.expect(t,copies[0]!=copies[1],"one copy per engine")
    for copy,i in copies {
        testing.expect(t,path_inside(copy,join([]string{head,base_checkout}[i],".mirai")),copy)
        testing.expect_value(t,bench_copy([]string{head,base_checkout}[i],strings.to_upper(folder)),copy)
        if !testing.expect_value(t,session_mirror(folder,copy),"") {return}
        testing.expect_value(t,read(copy,"assets/a.scene"),"assets/a.scene")
        testing.expect(t,!os.exists(project.path(copy,".mirai/api.json")),"never the port file of an editor of the project")
        // What the engine of the copy builds.
        write(t,copy,".mirai/build/editor.stamp","built against its engine")
    }
    testing.expect(t,listing(folder)==before,"the project is only read")
    kept,_:=os.stat(project.path(copies[0],"game/game.odin"),context.temp_allocator)

    // The project changes between two comparisons.
    time.sleep(20*time.Millisecond)
    write(t,folder,"assets/a.scene","edited")
    write(t,folder,".mirai/build/editor.stamp","built against the engine of the user")
    testing.expect(t,os.remove(project.path(folder,"assets/old.tex"))==nil)
    changed:=listing(folder)
    {
        editor,taken,_,_:=workspace.lock_take(workspace.writer_path(copies[0]),"editor of the copy")
        if !testing.expect(t,taken) {return}
        defer workspace.lock_release(&editor)
        testing.expect(t,session_mirror(folder,copies[0])!="")
        testing.expect_value(t,read(copies[0],"assets/a.scene"),"assets/a.scene")
        testing.expect_value(t,read(copies[0],"assets/old.tex"),"assets/old.tex")
    }
    for copy in copies {
        if !testing.expect_value(t,session_mirror(folder,copy),"") {return}
        testing.expect_value(t,read(copy,"assets/a.scene"),"edited")
        testing.expect(t,!os.exists(project.path(copy,"assets/old.tex")),"what the project deleted leaves the copy")
        testing.expect_value(t,read(copy,".mirai/build/editor.stamp"),"built against its engine")
    }
    again,_:=os.stat(project.path(copies[0],"game/game.odin"),context.temp_allocator)
    testing.expect(t,again.modification_time==kept.modification_time,"what did not change is not copied again")
    testing.expect(t,listing(folder)==changed,"the project is only read")

    // A copy made before with its own assets comes to share those of the project, and back.
    for read_only in ([]bool{true,true,false}) {
        if !testing.expect_value(t,session_mirror(folder,copies[0],read_only),"") {return}
        shared,_:=os.lstat(project.path(copies[0],"assets"),context.temp_allocator)
        testing.expect_value(t,shared.type,os.File_Type.Symlink if read_only else .Directory)
        testing.expect_value(t,read(copies[0],"assets/a.scene"),"edited")
        testing.expect_value(t,read(copies[0],".mirai/build/editor.stamp"),"built against its engine")
        testing.expect(t,listing(folder)==changed,"the project is only read")
    }
}

// The copy of the head owns its assets, which migrate can rewrite, and the copy
// of the base links the project's; neither writes the project.
@(test)
the_head_copy_owns_its_assets_and_the_base_copy_shares_them :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    scratch:=base.test_folder(t,"bench-assets")
    if scratch=="" {return}
    folder:=join(scratch,"games","dream")
    files:=[?][2]string{
        {project.PROJECT_FILE,`{"name": "Dream", "start_scene": "a.scene", "plugins": []}`},
        {"assets/a.scene","scene"},
    }
    for file in files {
        path:=project.path(folder,file[0])
        testing.expect(t,os.make_directory_all(os.dir(path))==nil)
        testing.expect(t,os.write_entire_file(path,file[1])==nil)
    }
    cases:=[?]struct {checkout:string,head:bool,assets:os.File_Type}{
        {join(scratch,"head"),true,.Directory},
        {join(scratch,"base"),false,.Symlink},
    }
    for c in cases {
        copy:=bench_copy(c.checkout,folder)
        if !testing.expect_value(t,bench_mirror(c.checkout,folder,copy,c.head),"") {continue}
        assets,_:=os.lstat(project.path(copy,"assets"),context.temp_allocator)
        testing.expect_value(t,assets.type,c.assets)
        data,_:=os.read_entire_file(project.path(copy,"assets/a.scene"),context.temp_allocator)
        testing.expect_value(t,string(data),"scene")
    }
    data,_:=os.read_entire_file(project.path(folder,"assets/a.scene"),context.temp_allocator)
    testing.expect_value(t,string(data),"scene")
}

// A comparison measures the size asked in both editors, or fails saying how they differ.
@(test)
a_bench_whose_editors_render_different_sizes_fails :: proc(t:^testing.T) {
    cases:=[?]struct {rendered:[2][2]int,problem:string}{
        {{{1920,1080},{1920,1080}},""},
        {{{1920,1080},{1572,996}},"head renders 1920x1080 and base 1572x996"},
        {{{1572,996},{1572,996}},"both render 1572x996, not the 1920x1080 asked"},
    }
    for c in cases {
        problem:=bench_sizes_problem({1920,1080},c.rendered)
        testing.expectf(t,c.problem=="" && problem=="" || c.problem!="" && strings.contains(problem,c.problem),"%v: %q",c.rendered,problem)
    }
}

// The size asked is the size the view renders: the window grows by what the
// panels and the bars take, once; a build that does not say what its view
// renders, and a Render resolution with fewer lines, are refused.
@(test)
the_window_is_fitted_so_that_the_view_renders_the_size_asked :: proc(t:^testing.T) {
    asked:=[2]int{1920,1080}
    cases:=[?]struct {window,rendered,shown:[2]int,said:bool,fitted:[2]int,problem:string}{
        {{1920,1080},{1572,996},{1572,996},true,{2268,1164},""},
        {{2268,1164},{1920,1080},{1920,1080},true,{2268,1164},""},
        {{2268,1164},{1280,720},{1920,1080},true,{2268,1164},"Render resolution"},
        {{1920,1080},{},{},true,{1920,1080},"does not say"},
        {{1920,1080},{},{},false,{1920,1080},"does not say"},
    }
    for c in cases {
        fitted,problem:=view_window(asked,c.window,c.rendered,c.shown,c.said)
        testing.expectf(t,fitted==c.fitted,"%v: %v",c,fitted)
        testing.expectf(t,c.problem=="" && problem=="" || c.problem!="" && strings.contains(problem,c.problem),"%v: %q",c,problem)
    }
    testing.expect_value(t,BENCH_SIZE,[2]int{1920,1080})
}

// What the panels took of the window is kept by density for the next editor of
// the project, a copy under its .mirai/tmp/ too, and a file that is not one of ours says nothing.
@(test)
the_border_of_the_view_is_kept_for_the_next_editor :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    scratch:=base.test_folder(t,"view-borders")
    if scratch=="" {return}
    folder:=join(scratch,"dream")
    if !testing.expect(t,os.make_directory_all(join(folder,".mirai"))==nil) {return}
    testing.expect_value(t,view_border_read(folder,1),[2]int{})
    view_border_write(folder,1,{348,84})
    view_border_write(folder,1.5,{500,120})
    view_border_write(folder,1,{350,90})
    testing.expect_value(t,view_border_read(folder,1),[2]int{350,90})
    testing.expect_value(t,view_border_read(folder,1.5),[2]int{500,120})
    testing.expect_value(t,view_border_read(folder,2),[2]int{})
    testing.expect_value(t,view_border_read(join(folder,".mirai","tmp","session-copy-1"),1),[2]int{350,90})
    // The window it gives fits at once; one the panels no longer take that of is fitted again.
    fitted,problem:=view_window({1920,1080},{1920+350,1080+90},{1920,1080},{1920,1080},true)
    testing.expect(t,problem=="" && fitted=={2270,1170})
    fitted,problem=view_window({1920,1080},{1920+350,1080+90},{1970,1090},{1970,1090},true)
    testing.expect(t,problem=="" && fitted=={2220,1160},fmt.tprint(fitted,problem))
    for text in ([]string{"not json",`[{"density":1,"border":[-5,90]}]`,`[{"density":1,"border":[9000,90]}]`}) {
        if !testing.expect(t,os.write_entire_file(join(folder,".mirai",VIEW_BORDERS_FILE),text)==nil) {return}
        testing.expectf(t,view_border_read(folder,1)=={},"%s",text)
    }
    testing.expect_value(t,view_density({"--native-resolution","--density","1.5"}),1.5)
    testing.expect_value(t,view_density({"--native-resolution"}),1)
}
