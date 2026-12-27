package build

import "core:strings"
import "core:testing"

@(private="file")
PARAMS_CORE :: `package core
@(storage) Clock :: struct {tick:u64}
@(storage,queue) Asks :: struct {count:i32}
@(storage) Tally :: struct {count:i32}
@(component) Spot :: struct {value:f32}
@(component) Mark :: struct {value:f32}
@(params) Looker :: struct {spots:^Table(Spot,.Read),asks:Ref(Asks),clock:Clock}
@(params) Mover :: struct {spots:^Table(Spot),asks:^Asks,tally:^Tally}
`

// A @(params) struct reaches a step as its fields would one by one: the call
// builds it with each field bound as that parameter alone, and what it
// writes is written by the step, with its settle, its check of writes and
// its writing library.
@(test)
a_params_struct_binds_each_field_as_its_parameter :: proc(t:^testing.T) {
    game_source:=`package game
import "mirai:core"
@(params) Outer :: struct {look:core.Looker,spots:^core.Table(core.Spot,.Read)}
@(params) Middle :: struct {outer:Outer}
@(step="fixed",requires="core.Spot") game_look :: proc(marks:^core.Table(core.Mark),group:Middle,world:core.World_Read) {}
@(step="fixed") game_move :: proc(move:core.Mover,asks:^core.Asks,clock:core.Clock) {}
`
    p,ok:=contracts_project(t,"params",PARAMS_CORE,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect_value(t,strings.count(text,"p_game.game_look(&w.mark,p_game.Middle{outer=p_game.Outer{look=p_core.Looker{spots=read_1,asks=p_core.ref(&w.asks),clock=w.clock},spots=read_1}},p_core.world_read(p_core.world_ref(w,app.info)))"),1)
        testing.expect_value(t,strings.count(text,"p_game.game_move(p_core.Mover{spots=&w.spot,asks=&w.asks,tally=&w.tally},&w.asks,w.clock)"),1)
        _,_,look:=strings.partition(text,"call_game_look :: proc")
        look,_,_=strings.partition(look,"\n}\n")
        testing.expect(t,strings.count(look,"p_core.read(&w.spot)")==1)
        guard:=strings.index(look,"if p_core.count(&w.spot)==0 &&")
        profile:=strings.index(look,"profile_step_begin")
        testing.expect(t,guard>=0 && profile>guard && !strings.contains(look,"p_core.settle(app.info"))
        at:=strings.index(text,"call_game_move :: proc")
        if !testing.expect(t,at>=0) {continue}
        call:=text[at:]
        call=call[:strings.index(call,"\n}\n")]
        testing.expect(t,strings.contains(call,"p_core.write_check_begin(p_core.raw(&w.spot),size_of(p_core.Spot))"),call)
        testing.expect(t,strings.contains(call,"p_core.table_settle(&w.spot,&w.entities)"),call)
    }
    // The table a @(params) writes is written by its library, as if the step received it alone.
    errors:=params_errors(t,&p,`package game
import "mirai:core"
@(step="fixed") game_move :: proc(move:core.Mover) {}
@(step="fixed") game_push :: proc(spots:^core.Table(core.Spot)) {}
`)
    testing.expectf(t,len(errors)==0,"%v",errors)
}

// What a step writes reaches it once: by itself and in a @(params), or in two
// of them, is an error that says which to take out. What it only reads, or a
// queue it pushes to, may come twice.
@(test)
a_written_datum_reaches_a_step_once :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"params",PARAMS_CORE,`package game
import "mirai:core"
@(step="fixed") game_loose :: proc(move:core.Mover,spots:^core.Table(core.Spot,.Read)) {}
@(step="fixed") game_twice :: proc(a:core.Mover,b:core.Mover) {}
@(step="fixed") game_pushes :: proc(look:core.Looker,asks:^core.Asks,spots:^core.Table(core.Spot,.Read)) {}
@(params) Itself :: struct {marks:^core.Table(core.Mark),seen:^core.Table(core.Mark,.Read)}
@(step="fixed") game_itself :: proc(it:Itself) {}
`)
    if !ok {return}
    errors:=world_generate(&p,context.temp_allocator).errors
    testing.expectf(t,errors_have(errors,"game_loose receives Spot as the field spots of the @(params) Mover and as its parameter spots, and writes it","take its parameter spots out and use Mover.spots"),"%v",errors)
    testing.expectf(t,errors_have(errors,"game_twice receives","receive Mover once"),"%v",errors)
    testing.expectf(t,!errors_have(errors,"game_pushes"),"%v",errors)
    testing.expectf(t,errors_have(errors,"game_itself receives Mark","take marks or seen out of Itself"),"%v",errors)
}

// A step that declares core.World_Read only reads: one that makes a
// core.World_Ref of it, by itself or in a helper, is told to receive it.
@(test)
a_step_that_reads_the_world_cannot_write_through_it :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"params",PARAMS_CORE+"World_Ref :: struct {data:rawptr}\nWorld_Read :: distinct World_Ref\n",`package game
import "mirai:core"
@(params) Viewer :: struct {world:core.World_Read}
replace :: proc(w:core.World_Ref) {}
hand :: proc(w:core.World_Read) {replace(core.World_Ref(w))}
look :: proc(w:core.World_Read) {}
@(step="frame") game_cast :: proc(world:core.World_Read) {replace(core.World_Ref(world))}
@(step="frame") game_transmute :: proc(world:core.World_Read) {w:=transmute(core.World_Ref)world;replace(w)}
@(step="frame") game_helper :: proc(world:core.World_Read) {hand(world)}
@(step="frame") game_grouped :: proc(view:Viewer) {hand(view.world)}
@(step="frame") game_reads :: proc(world:core.World_Read) {look(world)}
@(step="frame") game_writes :: proc(world:core.World_Ref) {replace(world)}
`)
    if !ok {return}
    errors:=world_generate(&p,context.temp_allocator).errors
    for name in ([]string{"game_cast","game_transmute","game_helper","game_grouped","game_reads","game_writes"}) {
        refused:=name!="game_reads" && name!="game_writes"
        testing.expectf(t,errors_have(errors,name,"receive core.World_Ref")==refused,"%s: %v",name,errors)
    }
}

