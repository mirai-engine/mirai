package build

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"

@(private="file")
stages_project :: proc(t:^testing.T,folder,core_source,game_source:string) -> (p:project.Project,ok:bool) {
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    for path in ([]string{project.path(engine,"core",allocator=context.temp_allocator),project.path(game,"game",allocator=context.temp_allocator)}) {
        if !testing.expect(t,base.make_directory_all(path)==nil) {return}
    }
    if !testing.expect(t,os.write_entire_file(project.path(engine,"core","data.odin",allocator=context.temp_allocator),core_source)==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(game,"game","game.odin",allocator=context.temp_allocator),game_source)==nil) {return}
    return project.Project{root=game,engine_root=engine},true
}

// The line of source that holds text, from 1; 0 when none does.
@(private="file")
line_of :: proc(source,text:string) -> int {
    for line,i in strings.split_lines(source,context.temp_allocator) {
        if strings.contains(line,text) {return i+1}
    }
    return 0
}

// The steps a loop and phase of the generated world calls, in order.
@(private="file")
calls_of :: proc(text,loop_phase:string) -> []string {
    calls:=make([dynamic]string,context.temp_allocator)
    at:=strings.index(text,strings.concatenate({loop_phase," :: proc("},context.temp_allocator))
    if at<0 {return nil}
    body:=text[at:]
    body=body[:strings.index(body,"\n}")]
    for line in strings.split_lines(body,context.temp_allocator) {
        trimmed:=strings.trim_space(line)
        if !strings.has_prefix(trimmed,"call_") {continue}
        append(&calls,trimmed[len("call_"):strings.index_byte(trimmed,'(')])
    }
    return calls[:]
}

@(private)
errors_have :: proc(errors:[]string,parts:..string) -> bool {
    for message in errors {
        all:=true
        for part in parts {all &&= strings.contains(message,part)}
        if all {return true}
    }
    return false
}

// A phase runs its steps one after another: its stages in their order, and
// inside a stage the steps in the order of the libraries, where what a step
// waits for runs right before it: its after, and the before that name it,
// separated by spaces or commas. The order is the same every time the world
// is generated, and it is all the world says of how its steps run. A step
// that makes entities settles the World before the next one runs.
@(test)
stages_run_in_order_and_after_and_before_order_a_stage :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"stages")
    if folder=="" {return}
    core_source:=`package core
@(storage) Clock :: struct {tick:u64}
@(component) Thing :: struct {value:f32}
@(step="fixed",stage="end") core_last :: proc(clock:Ref(Clock)) {}
@(step="fixed") core_middle :: proc(clock:Ref(Clock)) {}
@(step="fixed",stage="begin") core_first :: proc(clock:Ref(Clock)) {}
@(step="fixed",stage="react") core_react :: proc(clock:Ref(Clock)) {}
@(step="fixed",stage="react",after="game_react, core_react") core_after :: proc(clock:Ref(Clock)) {}
@(step="fixed",stage="simulate",after="core_middle") core_simulate :: proc(clock:Ref(Clock)) {}
`
    game_source:=`package game
import "mirai:core"
@(step="fixed") game_logic :: proc(clock:core.Ref(core.Clock)) {}
@(step="fixed",stage="react",before="core_react") game_react :: proc(clock:core.Ref(core.Clock)) {}
@(step="fixed",stage="react") game_late :: proc(clock:core.Ref(core.Clock)) {}
@(step="fixed",stage="apply") game_apply :: proc(clock:core.Ref(core.Clock)) {}
@(step="fixed",stage="apply") game_count :: proc(things:^core.Table(core.Thing,.Read)) {}
@(step="fixed",stage="apply",before="game_count") game_spawn :: proc(commands:core.Commands) {}
`
    p,ok:=stages_project(t,folder,core_source,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    want:=[]string{"core_first","core_middle","game_logic","game_apply","game_spawn","game_count","core_simulate","game_react","core_react","core_after","game_late","core_last"}
    again:=world_generate(&p,context.temp_allocator)
    testing.expect(t,again.game_world==output.game_world && again.editor_world==output.editor_world,"two generations of the same sources differ")
    for text in ([]string{output.game_world,output.editor_world}) {
        got:=calls_of(text,"game_fixed")
        testing.expectf(t,slice_equal(got,want),"%v",got)
        // info.order lists them as the phase calls them, by their index in info.steps.
        testing.expect(t,strings.contains(text,"@(rodata) order_game_fixed:=[12]i32{2,1,6,9,11,10,5,7,3,4,8,0}"),text)
        // The steps of a phase run in that order and no other way: the world says nothing of which could run at once.
        for gone in ([]string{"Step_Edge","info.edges","info.parallel","worker"}) {
            testing.expectf(t,!strings.contains(text,gone),"the generated world still says %s",gone)
        }
        // A step says who declares it: an engine package, or the game of the project.
        last,logic:=step_written(text,"core_last"),step_written(text,"game_logic")
        testing.expect(t,strings.contains(last,"phases={.Fixed,}") && strings.contains(last,"call=call_core_last"),last)
        testing.expect(t,strings.contains(last,`plugin=""`) && strings.contains(last,"game=false"),last)
        testing.expect(t,strings.contains(logic,"game=true"),logic)
        // And where its procedure is: from the root of the engine or of the project.
        testing.expectf(t,strings.contains(last,fmt.tprintf(`file="core/data.odin",line=%d}}`,line_of(core_source,"core_last ::"))),"%s",last)
        testing.expectf(t,strings.contains(logic,fmt.tprintf(`file="game/game.odin",line=%d}}`,line_of(game_source,"game_logic ::"))),"%s",logic)
        // What game_spawn made is settled inside its call, before game_count is called.
        _,_,rest:=strings.partition(text,"call_game_spawn :: proc(world,shared,editor:rawptr,app_data:rawptr) {")
        body,_,_:=strings.partition(rest,"\n}\n")
        _,ran,after:=strings.partition(body,"p_game.game_spawn(p_core.commands(w,app.info))")
        testing.expectf(t,ran!="" && strings.contains(after,"p_core.settle(app.info,w,e)"),"%s",body)
    }
}

