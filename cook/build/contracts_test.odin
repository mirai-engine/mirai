package build

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"

@(private)
contracts_project :: proc(t:^testing.T,name,core_source:string,game_source:="package game\n") -> (p:project.Project,ok:bool) {
    folder:=base.test_folder(t,name)
    if folder=="" {return}
    engine:=project.path(folder,"engine",allocator=context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    for path in ([]string{project.path(engine,"core",allocator=context.temp_allocator),project.path(game,"game",allocator=context.temp_allocator)}) {
        if !testing.expect(t,os.make_directory_all(path)==nil) {return}
    }
    if !testing.expect(t,os.write_entire_file(project.path(engine,"core","data.odin",allocator=context.temp_allocator),core_source)==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(game,"game","game.odin",allocator=context.temp_allocator),game_source)==nil) {return}
    return project.Project{root=game,engine_root=engine},true
}

@(private)
params_errors :: proc(t:^testing.T,p:^project.Project,game_source:string) -> []string {
    testing.expect(t,os.write_entire_file(project.path(p.root,"game","game.odin",allocator=context.temp_allocator),game_source)==nil)
    return world_generate(p,context.temp_allocator).errors
}

// A table or a storage is the state of one library, whose functions write it
// in the order of the loop: another pushes to it when it is a queue, or
// writes it in the order of the loop when it says it is shared.
// core.Commands makes entities with rows of any component, and after the
// function core.settle comes to the tables that wait, which say so where the
// World was made; core.Ref(core.Entities) reads which are alive and asks for
// no settle of the World.
@(test)
data_has_one_writing_library_and_commands_make_entities :: proc(t:^testing.T) {
    core_source:=`package core
@(storage) State :: struct {value:i32}
@(storage,queue) Requests :: struct {count:i32}
@(storage,shared) Board :: struct {value:i32}
@(storage) Reports :: struct {log:Events(i32),lost:Events(i32)}
@(component) Thing :: struct {value:f32}
@(step="fixed") state_step :: proc(state:^State,requests:^Requests,board:^Board,reports:^Reports) {}
@(step="fixed") things_make :: proc(commands:Commands,entities:Ref(Entities),things:^Table(Thing,.Read)) {}
@(step="fixed") things_count :: proc(entities:Ref(Entities),things:^Table(Thing)) {}
@(step="fixed",prepare) things_age :: proc(things:^Table(Thing)) {}
`
    game_source:=`package game
import "mirai:core"
@(step="fixed") game_push :: proc(requests:^core.Requests,board:^core.Board,reports:core.Ref(core.Reports)) {}
@(step="fixed") game_watch :: proc(state:core.Stamp(core.State)) {}
@(step="late") game_hear :: proc(reports:core.Ref(core.Reports)) {}
`
    p,ok:=contracts_project(t,"contracts",core_source,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,"p_core.things_make(p_core.commands(w,app.info),p_core.ref(&w.entities),p_core.read(&w.thing))"),text)
        at:=strings.index(text,"p_core.things_make(")
        testing.expect(t,at>=0 && strings.contains(text[at:][:400],"p_core.settle(app.info,w,e)"))
        // A storage is read by change with the stamp of its row.
        testing.expect(t,strings.contains(text,"p_game.game_watch(p_core.Stamp(p_core.State){&w.storage_revisions[0]})"),text)
        // A reader of occurrences is handed what came since it last ran, by a cursor of its own
        // in each log, which the World copies with it for a step a rollback runs again.
        testing.expect(t,strings.contains(text,"    view_reports:=w.reports\n    cursor_changed=p_core.events_read(&view_reports.log,&w.event_cursors.seen[0]) || cursor_changed\n    cursor_changed=p_core.events_read(&view_reports.lost,&w.event_cursors.seen[1]) || cursor_changed\n"),text)
        testing.expect(t,strings.contains(text,"if cursor_changed {w.storage_revisions[") && strings.contains(text,"p_core.ref(&view_reports))") && strings.contains(text,"if ticked && p_core.events_age(&w.reports.log) {w.storage_revisions[") && strings.contains(text,"info.events_age=events_age"),text)
        // One of the frame keeps its cursor in the World, which a World replaced under it rewinds.
        testing.expect(t,strings.contains(text,"p_core.events_read(&view_reports.log,&w.frame_cursors[0])") && strings.contains(text,"w.frame_cursors[1]=min(w.frame_cursors[1],p_core.log_end(w.reports.lost.log))") && strings.contains(text,"info.events_rewind=events_rewind"),text)
        testing.expect(t,strings.contains(text,`name="things_age",library="core",phases={.Fixed,},loops={.Game,},prepare=true,`) && strings.contains(text,`name="things_count",library="core",phases={.Fixed,},loops={.Game,},prepare=false,`),text)
        // The settle is one loop of core over the tables of the World: none is written for it.
        testing.expect(t,!strings.contains(text,"settle :: proc") && !strings.contains(text,"info.settle"),text)
        count:=strings.index(text,"p_core.things_count(")
        _,_,after:=strings.partition(text[max(count,0):],"}\n\n")
        call:=text[max(count,0):][:len(text[max(count,0):])-len(after)]
        testing.expect(t,count>=0 && strings.contains(call,"p_core.table_settle(&w.thing,&w.entities)") && !strings.contains(call,"p_core.settle("),call)
    }
    // The state of a library written by another one is an error that says what to do.
    wrong:=`package game
import "mirai:core"
@(step="fixed") game_push :: proc(state:^core.State,reports:^core.Reports,things:^core.Table(core.Thing)) {}
`
    errors:=params_errors(t,&p,wrong)
    fix:="game_push sends a request through a @(storage,queue) of core, which a function of core takes and applies"
    testing.expectf(t,errors_have(errors,"write State",fix),"%v",errors)
    testing.expectf(t,errors_have(errors,"write Reports"),"%v",errors)
    testing.expectf(t,errors_have(errors,"of core and game_push of game write Thing in the game loop; a table or a storage has one writing library",fix),"%v",errors)
    // queue is of storages, and a storage of requests reports nothing.
    both:=`package core
@(storage,queue) Mixed :: struct {log:Events(i32)}
@(component,queue) Row :: struct {}
`
    testing.expect(t,os.write_entire_file(project.path(p.engine_root,"core","data.odin",allocator=context.temp_allocator),both)==nil)
    output=world_generate(&p,context.temp_allocator)
    for name in ([]string{"Mixed says queue","Row says queue"}) {
        testing.expectf(t,errors_have(output.errors,name),"%v",output.errors)
    }
}

