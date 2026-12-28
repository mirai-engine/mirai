package build

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"

// The World_Info of a @(test_world) says of each table and storage what the
// attributes of its type say, as that of a game does: the generator reads
// them from the package that declares the type, with its defaults and the
// procedures it names. A struct no World could be is refused saying what to
// write instead.
@(test)
a_test_world_gets_the_world_info_the_declarations_of_its_types_give_a_game :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"test-worlds")
    if folder=="" {return}
    engine:=project.path(folder,"engine")
    toy:=project.path(engine,"engine","toy")
    for path in ([]string{project.path(engine,"core"),toy}) {
        if !testing.expect(t,os.make_directory_all(path)==nil) {return}
    }
    testing.expect_value(t,os.write_entire_file(project.path(engine,"core","core.odin"),`package core
// Where it is.
@(component,shared,replicated="owner",description="Where an entity is.") Transform :: struct {
    position:[3]f32, // In meters.
}
TRANSFORM_DEFAULT :: Transform{}
@(component,locks="Transform") Body :: struct {mass:f32}
@(storage) Clock :: struct {scale:f32}
clock_default :: proc() -> Clock {return {scale=1}}
clock_reset :: proc(c:^Clock) {}
@(storage,life="world_host") Problems :: struct {count:int}
problems_free :: proc(p:^Problems) {}
@(storage,life="machine") Quality :: struct {level:int}
quality_for_device :: proc(device:int) -> Quality {return {}}
`),nil)
    world:=project.path(toy,"toy_test.odin")
    valid:=`package toy
import "mirai:core"
Toy_Score :: struct {points:int}
TOY_SCORE_DEFAULT :: Toy_Score{points=3}
Toy_Group :: struct {bodies:core.Table(core.Body),clock:core.Clock}
Toy_Shared :: struct {problems:core.By_World(core.Problems)}
@(test_world,shared="Toy_Shared")
Toy_World :: struct {
    using world:Test_World,
    transforms:core.Table(core.Transform),
    using group:Toy_Group,
    pair:[2]core.Table(Toy_Score) ` + "`mirai:\"game\"`" + `,
    score:Toy_Score ` + "`mirai:\"name=Score\"`" + `,
    plain:[dynamic]u32,
    quality:core.Quality,
}
`
    testing.expect_value(t,os.write_entire_file(world,valid),nil)
    file:=project.path(toy,TEST_WORLDS_FILE)
    stamp:=project.path(folder,"worlds.stamp")
    // A stopped generator can leave an empty stamp.
    testing.expect_value(t,os.write_entire_file(stamp,""),nil)
    reached:[]string
    errors:=test_worlds_write(engine,"",{toy},true,stamp,reached=&reached)
    testing.expect(t,slice.contains(reached,toy) && slice.contains(reached,project.path(engine,"core")))
    data,_:=os.read_entire_file(file,context.temp_allocator)
    text:=string(data)
    if !testing.expectf(t,len(errors)==0 && text!="","%v",errors) {return}
    for wanted in ([]string{
        "storage_revisions:[5]u64,",
        `tables[0]={name="Transform",library="core",type=typeid_of(p_core.Transform),info=type_info_of(p_core.Transform),offset=offset_of(Toy_World,transforms),place=.World,shared=true,replicated=.Owner,game=false,default=default_test_world_p_core_transform,description="Where an entity is.",fields=fields_test_world_p_core_transform[:],single=false,far=false,derived=false,save=false,was="",base=true,locks=nil}`,
        `tables[1]={name="Body",library="core",type=typeid_of(p_core.Body),info=type_info_of(p_core.Body),offset=offset_of(Toy_World,bodies),place=.World,shared=false,replicated=.None,game=false,default=nil,description="",fields=nil,single=false,far=false,derived=false,save=false,was="",base=true,locks=locks_1}`,
        `locks_1[0]={int(offset_of(Toy_World,transforms))-int(offset_of(Toy_World,bodies)),1,test_world_lock_names_toy_world[:],"Transform"}`,
        `tables[3]={name="Toy_Score_1",library="toy",type=typeid_of(Toy_Score),info=type_info_of(Toy_Score),offset=offset_of(Toy_World,pair)+1*size_of((^Toy_World)(nil).pair[0]),place=.World,shared=false,replicated=.None,game=true,default=default_test_world_toy_score,`,
        `storages[0]={name="Clock",library="core",type=typeid_of(p_core.Clock),info=type_info_of(p_core.Clock),offset=offset_of(Toy_World,clock),place=.World,setting=.None,default=default_test_world_p_core_clock,by_world=false,for_device=nil,persist=false,keep=false,plugin="",game=false,local=false,procs={reset=reset_test_world_p_core_clock}}`,
        `storages[1]={name="Score",library="toy",`,
        `storages[2]={name="plain",library="",type=typeid_of(type_of((^Toy_World)(nil).plain)),`,
        `offset=offset_of(Toy_Shared,problems),place=.Shared,setting=.None,default=nil,by_world=true,for_device=nil,persist=false,keep=false,plugin="",game=false,local=false,procs={free=free_test_world_p_core_problems}}`,
        `offset=offset_of(Toy_World,quality),place=.World,setting=.Machine,default=nil,by_world=false,for_device=for_device_test_world_p_core_quality,`,
        "default_test_world_p_core_clock :: proc(dst:rawptr) {(cast(^p_core.Clock)dst)^=p_core.clock_default()}",
        "info.sizes={.World=size_of(Toy_World),.Shared=size_of(Toy_Shared),.Editor=1}",
        "info.aligns={.World=align_of(Toy_World),.Shared=align_of(Toy_Shared),.Editor=1}",
        "when W==Toy_World {info,ok=test_info_toy_world(allocator)}",
    }) {
        testing.expectf(t,strings.contains(text,wanted),"the generated world lacks %s in\n%s",wanted,text)
    }
    // Written again from the same sources it is left as it is; without a world, it goes.
    reached=nil
    errors=test_worlds_write(engine,"",{toy},true,stamp,reached=&reached)
    testing.expect(t,slice.contains(reached,toy) && slice.contains(reached,project.path(engine,"core")))
    again,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,len(errors)==0 && string(again)==text)

    Case :: struct {what,from,to,says:string}
    cases:=[]Case{
        {"no header","    using world:Test_World,\n","","using world:Test_World"},
        {"a component held as a value","transforms:core.Table(core.Transform)","transforms:core.Transform","core.Table(Transform)"},
        {"a storage held as a table","clock:core.Clock","clock:core.Table(core.Clock)","holds it as a value"},
        {"a storage of the application in the World","plain:[dynamic]u32","plain:core.Problems","core.By_World(Problems)"},
        {"a by_world storage held as a value","core.By_World(core.Problems)","core.Problems","core.By_World(Problems)"},
        {"a table in the struct of the application","problems:core.By_World(core.Problems)","bad:core.Table(core.Transform)","a table goes in the World"},
        {"a type that is no component or storage","Toy_Score :: struct {points:int}","Toy_Score :: struct {points:int}\nToy_Other :: core.Missing","core.Missing"},
        {"a table held twice","plain:[dynamic]u32","again:core.Table(core.Transform)","twice"},
        {"an array of tables without a number","[2]core.Table(Toy_Score)","[COUNT]core.Table(Toy_Score)","as a number"},
        {"a struct of the application that is not declared",`shared="Toy_Shared"`,`shared="Toy_Missing"`,"Toy_Missing is not a struct"},
        {"a group that is no struct","using group:Toy_Group","using group:core.Missing","a group"},
    }
    for c in cases {
        changed,_:=strings.replace(valid,c.from,c.to,1)
        if c.what=="a type that is no component or storage" {changed,_=strings.replace(changed,"plain:[dynamic]u32","plain:Toy_Other",1)}
        testing.expect_value(t,os.write_entire_file(world,changed),nil)
        errors=test_worlds_write(engine,"",{toy},true,stamp)
        said:=strings.join(errors,"\n")
        testing.expectf(t,len(errors)>0 && strings.contains(said,c.says) && strings.contains(said,"toy_test.odin("),"%s: %q",c.what,said)
    }
    testing.expect_value(t,os.write_entire_file(world,"package toy\n"),nil)
    errors=test_worlds_write(engine,"",{toy},true,stamp)
    testing.expect(t,len(errors)==0 && !os.is_file(file),fmt.tprint(errors))
}