@(private="file")
slice_equal :: proc(a,b:[]string) -> bool {
    if len(a)!=len(b) {return false}
    for value,i in a {
        if value!=b[i] {return false}
    }
    return true
}

// Steps have no number: order= is an error that says what to use. A stage
// that does not exist, a name no step has, a cycle of names and an after or
// before against the order of the stages are errors that name the steps.
@(test)
order_names_cycles_and_stages_that_cannot_be_are_errors :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"stages")
    if folder=="" {return}
    core_source:=`package core
@(step="fixed",order=5) numbered :: proc() {}
@(step="fixed",stage="later") staged :: proc() {}
@(step="fixed",after="missing") lonely :: proc() {}
@(step="fixed",before="nowhere") lost :: proc() {}
@(step="fixed late",after="ring_b") ring_a :: proc() {}
@(step="fixed late",after="ring_a") ring_b :: proc() {}
@(step="fixed",stage="begin",after="lonely") early :: proc() {}
@(step="fixed",stage="end",before="lost") late :: proc() {}
@(step="late",after="numbered") elsewhere :: proc() {}
`
    p,ok:=stages_project(t,folder,core_source,"package game\n")
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    testing.expectf(t,errors_have(output.errors,"numbered has order=5","stage (begin input intent apply simulate react end","after=\"step\" or before=\"step\""),"%v",output.errors)
    testing.expectf(t,errors_have(output.errors,"staged has the stage \"later\"","the stages are begin input intent apply simulate react end"),"%v",output.errors)
    testing.expectf(t,errors_have(output.errors,"lonely runs after missing, and no step has that name"),"%v",output.errors)
    testing.expectf(t,errors_have(output.errors,"lost runs before nowhere, and no step has that name"),"%v",output.errors)
    testing.expectf(t,errors_have(output.errors,"early is in the stage begin and runs after lonely, which is in the stage intent"),"%v",output.errors)
    testing.expectf(t,errors_have(output.errors,"late is in the stage end and runs before lost, which is in the stage intent"),"%v",output.errors)
    cycles:=0
    for message in output.errors {
        if strings.contains(message,"ring_a runs after ring_b by after or before; ring_b runs after ring_a by after or before. take one of those names out of after or before") {cycles+=1}
    }
    testing.expectf(t,cycles==1,"a cycle in two phases is one error: %v",output.errors)
    // An after towards a step of another phase orders nothing and is no error.
    testing.expectf(t,!errors_have(output.errors,"elsewhere"),"%v",output.errors)
}