// Clearing a World resets the storages derived from its entities: with the
// reset of their package, or freed and back to their default. Settings, what
// says keep or persist and the identity stay. The World_Info says of
// each storage which it is, for core.world_clear.
@(test)
clearing_a_world_resets_its_derived_storages :: proc(t:^testing.T) {
    core_source:=`package core
@(storage) Cache :: struct {values:[dynamic]i32}
@(storage) Tally :: struct {count:i32}
tally_free :: proc(t:^Tally) {}
TALLY_DEFAULT :: Tally{count=1}
@(component) Paced :: struct {speed:f32}
PACED_DEFAULT :: Paced{speed=3}
@(storage) Simulation :: struct {epoch:u32}
simulation_reset :: proc(s:^Simulation) {}
@(storage,queue) Requests :: struct {count:i32}
@(storage,life="keep") Clock :: struct {tick:u64}
@(storage,life="persist") Progress :: struct {level:i32}
@(storage,life="setting") Settings :: struct {value:i32}
@(storage,life="transient") World_Id :: struct {index,generation:u32}
`
    p,ok:=contracts_project(t,"contracts",core_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    text:=output.game_world
    testing.expect(t,!strings.contains(text,"clear_world"),"clearing a World is a loop of core")
    line :: proc(text,field:string) -> string {
        _,_,rest:=strings.partition(text,strings.concatenate({"offset_of(World,",field,"),"},context.temp_allocator))
        found,_,_:=strings.partition(rest,"\n")
        return found
    }
    testing.expect_value(t,line(text,"cache"),`.World,.None,nil,false,nil,false,false,"",false,false,{},false}`)
    testing.expect(t,strings.contains(text,"free_tally :: proc(value:rawptr) {p_core.tally_free(cast(^p_core.Tally)value)}"),text)
    testing.expect_value(t,line(text,"tally"),`.World,.None,default_tally,false,nil,false,false,"",false,false,{free=free_tally},false}`)
    testing.expect(t,strings.contains(text,"default_paced :: proc") && strings.contains(text,",default_paced,"),"a table starts its rows at the default of its component")
    testing.expect(t,strings.contains(text,"reset_simulation :: proc(value:rawptr) {p_core.simulation_reset(cast(^p_core.Simulation)value)}"),text)
    testing.expect_value(t,line(text,"simulation"),`.World,.None,nil,false,nil,false,false,"",false,false,{reset=reset_simulation},false}`)
    testing.expect_value(t,line(text,"clock"),`.World,.None,nil,false,nil,false,true,"",false,false,{},false}`)
    testing.expect_value(t,line(text,"progress"),`.World,.None,nil,false,nil,true,true,"",false,false,{},false}`)
    testing.expect_value(t,line(text,"settings"),`.World,.Project,nil,false,nil,false,false,"",false,false,{},false}`)
    testing.expect_value(t,line(text,"world_id"),`.World,.None,nil,false,nil,false,false,"",false,true,{},false}`)
    // keep and reset are of storages of the World that do not survive already.
    wrong:=`package core
@(storage,life="host",life="keep") Shared_State :: struct {}
@(component,life="keep") Row :: struct {}
@(storage,life="setting",life="keep") Kept_Setting :: struct {}
@(storage,life="keep") Both :: struct {}
both_reset :: proc(b:^Both) {}
@(storage,life="keep",life="persist") Repeated :: struct {}
@(component,life="runtime") @(life="runtime") Duplicate :: struct {}
@(component,life) Bare :: struct {}
@(storage,life=keep) Unquoted :: struct {}
@(storage,life="unknown") Unknown :: struct {}
@(storage,life="keep",life="transient") Local_Run :: struct {}
@(storage,life="transient",life="persist") Local_Profile :: struct {}
@(storage,life="host",life="transient") Local_Host :: struct {}
@(storage,life="setting",life="transient") Local_Setting :: struct {}
@(storage,life="runtime") Cache :: struct {}
@(component,life="host") Shared_Row :: struct {}
@(component,life="transient") Local_Row :: struct {}
@(storage,life="persist") Progress :: struct {}
progress_reset :: proc(p:^Progress) {}
@(storage,life="transient") Scratch :: struct {}
scratch_copy :: proc(a,b:^Scratch) -> bool {return true}
@(storage,life="host") Session :: struct {}
session_swap :: proc(a,b:^Session) {}
@(storage,queue) Requests :: struct {}
requests_save_prepare :: proc(r:^Requests,w:World_Ref) -> bool {return true}
@(storage,life="persist",queue) Asked :: struct {}
@(component,life="persist") Saved_Row :: struct {}
`
    testing.expect(t,os.write_entire_file(project.path(p.engine_root,"core","data.odin",allocator=context.temp_allocator),wrong)==nil)
    output=world_generate(&p,context.temp_allocator)
    expected:=[?]string{
        "Bare has life=","Unquoted has life=","Unknown has life=","Duplicate has life=",
        "Shared_State has life=","Row has life=","Kept_Setting has life=","both_reset cannot reset Both",
        "Asked says persist","Saved_Row has life=","Repeated has life=","Local_Run has life=",
        "Local_Profile has life=","Local_Host has life=","Local_Setting has life=",
        "Cache has life=","Shared_Row has life=","Local_Row has life=",
        "progress_reset cannot reset Progress","scratch_copy needs a copied World storage",
        "session_swap needs a copied World storage","requests_save_prepare needs a state storage",
    }
    for want in expected {testing.expectf(t,errors_have(output.errors,want),"missing %q in %v",want,output.errors)}
    testing.expect_value(t,len(output.errors),len(expected))
}

// The profile of the player keeps plain data: a persist storage that holds a
// dynamic array, a string or an Entity, also in a struct of its own or of
// another package of the world, is an error that names the field and says
// what to hold instead.
@(test)
the_progress_of_the_player_holds_plain_data :: proc(t:^testing.T) {
    core_source:=`package core
import "mirai:std/base"
Entity :: base.Entity
Unlock :: struct {name:string}
@(storage,life="persist") Plain :: struct {level:i32,best:[4]f32,name:[32]u8,id:base.Entity_Id}
`
    game_source:=`package game
import "mirai:core"
Slot :: struct {at:core.Entity}
@(storage,life="persist") Progress :: struct {levels:[dynamic]i32}
@(storage,life="persist") Records :: struct {slots:[4]Slot}
@(storage,life="persist") Unlocks :: struct {first:core.Unlock}
`
    p,ok:=contracts_project(t,"contracts",core_source,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    found:[3]bool
    for message in output.errors {
        testing.expectf(t,!strings.contains(message,"Plain"),"%s",message)
        found[0]||=strings.contains(message,"Progress.levels is a dynamic array") && strings.contains(message,"[N]T")
        found[1]||=strings.contains(message,"Records.slots.at is an Entity") && strings.contains(message,"Entity_Id")
        found[2]||=strings.contains(message,"Unlocks.first.name is a string") && strings.contains(message,"base.text_set")
    }
    testing.expectf(t,found==[3]bool{true,true,true},"%v",output.errors)
}

// Each function is written once with its binding and its settle; the loops
// call it in their order, which info.order gives core.world_run. A parameter
// with a default is an error: the generator binds every parameter.
@(test)
functions_are_called_from_the_loops_and_from_their_order :: proc(t:^testing.T) {
    core_source:=`package core
@(storage) Clock :: struct {tick:u64}
@(component) Thing :: struct {value:f32}
@(step="fixed late",loops="game editor",stage="end") things_move :: proc(things:^Table(Thing),clock:Clock) {}
@(step="fixed",loops="game editor") clock_read :: proc(clock:Ref(Clock)) {}
`
    p,ok:=contracts_project(t,"contracts",core_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect_value(t,strings.count(text,"call_things_move :: proc(world,shared,editor:rawptr,app_data:rawptr) {"),1)
        testing.expect_value(t,strings.count(text,"p_core.things_move(&w.thing,w.clock)"),1)
        testing.expect(t,strings.contains(text,"game_fixed :: proc(world,shared,editor:rawptr,app_data:rawptr) {\n    call_clock_read(world,shared,editor,app_data)\n    call_things_move(world,shared,editor,app_data)\n}"),text)
        testing.expect(t,strings.contains(text,"@(rodata) order_game_fixed:=[2]i32{1,0}"),text)
        testing.expect(t,strings.contains(text,"info.loops[.Game][.Late],info.order[.Game][.Late]=game_late,order_game_late[:]"),text)
        step:=step_written(text,"things_move")
        testing.expect(t,strings.contains(step,"phases={.Fixed,.Late,}") && strings.contains(step,"loops={.Game,.Editor,}"),step)
    }
    defaulted:=`package core
@(storage) Clock :: struct {tick:u64}
@(step="fixed") clock_read :: proc(clock:^Clock=nil,other:^Clock=nil) {}
`
    testing.expect(t,os.write_entire_file(project.path(p.engine_root,"core","data.odin",allocator=context.temp_allocator),defaulted)==nil)
    output=world_generate(&p,context.temp_allocator)
    testing.expectf(t,errors_have(output.errors,"clock_read gives a default to clock, other"),"%v",output.errors)
}

@(test)
a_queue_producer_needs_a_drainer_in_its_loop_and_while_paused :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"queue-phases","package core\n",`package game
import "mirai:core"
@(storage,queue) Inbox :: struct {queue:core.Queue(int)}
@(params) Post :: struct {inbox:^Inbox}
post :: proc(inbox:^Inbox) {core.push(&inbox.queue,1)}
drain :: proc(inbox:^Inbox) {core.take(&inbox.queue)}
@(step="frame") send :: proc(p:Post) {post(p.inbox)}
`)
    if !ok {return}
    source:=project.path(p.root,"game","game.odin",allocator=context.temp_allocator)
    original,error:=os.read_entire_file(source,context.temp_allocator)
    if !testing.expect(t,error==nil) {return}
    output:=world_generate(&p,context.temp_allocator)
    testing.expect(t,len(output.errors)==1 && strings.contains(output.errors[0],"without a draining step"))
    for phase in ([]string{"fixed","late"}) {
        game:=fmt.tprintf("%s\n@(step=%q) receive_inbox :: proc(inbox:^Inbox) {{drain(inbox)}}\n",
            string(original),phase)
        if !testing.expect(t,os.write_entire_file(source,game)==nil) {return}
        output=world_generate(&p,context.temp_allocator)
        if phase=="fixed" {
            testing.expect(t,len(output.errors)==1 && strings.contains(output.errors[0],"while paused"))
        } else {
            testing.expectf(t,len(output.errors)==0,"%v",output.errors)
            _,_,call:=strings.partition(output.editor_world,"call_receive_inbox :: proc")
            call,_,_=strings.partition(call,"\n}\n")
            testing.expect(t,strings.contains(call,"queue_state(&w.inbox.queue)") &&
                strings.index(call,"p_game.receive_inbox(")<strings.index(call,"w.storage_revisions["))
        }
    }
}