@(test)
test_world_runs_ordered_steps_settles_rows_and_consumes_events_while_empty :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=project.path_absolute(#directory+"../..")
    folder:=base.test_folder(t,"world-runner")
    if folder=="" {return}
    game:=project.path(folder,"game")
    if !testing.expect_value(t,os.make_directory_all(game),nil) {return}
    source:=`package game
import "core:testing"
import "mirai:core"
import "mirai:std/jobs"

@(component) Source :: struct {n:int}
@(component,life="save") Local :: struct {n:int}
LOCAL_DEFAULT :: Local{n=7}
@(storage) Reports :: struct {using queue:core.Events(int)}
@(storage) State :: struct {runs,received,value:int}
@(params) Inputs :: struct {sources:^core.Table(Source,.Read),locals:^core.Table(Local,.Read)}

@(step="fixed") unrelated :: proc() {}
@(step="fixed",stage="react",requires="Source",after="unrelated")
consume :: proc(input:Inputs,events:core.Ref(Reports),state:^State,pool:^jobs.Job_System=nil) {
    assert(pool==nil)
    state.runs+=1
    state.received+=len(events.items)
    if core.count(input.sources)>0 {state.value=input.locals.values[0].n}
}
@(storage) Spawn :: struct {entity:core.Entity}
@(step="fixed")
spawn :: proc(sources:^core.Table(Source),locals:^core.Table(Local),es:Spawn) {
    if es.entity!=core.NONE && core.count(sources)==0 {core.add(sources,es.entity,{});core.add(locals,es.entity,LOCAL_DEFAULT)}
}

@(test_world,steps="consume spawn")
Run :: struct {
    using world:Test_World,
    sources:core.Table(Source),
    locals:core.Table(Local),
    messages:Reports,
    spawn:Spawn,
    state:State,
}
@(test)
run_steps :: proc(t:^testing.T) {
    w:Run
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    run:=info.loops[.Game][.Fixed]
    if !testing.expect(t,run!=nil && len(info.steps)==2) {return}
    testing.expect_value(t,info.steps[info.order[.Game][.Fixed][0]].name,"spawn")
    core.push(&w.messages.queue,1)
    run(&w,nil,nil,nil)
    testing.expect_value(t,w.state.runs,0)
    entity:=core.entity_create(&w.entities)
    w.spawn.entity=entity
    core.push(&w.messages.queue,2)
    run(&w,nil,nil,nil)
    testing.expect_value(t,w.state,State{1,1,7})
    core.remove(&w.sources,entity)
    test_world_settle(&w)
    for _ in 0..<3 {info.steps[0].call(&w,nil,nil,nil)}
    testing.expect_value(t,w.state.runs,2)
    testing.expect(t,info.tables[1].derived && info.tables[1].save)
}
`
    if !testing.expect_value(t,os.write_entire_file(project.path(game,"run_test.odin"),source),nil) {return}
    errors:=test_worlds_write(root,folder,{game},false,project.path(folder,"stamp"))
    if !testing.expectf(t,len(errors)==0,"%v",errors) {return}
    compiler,ok:=compiler_find(root)
    if !testing.expect(t,ok) {return}
    command:=[]string{compiler,"test",game,"-o:minimal",fmt.tprintf("-collection:mirai=%s",root),fmt.tprintf("-collection:kai=%s",root),
        fmt.tprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES),
        fmt.tprintf("-out:%s/runner%s",folder,project.EXECUTABLE_SUFFIX)}
    result,out,err,failed:=subprocess.exec({command=command,env=child_environment(root,context.temp_allocator)},context.temp_allocator,compiler_limits(root))
    testing.expectf(t,failed==nil && result.exit_code==0,"%s%s",string(out),string(err))
}