// Inside a stage the data orders the steps: the ones that push to a queue run
// before the step of its library that takes it, and the writer of a table, of
// a storage or of events before the ones that read it. A step that pushes a
// request to the writer of what it reads runs before it, and so does one that
// names it: it reads what the last tick left. What several write (shared) is
// not ordered. A name that says what the data says changes nothing.
@(test)
the_data_of_a_stage_orders_its_steps :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"stages")
    if folder=="" {return}
    core_source:=`package core
@(storage,queue) Orders :: struct {count:int}
@(storage) News :: struct {log:Events(int)}
@(storage) Board :: struct {value:int}
@(component) Score :: struct {value:f32}
@(component,shared) Place :: struct {value:f32}
@(step="fixed") core_serve :: proc(orders:^Orders,news:^News,board:^Board) {}
`
    game_source:=`package game
import "mirai:core"
@(component) Mark :: struct {{value:f32}}
@(step="fixed"%s) game_show :: proc(scores:^core.Table(core.Score,.Read),news:core.Ref(core.News),board:core.Ref(core.Board)) {{}}
@(step="fixed") game_count :: proc(scores:^core.Table(core.Score),marks:^core.Table(Mark,.Read)) {{}}
@(step="fixed") game_mark :: proc(marks:^core.Table(Mark),orders:^core.Orders) {{}}
@(step="fixed") game_look :: proc(places:^core.Table(core.Place,.Read)) {{}}
@(step="fixed") game_move :: proc(places:^core.Table(core.Place)) {{}}
@(step="fixed") game_ask :: proc(board:core.Ref(core.Board),orders:^core.Orders) {{}}
@(step="fixed",before="game_count") game_peek :: proc(scores:^core.Table(core.Score,.Read)) {{}}
`
    want:=[]string{"game_mark","game_ask","core_serve","game_peek","game_count","game_show","game_look","game_move"}
    worlds:[2]string
    for name,i in ([]string{"",`,after="core_serve game_count"`}) {
        p,ok:=stages_project(t,folder,core_source,fmt.tprintf(game_source,name))
        if !ok {return}
        output:=world_generate(&p,context.temp_allocator)
        if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
        got:=calls_of(output.game_world,"game_fixed")
        testing.expectf(t,slice_equal(got,want),"%v",got)
        again:=world_generate(&p,context.temp_allocator)
        testing.expect(t,again.game_world==output.game_world && again.editor_world==output.editor_world,"two generations of the same sources differ")
        worlds[i]=output.game_world
    }
    testing.expect(t,worlds[0]==worlds[1],"a name that says what the data says changed the world")
}