// A step of a game or of a plugin submits a debug shape to engine/render,
// which takes it: pushing to a queue is not writing it, and the world builds.
@(test)
a_step_of_another_package_submits_a_debug_shape :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"debug-draw")
    if folder=="" {return}
    engine:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    game:=project.path(folder,"project",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(project.path(game,"game",allocator=context.temp_allocator))==nil) {return}
    source:=`package game
import "mirai:core"
import "mirai:engine/render"
@(step="fixed") marks :: proc(draw:^render.Debug_Draw,time:core.Time) {
    render.debug_draw_line(draw,{},{0,f32(time.tick%2),0},{1,0,0,1},duration=1)
}
@(step="late") rays :: proc(draw:^render.Debug_Draw) {render.debug_ray(draw,{},{1,0,0},2,{0,1,0,1})}
`
    if !testing.expect(t,os.write_entire_file(project.path(game,"game","game.odin",allocator=context.temp_allocator),source)==nil) {return}
    p:=project.Project{root=game,engine_root=engine}
    output:=world_generate(&p,context.temp_allocator)
    testing.expectf(t,len(output.errors)==0,"%v",output.errors)
    testing.expect(t,strings.contains(output.game_world,"debug_draw_tick"),"render takes what a tick asks for")
}

// A storage owns the buffers. Rows keep offsets into them, including rows
// reached through type aliases, imported types and generic pools.
@(test)
world_storage_rejects_dynamic_rows_maps_and_procedures :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"storage",`package core
Pool :: struct($T:typeid) {values:[dynamic]T}
Nested :: struct {bad:[dynamic]f32}
`,`package game
import "mirai:core"
import "mirai:std/base"
Flat :: struct {first,count:int}
Nested :: core.Nested
Callback :: proc()
@(storage) Positions :: struct {rows:[dynamic]Flat,points:[dynamic]f32}
@(storage) Rigs :: struct {scratch:Nested,rows:[dynamic]Nested}
@(storage,life="keep") Groups :: struct {rows:core.Pool(Nested)}
@(storage) Pairs :: struct {rows:[2]struct {map_:map[int]int}}
@(storage,life="transient") Work :: struct {run:Callback}
@(storage) Queues :: struct {rows:[dynamic][dynamic]int}
@(storage,life="host") Resources :: struct {rows:[dynamic]Nested,run:Callback}
@(storage) Catalog :: struct {assets:[dynamic]struct {id:base.Asset_Id,pages:[dynamic]int}}
catalog_copy :: proc(dst,src:^Catalog) -> bool {return true}
catalog_free :: proc(c:^Catalog) {}
@(storage) Handles :: struct {rows:[dynamic]struct {id:base.Asset_Id,owner:core.Entity,points:[dynamic]int}}
handles_copy :: proc(dst,src:^Handles) -> bool {return true}
handles_free :: proc(c:^Handles) {}
@(storage) Callbacks :: struct {assets:[dynamic]struct {id:base.Asset_Id,callback:Callback}}
callbacks_copy :: proc(dst,src:^Callbacks) -> bool {return true}
callbacks_free :: proc(c:^Callbacks) {}
`)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    expected:=[]string{"Rigs.rows.bad is a dynamic array","Groups.rows.bad is a dynamic array",
        "Pairs.rows.map_ is a map","Work.run is a procedure pointer","Queues.rows is a dynamic array",
        "Handles.rows.points is a dynamic array","Callbacks.assets.callback is a procedure pointer"}
    for want in expected {testing.expectf(t,errors_have(output.errors,want),"missing %q in %v",want,output.errors)}
    testing.expect_value(t,len(output.errors),len(expected))
}

