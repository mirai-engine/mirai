package main

import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:rhi"

@(private="file")
at_scale :: proc(view:string,frame_ms:f64) -> Render_Measure {
    return {view=view,size={1440,900},scale=100,render={1440,900},frame_ms=frame_ms,stability=0.04,stability_worst=0.04,luma=0.1}
}

// --scales takes the percents of the lines of the views, each once from 25
// to 100; without it a check measures Native alone, and --rerun picks them.
@(test)
render_scales_are_percents_from_25_to_100_each_once :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Case :: struct {args:[]string,scales:[]int,refused:bool}
    for c in ([]Case{
        {args={},scales={100}},
        {args={"--scales","100,67"},scales={100,67}},
        {args={"--scales"," 67 "},scales={67}},
        {args={"--scales","100,100"},refused=true},
        {args={"--scales","20"},refused=true},
        {args={"--scales","101"},refused=true},
        {args={"--scales","native"},refused=true},
        {args={"--scales"},refused=true},
        {args={"--rerun","r.json","--scales","67"},refused=true},
    }) {
        o,problem:=render_options_parse(c.args)
        if c.refused {testing.expectf(t,problem!="","%v was accepted",c.args);continue}
        testing.expectf(t,problem=="" && slice.equal(o.scales,c.scales),"%v: %v %q",c.args,o.scales,problem)
    }
    testing.expect_value(t,render_size_text({1440,900},100),"1440x900")
    testing.expect_value(t,render_size_text({1440,900},67),"1440x900 67%")
    testing.expect_value(t,render_size_name({1440,900},67),"1440x900-67")
}

// A view measured at two scales is two measures: each is judged against the
// base at its own scale, and a rerun measures again the scale that regressed.
@(test)
render_judges_each_scale_against_the_base_at_that_scale :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    head:=Render_Run{name="head",dev=true}
    base:=Render_Run{name="base",dev=true}
    at :: proc(view:string,frame_ms:f64,scale:int) -> Render_Measure {
        m:=at_scale(view,frame_ms)
        m.scale=scale
        return m
    }
    append(&head.measures,at("night",2.0,100),at("night",1.5,67))
    append(&base.measures,at("night",2.0,100),at("night",1.0,67))
    report:Render_Report
    append(&report.runs,head,base)
    render_judge(&report)
    costs:=make([dynamic]Render_Verdict)
    for v in report.verdicts {if v.metric=="cost" {append(&costs,v)}}
    if testing.expectf(t,len(costs)==2,"%v",costs[:]) {
        testing.expect(t,costs[0].scale==100 && !costs[0].failed)
        testing.expect(t,costs[1].scale==67 && costs[1].failed && costs[1].base==1.0 && costs[1].head==1.5)
    }
    repeat:=render_repeat_list(report)
    testing.expectf(t,len(repeat)==1 && repeat[0]==Render_Key{"night",{1440,900},67},"%v",repeat)
    _,_,scales:=render_flagged(report)
    testing.expectf(t,slice.equal(scales,[]int{67}),"%v",scales)
    lines:=render_summary(report)
    testing.expectf(t,len(lines)>0 && strings.has_prefix(lines[0],"REGRESSION night 1440x900 67%: frame 1.00 → 1.50 ms"),"%v",lines)
}

// What render check keeps of the summary of profile.capture: the counts of a
// frame, the commands and pressure of each pass, the analytic bytes and the
// heat of the system; and how it says them, scales side by side.
@(test)
render_metrics_read_the_counts_bytes_and_heat_of_a_capture :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    summary:=`{"state":"Done","conditions":{"backend":"Metal","thermal":"Serious"},
        "commands":{"draws":3,"indirect_draws":2,"indirect_records":40,"dispatches":120,"indirect_dispatches":4,"pipeline_binds":60,"barriers":90,"render_passes":5,"encoders":31},
        "command_buffers":1,
        "traffic":{"views":1,"read_mb":210.5,"written_mb":96.25,"passes":[{"name":"geometry","read_mb":1,"written_mb":40}]},
        "gpu":[{"name":"gi trace","mean_ms":1.2,"commands":{"dispatches":6,"encoders":1},"pressure":{"registers":0,"threads":512}},{"name":"taa","mean_ms":0.3}]}`
    m:=render_metrics_of(summary)
    testing.expect_value(t,m.commands,rhi.Pass_Commands{draws=3,indirect_draws=2,indirect_records=40,dispatches=120,indirect_dispatches=4,pipeline_binds=60,barriers=90,render_passes=5,encoders=31})
    testing.expect_value(t,m.command_buffers,1)
    testing.expect_value(t,m.thermal,"Serious")
    testing.expect(t,m.traffic.views==1 && m.traffic.read_mb==210.5 && m.traffic.written_mb==96.25 && len(m.traffic.passes)==1 && m.traffic.passes[0].name=="geometry")
    if testing.expect_value(t,len(m.passes),2) {
        testing.expect(t,m.passes[0].name=="gi trace" && m.passes[0].commands.dispatches==6 && m.passes[0].pressure.threads==512)
        testing.expect_value(t,m.passes[1].pressure,rhi.Pipeline_Pressure{})
    }
    unread:=render_metrics_of("not json")
    testing.expect(t,unread.commands=={} && unread.passes==nil && unread.thermal=="")

    // A hot system warns and keeps the run from serving as a saved base; Fair only warns.
    report:Render_Report
    run:Render_Run
    hot:=at_scale("night",2)
    hot.metrics=m
    render_thermal_check(&report,&run,"head",hot)
    testing.expect(t,run.loaded && len(report.warnings)==1 && strings.contains(report.warnings[0],"Serious"))
    fair:=hot
    fair.metrics.thermal="Fair"
    cool:=Render_Run{}
    render_thermal_check(&report,&cool,"head",fair)
    testing.expect(t,!cool.loaded && len(report.warnings)==2)
    nominal:=hot
    nominal.metrics.thermal="Nominal"
    render_thermal_check(&report,&cool,"head",nominal)
    testing.expect_value(t,len(report.warnings),2)

    // Two scales of one view side by side, the second against the first.
    native,scaled:=at_scale("night",8),at_scale("night",5)
    native.gpu_ms,native.passes,native.metrics=8,{{"gi trace",4},{"taa",1}},m
    scaled.scale,scaled.render,scaled.gpu_ms,scaled.passes,scaled.metrics=67,{965,603},5,{{"gi trace",2},{"taa",1}},m
    head:=Render_Run{name="head"}
    append(&head.measures,native,scaled)
    report={}
    append(&report.runs,head)
    lines:=render_metrics_lines(report)
    text:=strings.join(lines,"\n")
    testing.expectf(t,strings.contains(text,"120 dispatches (+4 indirect), 60 binds, 90 barriers, 5 render passes, 31 encoders, 1 command buffers; 210.5 MiB read, 96.2 MiB written over 1 views"),"%s",text)
    testing.expectf(t,strings.contains(text,"night            1440x900 67%   drew 965x603: frame 5.00 ms, GPU 5.00 ms (0.62× the GPU of 100 %); most gi trace 2.00 (0.50×), taa 1.00 (1.00×)"),"%s",text)
}