// Steps that wait for each other through what they read, write, push and take
// are an error that names them, what makes each wait and the name that
// settles it; with that name the world is generated.
@(test)
a_cycle_of_the_data_is_an_error_one_name_settles :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"stages")
    if folder=="" {return}
    core_source:=`package core
@(storage,queue) Orders :: struct {count:int}
@(component) Stock :: struct {value:f32}
@(component) Price :: struct {value:f32}
@(component) Sale :: struct {value:f32}
@(step="fixed late") core_orders :: proc(orders:^Orders,sales:^Table(Sale)) {}
`
    game_source:=`package game
import "mirai:core"
@(step="fixed"%s) game_stock :: proc(stock:^core.Table(core.Stock),prices:^core.Table(core.Price,.Read)) {{}}
@(step="fixed") game_price :: proc(prices:^core.Table(core.Price),stock:^core.Table(core.Stock,.Read)) {{}}
@(step="late"%s) game_buy :: proc(orders:^core.Orders,shelf:^core.Table(Shelf,.Read)) {{}}
@(step="late") game_sold :: proc(shelf:^core.Table(Shelf),sales:^core.Table(core.Sale,.Read)) {{}}
@(component) Shelf :: struct {{value:f32}}
`
    cases:=[]struct{stock,buy:string,errors:[]string,fixed,late:[]string}{
        {"",`,before="game_sold"`,{
            "steps of the stage intent of fixed in the game loop wait for each other: game_stock runs after game_price, which writes Price, which game_stock reads; game_price runs after game_stock, which writes Stock, which game_price reads. a name wins over what the data says, so one name settles it: write before=\"game_price\" on game_stock, or after=\"game_stock\" on game_price, and game_stock reads Price as the last tick left it",
        },nil,nil},
        // A cycle through a request: the name it proposes is on what is read, which costs a request no tick.
        {`,before="game_price"`,"",{
            "core_orders runs after game_buy, which pushes to Orders, a queue core_orders takes; game_buy runs after game_sold, which writes Shelf, which game_buy reads; game_sold runs after core_orders, which writes Sale, which game_sold reads",
            "write before=\"game_sold\" on game_buy, or after=\"game_buy\" on game_sold, and game_buy reads Shelf as the last tick left it",
        },nil,nil},
        {`,before="game_price"`,`,before="game_sold"`,nil,{"core_orders","game_stock","game_price"},{"game_buy","core_orders","game_sold"}},
    }
    for c in cases {
        p,ok:=stages_project(t,folder,core_source,fmt.tprintf(game_source,c.stock,c.buy))
        if !ok {return}
        output:=world_generate(&p,context.temp_allocator)
        for part in c.errors {testing.expectf(t,errors_have(output.errors,part),"%s is missing in %v",part,output.errors)}
        if len(c.errors)>0 {
            testing.expectf(t,len(output.errors)==1,"%v",output.errors)
            continue
        }
        if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {continue}
        fixed,late:=calls_of(output.game_world,"game_fixed"),calls_of(output.game_world,"game_late")
        testing.expectf(t,slice_equal(fixed,c.fixed) && slice_equal(late,c.late),"%v %v",fixed,late)
    }
}

// In the world of the demo a seat's camera is settled with who drives what, before the seat's
// Move_Input: what a cinematic that ends releases, its input block and its camera override, is
// in force in the same tick, so its seat never walks through the camera it let go.
@(test)
a_seat_camera_is_settled_with_its_driving_before_its_move :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    p,error:=project.open(project.path(root,"demo"),root)
    defer project.close(&p)
    if !testing.expectf(t,error.code==.None,"the demo opens: %v",error) {return}
    output:=world_generate(&p)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    calls:=calls_of(output.game_world,"game_fixed")
    for order in ([][]string{
        {"input_drive","camera_select","camera_drive"},
        {"input_contexts_restore","input_contexts","input_seats","input_drive","input_mounts",
         "input_mount_contexts","camera_drive","vehicles_input","input_contexts_apply","interaction_step"},
    }) {
        at:=0
        for call in calls {
            if at<len(order) && call==order[at] {at+=1}
        }
        testing.expectf(t,at==len(order),"expected %v in this order in %v",order,calls)
    }
    // A server or a client without a renderer has loaded its launch scene when it opens the network, whose
    // handshake nothing answers for while the scene loads.
    inputs:=calls_of(output.game_world,"game_input")
    launch,launches:=slice.linear_search(inputs,"scene_launch")
    net,opens:=slice.linear_search(inputs,"net_begin")
    testing.expectf(t,launches && opens && launch<net,"scene_launch goes before net_begin in %v",inputs)
    for binding in ([]string{"info.world_query_open=p_physics.world_query_open",
                             "info.ground_query_open=p_terrain.ground_query_open",
                             "foliage_interaction_provider:p_foliage.Foliage_Interaction_Provider"}) {
        testing.expect(t,strings.contains(output.game_world,binding),binding)
    }
}