@(test)
helper_search_matches_all_words_and_reuses_the_source_index :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"helper-search","package core\n",`package game
spawn_wave :: proc(e:Enemy) {}
spawn_item :: proc() {}
// Add an enemy to the room.
spawn_actor :: proc() {}
`)
    if !ok {return}
    cache:World_Search_Cache
    defer world_search_destroy(&cache)
    _,hits:=world_search(&cache,&p,"ENEMY  spawn",false)
    if !testing.expect(t,len(hits)==2) {return}
    testing.expect(t,strings.contains(hits[0],"spawn_actor") && strings.contains(hits[1],"spawn_wave"))
    // A cache-only token proves that the second query never rebuilt the index.
    cache.helpers[0].docs="sentinel"
    _,again:=world_search(&cache,&p,"sentinel",false)
    testing.expect(t,len(again)==1)
    // Another process reads the index this one kept, and finds the same in it.
    kept:World_Search_Cache
    defer world_search_destroy(&kept)
    index:=project.cache_path(p.root,"search.index",allocator=context.temp_allocator)
    data,error:=os.read_entire_file(index,context.temp_allocator)
    if !testing.expect(t,error==nil,"the index is kept") {return}
    at:=strings.index(string(data),"Add an enemy")
    if !testing.expect(t,at>0) {return}
    copy(data[at:],"KEPT") // only the index kept says so
    testing.expect(t,os.write_entire_file(index,data)==nil)
    _,read:=world_search(&kept,&p,"kept spawn",false)
    testing.expect(t,len(read)==1 && strings.contains(read[0],"spawn_actor"))
    _,both:=world_search(&kept,&p,"spawn",false)
    testing.expect_value(t,len(both),3)
    // One cut short, or of another layout, is not read: the sources are.
    for broken in ([][]byte{data[:len(data)-3],data[:9],{}}) {
        testing.expect(t,os.write_entire_file(index,broken)==nil)
        world_search_destroy(&kept)
        _,read=world_search(&kept,&p,"ENEMY spawn",false)
        testing.expect_value(t,len(read),2)
    }
    file:=project.path(p.root,"game","game.odin",allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(file,"package game\nspawn_enemy :: proc() {}\n")==nil) {return}
    _,fresh:=world_search(&cache,&p,"spawn enemy",false)
    testing.expect(t,len(fresh)==1 && strings.contains(fresh[0],"spawn_enemy"))
}