// A @(params) groups step parameters by value. A cycle, a pointer, or
// a field that cannot be bound has a diagnostic.
@(test)
a_params_struct_rejects_cycles_and_invalid_fields :: proc(t:^testing.T) {
    p,ok:=contracts_project(t,"params",PARAMS_CORE,`package game
import "mirai:core"
@(params) Outer :: struct {inner:Inner}
@(params) Inner :: struct {outer:Outer}
@(params) Odd :: struct {count:int}
@(params) Empty :: struct {}
@(params,component) Both :: struct {value:f32}
@(step="fixed") game_pointer :: proc(move:^core.Mover) {}
@(step="fixed") game_untyped :: proc(marks:^core.Table(core.Mark,.Read),count:=3) {}
`)
    if !ok {return}
    errors:=world_generate(&p,context.temp_allocator).errors
    for want in ([]string{
        "Outer nests itself through @(params)",
        "the field count of Odd is int",
        "Empty is @(params) and has no fields",
        "Both is @(params) and a component",
        "game_pointer receives ^core.Mover, a @(params) struct, by pointer: receive it by value, core.Mover",
        "game_untyped gives a default to count",
    }) {testing.expectf(t,errors_have(errors,want),"missing %q in %v",want,errors)}
}

// What the application owns reaches a step by the type that names it, alone
// or in a @(params): the call hands out what host.App holds. Asked for in
// another form, the error says which form to receive.
@(test)
a_part_of_the_application_reaches_a_step_by_its_type :: proc(t:^testing.T) {
    game_source:=`package game
import "base:runtime"
import "mirai:core"
import "mirai:host"
import mixer "mirai:audio"
import erender "mirai:engine/render"
import "mirai:std/jobs"
@(params) Loader :: struct {assets:^host.Assets,allocator:runtime.Allocator,spots:^core.Table(core.Spot,.Read)}
@(step="frame") game_load :: proc(loader:Loader,job_system:^jobs.Job_System) {}
@(step="fixed") game_move :: proc(pool:^jobs.Job_System=nil) {}
@(step="render") game_draw :: proc(renderer:^erender.Renderer,extras:^host.Frame_Extras,m:^mixer.Mixer,app:^host.App) {}
`
    p,ok:=contracts_project(t,"params",PARAMS_CORE,game_source)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        testing.expect(t,strings.contains(text,"p_game.game_load(p_game.Loader{assets=app.assets,allocator=app.allocator,spots=p_core.read(&w.spot)},&app.jobs)"))
        testing.expect(t,strings.contains(text,"p_game.game_draw(app.renderer,&app.extras,app.mixer,app)"))
        testing.expect(t,strings.contains(text,"p_game.game_move(&app.jobs)"))
    }
    errors:=params_errors(t,&p,`package game
import "base:runtime"
import "mirai:host"
@(step="frame") game_load :: proc(assets:host.Assets,allocator:^runtime.Allocator,content:^host.Content) {}
`)
    testing.expectf(t,errors_have(errors,"the parameter assets of game_load is host.Assets, and the application hands that part out as ^host.Assets: receive ^host.Assets"),"%v",errors)
    testing.expectf(t,errors_have(errors,"the parameter allocator of game_load is ^runtime.Allocator, and the application hands that part out as runtime.Allocator"),"%v",errors)
    testing.expectf(t,errors_have(errors,"the parameter content of game_load is ^host.Content","a part of the application (^host.Assets"),"%v",errors)
}

@(test)
owned_binds_the_table_and_a_shared_remote_read :: proc(t:^testing.T) {
    source:=PARAMS_CORE+`@(component) Remote :: struct {}
@(step="fixed") core_mark :: proc(marks:^Table(Mark)) {}
`
    p,ok:=contracts_project(t,"owned",source,`package game
import "mirai:core"
@(params) Data :: struct {marks:core.Owned(core.Mark,.Read)}
@(step="fixed") move :: proc(spots:core.Owned(core.Spot),args:Data) {}
`)
    if !ok {return}
    output:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(output.errors)==0,"%v",output.errors) {return}
    for text in ([]string{output.game_world,output.editor_world}) {
        for part in ([]string{
            "p_core.Owned(p_core.Spot){table=&w.spot,remotes=read_1}",
            "p_game.Data{marks=p_core.Owned(p_core.Mark,.Read){table=p_core.read(&w.mark),remotes=read_1}}",
            "read_1:=p_core.read(&w.remote)",
            "p_core.write_check_begin(p_core.raw(&w.spot),size_of(p_core.Spot))",
            "p_core.table_settle(&w.spot,&w.entities)",
        }) {testing.expectf(t,strings.contains(text,part),"missing %s",part)}
    }
    errors:=params_errors(t,&p,`package game
import "mirai:core"
@(step="fixed") move :: proc(marks:core.Owned(core.Mark)) {}
@(step="fixed") twice :: proc(a:core.Owned(core.Spot),b:^core.Table(core.Spot)) {}
@(step="fixed") pointer :: proc(a:^core.Owned(core.Spot)) {}
`)
    for part in ([]string{"write Mark in the game loop","twice receives Spot","by pointer"}) {
        testing.expectf(t,errors_have(errors,part),"%s: %v",part,errors)
    }
}