// Every first-party plugin that a project can name generates cleanly with only
// the dependencies its manifest declares.
@(test)
every_first_party_plugin_generates_with_only_its_dependencies :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    entries,read_err:=os.read_all_directory_by_path(project.path(root,"plugins"),context.temp_allocator)
    if !testing.expectf(t,read_err==nil,"plugins folder opens: %v",read_err) {return}
    arena:virtual.Arena
    if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) {return}
    defer virtual.arena_destroy(&arena)
    // The packages the generations share (core, std, the plugins each depends on) are parsed once, as a
    // build shares them between its stages: a folder parses the same whichever project reads it, and which
    // packages a generation takes still comes from the plugins of its project alone.
    parse_arena:virtual.Arena
    if !testing.expect(t,virtual.arena_init_growing(&parse_arena)==nil) {return}
    defer virtual.arena_destroy(&parse_arena)
    parsed:=parsed_make(virtual.arena_allocator(&parse_arena))
    for entry in entries {
        if entry.type!=.Directory {continue}
        manifest_path:=project.path(entry.fullpath,"plugin.mirai")
        raw,ok:=os.read_entire_file(manifest_path,context.temp_allocator)
        if ok!=nil {continue}
        if strings.contains(string(raw),"\"automatic\": true") || strings.contains(string(raw),"\"automatic\":true") {continue}
        folder:=base.test_folder(t,fmt.tprintf("plugin_%s",entry.name))
        if folder=="" {return}
        // One generation holds some 250 MiB: each plugin frees its own.
        defer virtual.arena_free_all(&arena)
        context.allocator=virtual.arena_allocator(&arena)
        context.temp_allocator=context.allocator
        manifest:=fmt.tprintf("{{\"name\":\"probe\",\"plugins\":[%q]}}\n",entry.name)
        if !testing.expect(t,os.write_entire_file(project.path(folder,"project.mirai"),manifest)==nil) {return}
        if !testing.expect(t,os.make_directory_all(project.path(folder,"game"))==nil) {return}
        if !testing.expect(t,os.write_entire_file(project.path(folder,"game","game.odin"),"package game\n")==nil) {return}
        p,error:=project.open(folder,root)
        if !testing.expectf(t,error.code==.None,"%s: open failed: %v",entry.name,error) {continue}
        output:=world_generate(&p,parsed=&parsed)
        testing.expectf(t,len(output.errors)==0,"%s: %v",entry.name,output.errors)
        project.close(&p)
    }
}

// A server step runs only where the rules are decided: the generated call
// returns before it on a client, also when a correction resimulates.
@(test)
a_server_step_is_skipped_on_a_client :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"stages")
    if folder=="" {return}
    core_source:=`package core
Network_Role :: enum u8 {Standalone,Server,Client}
@(storage,life="keep") Network :: struct {role:Network_Role}
@(storage) Clock :: struct {tick:u64}
`
    game_source:=`package game
import "mirai:core"
@(step="fixed",server) game_decide :: proc(clock:^core.Clock) {}
@(step="fixed") game_count :: proc(clock:core.Ref(core.Clock)) {}
`
    p,ok:=stages_project(t,folder,core_source,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        decide:=text[strings.index(text,"call_game_decide :: proc"):]
        decide=decide[:strings.index(decide,"\n}")]
        gate:=strings.index(decide,"    if w.network.role==.Client {return}\n")
        testing.expectf(t,gate>=0 && gate<strings.index(decide,"p_game.game_decide("),"%s",decide)
        count:=text[strings.index(text,"call_game_count :: proc"):]
        count=count[:strings.index(count,"\n}")]
        testing.expect(t,!strings.contains(count,"role==.Client"),count)
        testing.expect(t,slice_equal(calls_of(text,"game_fixed"),{"game_decide","game_count"}))
    }
    // Without core.Network the generator cannot know the role.
    testing.expect(t,os.write_entire_file(project.path(p.engine_root,"core","data.odin",allocator=context.temp_allocator),"package core\n@(storage) Clock :: struct {tick:u64}\n")==nil)
    output=world_generate(&p,context.temp_allocator)
    testing.expectf(t,errors_have(output.errors,"game_decide is server, and the world has no core.Network"),"%v",output.errors)
}

// The row of info.steps the generated world writes for a function, by
// name: its fields, whatever their order.
@(private)
step_written :: proc(text,name:string) -> string {
    at:=strings.index(text,fmt.tprintf("={{name=%q,",name))
    if at<0 {return ""}
    row:=text[at:]
    return row[:strings.index_byte(row,'\n')]
}