// A cache in World storage is copied into every tick of a rollback and takes
// part in its comparison: one that only looks at tables is transient, unless
// what its steps also write goes back with it, and what follows from a
// transient stamp is transient too.
@(test)
a_cache_of_the_world_says_it_is_transient :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"caches",`package core
Seen :: struct {version,gone:u64}
Shape :: distinct u64
@(component) Thing :: struct {value:f32}
`)
    if !ok {return}
    LOOK :: "@(step=\"fixed\") look :: proc(cache:^Cache,things:^core.Table(core.Thing,.Read)) {}"
    FRAME :: "@(step=\"frame\") look :: proc(cache:^Cache,things:^core.Table(core.Thing,.Read)) {}"
    WRITE :: "@(step=\"fixed\") look :: proc(cache:^Cache,things:^core.Table(core.Thing)) {}"
    HOLDS,FRAMES,MIXED :: "holds only what it last saw","no fixed step uses","say mirai:\"transient\" in each field"
    for c in ([]struct{name,storage,step,error:string}{
        {"cursors alone","@(storage) Cache :: struct {seen:[2]core.Seen,shape:core.Shape}",LOOK,HOLDS},
        {"a stamp alone","@(storage) Cache :: struct {revision:u64 `mirai:\"transient\"`}",LOOK,HOLDS},
        {"cursors that go back with the rows they decide","@(storage) Cache :: struct {seen:core.Seen}",WRITE,""},
        {"cursors declared transient","@(storage,life=\"transient\") Cache :: struct {seen:core.Seen}",LOOK,""},
        {"a cache of the frame","@(storage) Cache :: struct {seen:core.Seen,rows:[dynamic]i32}",FRAME,FRAMES},
        {"a cache a tick reads","@(storage) Cache :: struct {seen:core.Seen,rows:[dynamic]i32}",LOOK,""},
        {"state of the frame","@(storage) Cache :: struct {rows:[dynamic]i32}",FRAME,""},
        {"a stamp and what is made from it","@(storage) Cache :: struct {revision:u64 `mirai:\"transient\"`,rows:[dynamic]i32}",LOOK,MIXED},
        {"both transient, beside state","@(storage) Cache :: struct {revision:u64 `mirai:\"transient\"`,rows:[dynamic]i32 `mirai:\"transient\"`,asked:[dynamic]i32}",LOOK,""},
        {"a version it counts for its readers","@(storage) Cache :: struct {version:u64 `mirai:\"transient\"`,rows:[dynamic]i32}\ncache_reset :: proc(cache:^Cache) {}",LOOK,""},
        {"a storage that copies itself","@(storage) Cache :: struct {revision:u64 `mirai:\"transient\"`,rows:[dynamic]i32}\ncache_copy :: proc(dst,src:^Cache) -> bool {return true}",LOOK,""},
    }) {
        errors:=params_errors(t,&p,fmt.tprintf("package game\nimport \"mirai:core\"\n%s\n%s\n",c.storage,c.step))
        if c.error=="" {testing.expectf(t,len(errors)==0,"%s: %v",c.name,errors)
        } else {testing.expectf(t,len(errors)==1 && errors_have(errors,"game.odin(3)","Cache",c.error),"%s: %v",c.name,errors)}
    }
}