@(test)
early_readers_name_the_previous_values_they_use :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"previous")
    if folder=="" {return}
    data:=`package core
@(component) Position :: struct {x:f32}
@(storage) Speed :: struct {x:f32}
@(storage) Log :: struct {events:Events(int)}
@(storage,shared) Board :: struct {n:int}
@(step="fixed",stage="simulate")
move :: proc(t:^Table(Position),s:^Speed,l:^Log,b:^Board) {}
`
    read:=`package game
import "mirai:core"
@(step="fixed",stage="apply"%s)
look :: proc(t:^core.Table(core.Position,.Read),s:core.Speed,b:core.Board,l:core.Ref(core.Log)) {{}}
@(step="frame") show :: proc(s:core.Speed) {{}}
@(step="fixed",loops="editor") preview :: proc(s:core.Speed) {{}}
`
    p,ok:=stages_project(t,folder,data,fmt.tprintf(read,""))
    if !ok {return}
    errors:=world_generate(&p).errors
    testing.expectf(t,len(errors)==2 && errors_have(errors,"look","move","Position") &&
        errors_have(errors,"look","move","Speed"),"%v",errors)
    errors=params_errors(t,&p,fmt.tprintf(read,`,stale="core.Position Speed"`))
    testing.expectf(t,len(errors)==0,"%v",errors)
    errors=params_errors(t,&p,fmt.tprintf(read,`,stale="Position Wrong"`))
    testing.expect(t,errors_have(errors,"Wrong","does not read"))
}

@(test)
only_fixed_intent_exempts_early_game_reads_of_plugin_storage :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-storage")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/nav/plugin.mirai",`{"name":"nav","version":"1.0.0","parts":["Runtime"]}`},
        {"engine/plugins/nav/runtime/nav.odin",`package nav
import "mirai:core"
@(storage) Routes :: struct {count:int}
@(params) View :: struct {routes:core.Ref(Routes)}
@(step="input",stage="end") collect :: proc(routes:^Routes) {}
@(step="fixed late",stage="simulate") route :: proc(routes:^Routes) {}
`},
        {"game/project.mirai",`{"name":"Readers","plugins":["nav"]}`},
        {"game/game/game.odin","package game\n"},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    defer project.close(&p)
    read:=`package game
import "mirai:core"
import nav "plugins:nav/runtime"
@(component) Goal :: struct {{x:f32}}
@(storage) Score :: struct {{n:int}}
@(step="fixed late",stage="simulate") play :: proc(g:^core.Table(Goal),s:^Score) {{}}
@(step="%s",stage="%s"%s) plan :: proc(%s) {{}}
`
    for c in ([]struct {phase,stage,param,annotation,want:string}{
        {"input","intent","v:nav.View","","reads Routes before collect writes it in end"},
        {"input","intent","v:nav.View",`,stale="Routes"`,""},
        {"fixed","intent","v:nav.View","",""},
        {"fixed","intent","r:nav.Routes","",""},
        {"late","input","v:nav.View","","reads Routes"},
        {"fixed","apply","v:nav.View","","reads Routes"},
        {"fixed","intent","v:nav.View",`,stale="Routes"`,"has no effect"},
        {"fixed","intent","s:core.Ref(Score)","","reads Score"},
        {"fixed","intent","g:^core.Table(Goal,.Read)","","reads Goal"},
        {"fixed","intent","g:^core.Table(Goal,.Read),s:Score",`,stale="Goal Score"`,""},
    }) {
        errors:=params_errors(t,&p,fmt.tprintf(read,c.phase,c.stage,c.annotation,c.param))
        testing.expectf(t,len(errors)==0 if c.want=="" else
            len(errors)==1 && errors_have(errors,"plan",c.want),"%v: %v",c,errors)
    }
}

@(test)
only_stale_entries_that_cover_an_early_read_are_valid :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"obsolete-stale")
    if folder=="" {return}
    data:=`package core
@(component,life="runtime") World_Transform :: struct {x:f32}
@(component,life="save") Motion :: struct {x:f32}
@(component) Position :: struct {x:f32}
@(storage) Idle :: struct {x:f32}
@(step="fixed",stage="intent")
plan :: proc(t:^Table(World_Transform,.Read),m:^Table(Motion,.Read)) {}
@(step="late",stage="input")
preview :: proc(t:^Table(World_Transform,.Read)) {}
@(step="fixed late",stage="react")
move :: proc(t:^Table(World_Transform),m:^Table(Motion),p:^Table(Position)) {}
`
    read:=`package game
import "mirai:core"
@(step="fixed late"%s)
look :: proc(t:^core.Table(core.World_Transform,.Read),m:^core.Table(core.Motion,.Read),p:^core.Table(core.Position,.Read),i:core.Idle) {{}}
@(step="fixed",stage="react"%s)
react :: proc(t:^core.Table(core.World_Transform,.Read)) {{}}
`
    p,ok:=stages_project(t,folder,data,fmt.tprintf(read,`,stale="Position"`,""))
    if !ok {return}
    errors:=world_generate(&p).errors
    testing.expectf(t,len(errors)==0,"%v",errors)
    errors=params_errors(t,&p,fmt.tprintf(read,`,stale="Position core.Position Motion Idle"`,`,stale="World_Transform"`))
    testing.expectf(t,len(errors)==4,"%v",errors)
    for name in ([]string{"Position","Motion","Idle","World_Transform"}) {
        testing.expectf(t,errors_have(errors,name,"has no effect"),"%s in %v",name,errors)
    }
    errors=params_errors(t,&p,fmt.tprintf(read,`,stale="Position"`,`,stale="  "`))
    testing.expectf(t,len(errors)==1 && errors_have(errors,"react","empty stale"),"%v",errors)
}

@(test)
only_a_dependency_can_require_a_library_to_declare_a_stale_read :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"optional-writer")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin",`package core
@(component) Position :: struct {x:f32}
@(step="fixed") observe :: proc(p:^Table(Position,.Read)) {}
`},
        {"engine/plugins/mover/plugin.mirai",`{"name":"mover","version":"1.0.0","parts":["Runtime"]}`},
        {"engine/plugins/mover/runtime/move.odin",`package mover
import "mirai:core"
@(step="fixed",stage="simulate") move :: proc(p:^core.Table(core.Position)) {}
`},
        {"engine/plugins/watcher/plugin.mirai",`{"name":"watcher","version":"1.0.0","parts":["Runtime"]}`},
        {"engine/plugins/watcher/runtime/watch.odin",`package watcher
import "mirai:core"
@(step="fixed") watch :: proc(p:^core.Table(core.Position,.Read)) {}
`},
        {"game/project.mirai",`{"name":"Optional","plugins":["mover","watcher"]}`},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    defer project.close(&p)
    errors:=world_generate(&p).errors
    testing.expectf(t,len(errors)==0,"%v",errors)
    watcher,found:=project.plugin_find(p.plugins,"watcher")
    if !testing.expect(t,found) {return}
    base.text_set(p.plugins[watcher].manifest.dependencies[0][:],"mover")
    errors=world_generate(&p).errors
    testing.expectf(t,len(errors)==1 && errors_have(errors,"watch","Position","move"),"%v",errors)
}

@(test)
a_step_cycle_does_not_emit_spurious_unused_stale_errors :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"cycle-stale")
    if folder=="" {return}
    data:=`package core
@(component) A :: struct {x:f32}
@(component) B :: struct {x:f32}
@(component) C :: struct {x:f32}
@(step="fixed",stage="simulate") late_write :: proc(c:^Table(C)) {}
`
    game:=`package game
import "mirai:core"
@(step="fixed",stage="input",stale="C") reader :: proc(c:^core.Table(core.C,.Read)) {}
@(step="fixed",stage="intent",after="step_b") step_a :: proc(a:^core.Table(core.A),b:^core.Table(core.B,.Read)) {}
@(step="fixed",stage="intent",after="step_a") step_b :: proc(b:^core.Table(core.B),a:^core.Table(core.A,.Read)) {}
`
    p,ok:=stages_project(t,folder,data,game)
    if !ok {return}
    errors:=world_generate(&p).errors
    testing.expectf(t,len(errors)==1 && errors_have(errors,"wait for each other"),"%v",errors)
    testing.expectf(t,!errors_have(errors,"stale entry"),"%v",errors)
}
