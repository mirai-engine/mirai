package gui

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:ui"

// A node of a screen is found where its tree was built, in window points at
// the scale of its context; one that was not built is not.
@(test)
the_rect_of_a_node_of_a_screen_is_in_window_points :: proc(t:^testing.T) {
    tree:ui.Widget_Tree
    testing.expect(t,ui.tree_init(&tree))
    defer ui.tree_destroy(&tree)
    root:=ui.tree_node(&tree,-1,{kind=.Box,name="root",layout={padding=ui.padding_all(10)}})
    ui.tree_node(&tree,root,{kind=.Button,name="play",text="Play",layout={width=ui.fixed(40),height=ui.fixed(20)}})
    ui.tree_node(&tree,root,{kind=.Box,name="gone",flags={.Collapsed}})
    instance:ui.Tree_Instance
    testing.expect(t,ui.tree_instance_init(&instance,&tree,nil))
    defer ui.tree_instance_destroy(&instance)
    ctx:ui.Context
    testing.expect(t,ui.context_init(&ctx,{no_font=true}))
    defer ui.context_destroy(&ctx)
    e:=core.entity_make(4,2)
    ui.frame_begin(&ctx,{size={400,300},scale=2,dt=1.0/60,pointer_absent=true})
    ui.id_push(&ctx,screen_scope(&ctx,e))
    ui.tree_build(&ctx,&tree,&instance,{})
    ui.id_pop(&ctx)
    ui.frame_end(&ctx)
    rect,found:=screen_node_rect(&ctx,&tree,&instance,e,1)
    testing.expect(t,found)
    testing.expect_value(t,rect,ui.Rect{20,20,80,40})
    _,found=screen_node_rect(&ctx,&tree,&instance,core.entity_make(5,2),1)
    testing.expect(t,!found,"another screen builds under another scope")
    _,found=screen_node_rect(&ctx,&tree,&instance,e,2)
    testing.expect(t,!found)
}

@(test)
the_events_of_a_frame_wait_for_a_tick_that_does_not_run_again :: proc(t:^testing.T) {
    gui:Gui
    events:UI_Events
    defer {delete(gui.pending);delete(events.items)}
    seen:u64
    append(&gui.pending,UI_Event{entity=core.entity_make(1,1),name=7,kind=.Clicked})
    gui_events_deliver(&events,&gui,core.Time{tick=3,resimulating=true},nil)
    got,_:=core.log_since(events.log,&seen)
    testing.expect(t,len(got)==0 && len(gui.pending)==1)
    gui_events_deliver(&events,&gui,core.Time{tick=5},nil)
    got,_=core.log_since(events.log,&seen)
    testing.expect(t,len(got)==1 && len(gui.pending)==0 && got[0].name==7)
}

@(test)
a_name_asked_is_kept_once_for_the_screen_it_was_asked_of :: proc(t:^testing.T) {
    gui_:Gui
    a,b:=core.entity_make(1,1),core.entity_make(2,1)
    events:UI_Events
    event_asked(core.ref(&events),a,"play",.Clicked)
    testing.expect_value(t,gui_.names_asked.count,0)
    event_asked(core.ref(&events),a,"play",.Clicked,&gui_)
    event_asked(core.ref(&events),a,"play",.Clicked,&gui_)
    event_asked(core.ref(&events),b,"play",.Clicked,&gui_)
    event_asked(core.ref(&events),a,"",.Clicked,&gui_)
    testing.expect_value(t,gui_.names_asked.count,2)
    testing.expect(t,gui_.names_asked.names[0].name==base.name_hash("play") && gui_.names_asked.names[0].entity==a,"what was asked, each once")
}

@(test)
the_helpers_read_the_events :: proc(t:^testing.T) {
    entity:=core.entity_make(1,1)
    events:UI_Events
    defer delete(events.items)
    append(&events.items,
        UI_Event{entity=entity,name=base.name_hash("play"),kind=.Clicked},
        UI_Event{entity=entity,name=base.name_hash("volume"),kind=.Changed,value=0.5},
        UI_Event{entity=entity,kind=.Back},
        UI_Event{kind=.Menu},
    )
    testing.expect(t,menu_pressed(core.ref(&events)))
    _,play:=ui_event(core.ref(&events),entity,"play",.Clicked)
    _,quit:=ui_event(core.ref(&events),entity,"quit",.Clicked)
    testing.expect(t,play && !quit)
    change,ok:=ui_event(core.ref(&events),entity,"volume",.Changed)
    testing.expect(t,ok && change.value==0.5)
    testing.expect(t,back(core.ref(&events),entity))
    _,missing:=ui_event({},entity,"play",.Clicked)
    testing.expect(t,!missing && !menu_pressed({}),"without a Gui there are no events")
}

// An event reaches a step of the tick and one of the frame once each, in
// frames with several ticks and with none (the clock stopped), and goes
// through the frame phase only while no tick runs.
@(test)
an_event_reaches_each_reader_once_whatever_ticks_ran :: proc(t:^testing.T) {
    gui:Gui
    events:UI_Events
    defer {delete(gui.pending);delete(events.items)}
    clock:=core.CLOCK_DEFAULT
    ticked,framed:u64
    read :: proc(t:^testing.T,events:^UI_Events,cursor:^u64,want:int,loc:=#caller_location) {
        got,_:=core.log_since(events.log,cursor)
        testing.expect_value(t,len(got),want,loc=loc)
    }
    // Two ticks in a frame: the first has it, and the frame phase too.
    append(&gui.pending,UI_Event{name=7,kind=.Clicked})
    gui_events_deliver(&events,&gui,core.Time{tick=1},nil)
    read(t,&events,&ticked,1)
    gui_events_deliver(&events,&gui,core.Time{tick=2},nil)
    read(t,&events,&ticked,0)
    gui_events_frame(&events,&gui,core.ref(&clock))
    read(t,&events,&framed,1)
    testing.expect_value(t,gui.deliveries,u64(1))
    clock.paused=true
    // Stopped: no tick runs, and it comes through the frame phase, once, and to the next tick.
    append(&gui.pending,UI_Event{name=8,kind=.Clicked})
    gui_events_frame(&events,&gui,core.ref(&clock))
    read(t,&events,&framed,1)
    testing.expect(t,len(gui.pending)==0 && gui.deliveries==2)
    gui_events_frame(&events,&gui,core.ref(&clock))
    read(t,&events,&framed,0)
    clock.paused=false
    gui_events_deliver(&events,&gui,core.Time{tick=3},nil)
    read(t,&events,&ticked,1)
    // A tick that runs again does not get what the frame phase gave.
    gui_events_deliver(&events,&gui,core.Time{tick=3,resimulating=true},nil)
    read(t,&events,&ticked,0)
}

@(test)
a_tick_that_runs_again_gets_the_events_it_got :: proc(t:^testing.T) {
    gui:Gui
    events:UI_Events
    defer {delete(gui.pending);delete(events.items)}
    seen:u64
    got:=proc(events:^UI_Events,seen:^u64) -> []UI_Event {
        items,_:=core.log_since(events.log,seen)
        return items
    }
    append(&gui.pending,UI_Event{entity=core.entity_make(1,1),name=7,kind=.Clicked})
    gui_events_deliver(&events,&gui,core.Time{tick=5},nil)
    testing.expect_value(t,len(got(&events,&seen)),1)
    gui_events_deliver(&events,&gui,core.Time{tick=6},nil)
    testing.expect_value(t,len(got(&events,&seen)),0)
    gui_events_deliver(&events,&gui,core.Time{tick=5,resimulating=true},nil)
    again:=got(&events,&seen)
    testing.expect(t,len(again)==1 && again[0].name==7)
    gui_events_deliver(&events,&gui,core.Time{tick=6,resimulating=true},nil)
    testing.expect_value(t,len(got(&events,&seen)),0)
    // A save took the clock back: tick 5 of the new run did not get them.
    gui_events_deliver(&events,&gui,core.Time{tick=2},nil)
    gui_events_deliver(&events,&gui,core.Time{tick=5,resimulating=true},nil)
    testing.expect_value(t,len(got(&events,&seen)),0)
}

// That it got them again tells the frame phase alone: the state of the world is the one of the first time,
// which is what a rollback check compares.
@(test)
a_tick_that_runs_again_leaves_the_state_it_left :: proc(t:^testing.T) {
    straight,replay:Events_Test_World
    if !test_world_init(t,&straight) {return}
    defer test_world_destroy(&straight)
    if !test_world_init(t,&replay) {return}
    defer test_world_destroy(&replay)
    gui:Gui
    defer delete(gui.pending)
    append(&gui.pending,UI_Event{entity=core.entity_make(1,1),name=7,kind=.Clicked})
    empty:=core.world_state_hash(&straight,test_world_info(&straight))
    gui_events_deliver(&straight.events,&gui,core.Time{tick=5},nil)
    gui_events_deliver(&replay.events,&gui,core.Time{tick=5,resimulating=true},nil)
    testing.expect(t,len(straight.events.items)==1 && len(replay.events.items)==1)
    hash:=core.world_state_hash(&straight,test_world_info(&straight))
    testing.expect(t,hash!=empty,"the events are state")
    testing.expect_value(t,core.world_state_hash(&replay,test_world_info(&replay)),hash)
}

// A correction rewinds the log and the readers of the frame with it (events_rewind), and the ticks
// that run again push their events again: the tick acts on them, the frame already did. A menu that
// toggles in the frame phase would close by itself.
@(test)
the_frame_does_not_get_again_the_events_of_a_tick_that_ran_again :: proc(t:^testing.T) {
    gui:Gui
    events:UI_Events
    defer {delete(gui.pending);delete(events.items)}
    clock:=core.CLOCK_DEFAULT
    ticked,framed:u64
    menu :: proc(events:^UI_Events,cursor:^u64) -> bool {
        view:=events^
        core.events_read(&view.queue,cursor)
        return menu_pressed(core.ref(&view))
    }
    append(&gui.pending,UI_Event{kind=.Menu,item=-1})
    gui_events_deliver(&events,&gui,core.Time{tick=5},nil)
    gui_events_frame(&events,&gui,core.ref(&clock))
    testing.expect(t,menu(&events,&ticked) && menu(&events,&framed))
    // Back to before tick 5.
    core.log_reset(&events.log)
    ticked,framed=core.log_end(events.log),core.log_end(events.log)
    gui_events_deliver(&events,&gui,core.Time{tick=5,resimulating=true},nil)
    testing.expect(t,menu(&events,&ticked),"the tick that runs again gets what it got")
    gui_events_deliver(&events,&gui,core.Time{tick=6},nil)
    gui_events_frame(&events,&gui,core.ref(&clock))
    testing.expect(t,!menu(&events,&framed),"the frame got the menu twice")
    // The next press reaches both.
    append(&gui.pending,UI_Event{kind=.Menu,item=-1})
    gui_events_deliver(&events,&gui,core.Time{tick=7},nil)
    gui_events_frame(&events,&gui,core.ref(&clock))
    testing.expect(t,menu(&events,&ticked) && menu(&events,&framed))
}

@(test)
the_top_screen_of_each_player_takes_input_and_the_rest_are_passive :: proc(t:^testing.T) {
    plan:=[?]Planned{
        {order=0,input=.Passive},             // a HUD of the window
        {order=5,input=.Menu},                // a menu, covered by the modal
        {order=9,input=.Modal},               // on top of the window
        {order=20,input=.Menu,hiding=true},   // going away: it takes nothing
        {order=1,input=.Menu,player=1},       // the menu of the first player
        {order=3,input=.Passive,player=1},    // over it, a HUD that takes nothing
        {order=50,world=true,input=.Menu},    // world widgets never take input
    }
    stack_resolve(plan[:])
    tops:=[?]bool{false,false,true,false,true,false,false}
    for entry,i in plan {
        testing.expectf(t,entry.top==tops[i] && entry.passive==!tops[i],"screen %d: top %v passive %v",i,entry.top,entry.passive)
    }
}

@(test)
a_screen_back_on_top_gets_its_focus_back :: proc(t:^testing.T) {
    ctx:ui.Context
    testing.expect(t,ui.context_init(&ctx,{no_font=true}))
    defer ui.context_destroy(&ctx)
    menu:Instance
    // On top, it keeps what has the focus.
    ui.focus_set(&ctx,ui.Id(11))
    focus_restore(&ctx,&menu,true)
    instance_built(&menu,&Planned{top=true},{present=true})
    menu.focus=ctx.focus
    // Covered by another screen, which moves the focus to its own widgets.
    focus_restore(&ctx,&menu,false)
    instance_built(&menu,&Planned{},{present=true})
    ui.focus_set(&ctx,ui.Id(22))
    // On top again: the focus comes back to where it was.
    focus_restore(&ctx,&menu,true)
    testing.expect_value(t,ctx.focus,ui.Id(11))
    // Still on top, the focus moves as navigation moves it.
    instance_built(&menu,&Planned{top=true},{present=true})
    ui.focus_set(&ctx,ui.Id(33))
    focus_restore(&ctx,&menu,true)
    testing.expect_value(t,ctx.focus,ui.Id(33))
}

@(test)
a_hidden_screen_builds_until_nothing_of_it_shows :: proc(t:^testing.T) {
    gui:Gui
    defer {delete(gui.instances);delete(gui.unblock)}
    e:=core.entity_make(3,1)
    append(&gui.instances,Instance{entity=e,blocking=true})
    instance:=&gui.instances[0]
    testing.expect(t,!screen_hiding(instance)) // never shown: a hidden screen does not start
    gui.frame=1
    instance.seen=1
    instance_built(instance,&Planned{},{present=true})
    testing.expect(t,screen_hiding(instance))
    // Its entity is hidden: it builds hidden while its nodes play as they hide.
    hiding:=Planned{hiding=true}
    instance_built(instance,&hiding,{present=true,animating=true})
    instances_sweep(&gui)
    testing.expect_value(t,len(gui.instances),1)
    testing.expect(t,screen_hiding(&gui.instances[0]))
    // Nothing is left of it: it goes, and the seats it blocked are let go.
    instance_built(&gui.instances[0],&hiding,{present=false})
    testing.expect(t,!screen_hiding(&gui.instances[0]))
    instances_sweep(&gui)
    testing.expect_value(t,len(gui.instances),0)
    testing.expect(t,len(gui.unblock)==1 && gui.unblock[0]==e)
}

@(private)
@(test_world)
Bind_Test_World :: struct {
    using world:Test_World,
    healths:core.Table(Bind_Test_Health),
    match:Bind_Test_Match,
}
@(private) Bind_Test_Health :: struct {value:f32,most:f32}

@(private) @(storage,life="machine")
Bind_Test_Match :: struct {seconds:f32}

@(test)
paths_read_the_components_and_storages_of_the_world_by_name :: proc(t:^testing.T) {
    w:Bind_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    core.add(&w.healths,e,Bind_Test_Health{3,10})
    test_world_settle(&w)
    gui:Gui
    gui.allocator=context.allocator
    defer gui_free(&gui)
    b:=Bind{gui=&gui,world=core.world_read(test_world_ref(&w)),write=test_world_ref(&w)}
    host:=bind_host(&b)
    // A component, by its name, is the row of the entity with its stamp.
    _,storage,found:=host.source(host.user,base.name_hash("Bind_Test_Health"))
    testing.expect(t,found && !storage)
    data,stamp:=host.fetch(host.user,base.name_hash("Bind_Test_Health"),base.Entity(e))
    testing.expect(t,data!=nil && (^Bind_Test_Health)(data).value==3)
    _,_=core.get(&w.healths,e)
    _,same:=host.fetch(host.user,base.name_hash("Bind_Test_Health"),base.Entity(e))
    testing.expect_value(t,same,stamp)
    core.edit(&w.healths,e).value=4
    _,moved:=host.fetch(host.user,base.name_hash("Bind_Test_Health"),base.Entity(e))
    testing.expect(t,moved!=stamp,"a write moves the stamp")
    none,_:=host.fetch(host.user,base.name_hash("Bind_Test_Health"),base.Entity(core.entity_make(9,1)))
    testing.expect(t,none==nil)
    // A storage has no stamps: its bytes are compared.
    _,storage,found=host.source(host.user,base.name_hash("Bind_Test_Match"))
    testing.expect(t,found && storage)
    revisions:=w.storage_revisions
    data,stamp=host.fetch(host.user,base.name_hash("Bind_Test_Match"),0)
    testing.expect(t,data==&w.match && stamp==0)
    testing.expect_value(t,w.storage_revisions,revisions)
    data=host.edit(host.user,base.name_hash("Bind_Test_Match"),0)
    testing.expect(t,data==&w.match && w.storage_revisions!=revisions)
    testing.expect(t,host.edit(host.user,base.name_hash("Bind_Test_Health"),e)!=nil)
    _,_,found=host.source(host.user,base.name_hash("Missing"))
    testing.expect(t,!found)

    // With the memory ending at each request in turn, a name that finds none
    // for its source is not found, and with memory enough it is.
    Limit :: struct {owner:runtime.Allocator,remaining:int}
    limit_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        limit:=(^Limit)(data)
        if size>0 && (mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed) {
            if limit.remaining<=0 {return nil,.Out_Of_Memory}
            limit.remaining-=1
        }
        return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
    }
    named,refused:=false,false
    for served:=0;!named && served<64;served+=1 {
        limit:=Limit{context.allocator,served}
        limited:=runtime.Allocator{limit_proc,&limit}
        low:Gui
        low.allocator=limited
        low.sources=make([dynamic]Bound_Source,limited)
        binding:=Bind{gui=&low,world=core.world_read(test_world_ref(&w))}
        {
            context.allocator=limited
            low_host:=bind_host(&binding)
            _,_,named=low_host.source(low_host.user,base.name_hash("Bind_Test_Health"))
            row,_:=low_host.fetch(low_host.user,base.name_hash("Bind_Test_Health"),base.Entity(e))
            testing.expectf(t,(row!=nil)==named,"with %d requests served: found %v, its row %v",served,named,row!=nil)
        }
        refused||=!named
        limit.remaining=max(int)
        gui_free(&low)
    }
    testing.expect(t,named && refused,"refused without memory, and with it the source is found")
}

@(test)
tree_events_become_ui_events_with_the_entity_a_drop_came_from :: proc(t:^testing.T) {
    screen,inventory:=core.entity_make(4,2),core.entity_make(7,1)
    drop:=ui.Tree_Event{name=base.name_hash("slot"),kind=.Dropped,item=2,from=base.name_hash("icon"),from_item=5,from_owner=u64(inventory)}
    event:=event_of(screen,drop)
    testing.expect(t,event.entity==screen && event.kind==.Dropped && event.item==2)
    testing.expect(t,event.from==base.name_hash("icon") && event.from_item==5 && event.from_entity==inventory)
    field:=ui.Tree_Event{name=base.name_hash("name"),kind=.Submitted,item=-1}
    _=base.text_set(field.text[:],"Ada")
    events:UI_Events
    defer delete(events.items)
    append(&events.items,event,event_of(screen,field))
    append(&events.items,event_of(screen,{name=base.name_hash("buy"),kind=.Clicked,item=3}))
    append(&events.items,event_of(screen,{name=base.name_hash("fade"),kind=.Finished,from=base.name_hash("out")}))
    append(&events.items,UI_Event{entity=screen,kind=.Back})
    found,dropped_ok:=dropped(core.ref(&events),screen,"slot")
    testing.expect(t,dropped_ok && found.from_entity==inventory)
    item,clicked_ok:=clicked_item(core.ref(&events),screen,"buy")
    _,other:=clicked_item(core.ref(&events),inventory,"buy")
    testing.expect(t,clicked_ok && item==3 && !other)
    submit,submitted_ok:=ui_event(core.ref(&events),screen,"name",.Submitted)
    testing.expect(t,submitted_ok && base.text_get(submit.text[:])=="Ada")
    done,ended:=ui_event(core.ref(&events),screen,"fade",.Finished)
    testing.expect(t,ended && done.from==base.name_hash("out"))
    testing.expect(t,back(core.ref(&events),screen) && !back(core.ref(&events),inventory))
}

@(test)
prompts_follow_the_bindings_of_the_family :: proc(t:^testing.T) {
    JUMP,MOVE,LOOK :: inp.Action(20),inp.Action(21),inp.Action(1)
    m:inp.Input_Map
    inp.input_map_action(&m,JUMP,.Button)
    inp.input_map_bind(&m,JUMP,inp.binding_key(.Space))
    inp.input_map_bind(&m,JUMP,inp.binding_gamepad_button(.South))
    inp.input_map_bind(&m,JUMP,inp.binding_gamepad_button(.North,gamepad=3))
    inp.input_map_action(&m,MOVE,.Axis2)
    inp.input_map_bind(&m,MOVE,inp.binding_keys(.A,.D,.S,.W))
    inp.input_map_bind(&m,MOVE,inp.binding_gamepad_stick(.Left))
    inp.input_map_bind(&m,MOVE,{inputs={.Dpad_Left,.Dpad_Right,.Dpad_Down,.Dpad_Up}})
    inp.input_map_action(&m,LOOK,.Axis2)
    inp.input_map_bind(&m,LOOK,inp.binding_mouse_delta())
    out:[ui.PROMPT_CAPACITY]ui.Prompt
    count:=prompts_of(&m,JUMP,.Keyboard,-1,out[:])
    testing.expect(t,count==1 && out[0].input==.Key && out[0].text=="Space")
    count=prompts_of(&m,JUMP,.PlayStation,0,out[:])
    testing.expect(t,count==1 && out[0].input==.South && out[0].family==.PlayStation)
    count=prompts_of(&m,JUMP,.Xbox,-1,out[:])
    testing.expect(t,count==2 && out[1].input==.North)
    count=prompts_of(&m,MOVE,.Keyboard,-1,out[:])
    testing.expect(t,count==4 && out[0].text=="A" && out[3].text=="W")
    count=prompts_of(&m,MOVE,.Nintendo,-1,out[:])
    testing.expect(t,count==2 && out[0].input==.Stick_Left && out[1].input==.Dpad)
    count=prompts_of(&m,LOOK,.Keyboard,-1,out[:])
    testing.expect(t,count==1 && out[0].input==.Mouse_Move)
    testing.expect_value(t,prompts_of(&m,LOOK,.Xbox,-1,out[:]),0)

    // A chord comes first, joined by a Plus; a family that does not show it shows nothing of that binding.
    inp.input_map_unbind(&m,JUMP)
    inp.input_map_bind(&m,JUMP,inp.binding_chord(inp.binding_key(.S),inp.code_key(.Left_Control)))
    inp.input_map_bind(&m,JUMP,inp.binding_chord(inp.binding_gamepad_button(.South),inp.code_key(.Left_Shift)))
    count=prompts_of(&m,JUMP,.Keyboard,-1,out[:])
    testing.expect(t,count==3 && out[0].text=="Left_Control" && out[1].input==.Plus && out[2].text=="S")
    testing.expect_value(t,prompts_of(&m,JUMP,.Xbox,-1,out[:]),0)
}

@(test)
the_dpad_and_the_stick_navigate_and_repeat_while_held :: proc(t:^testing.T) {
    pads:[core.GAMEPAD_CAPACITY]core.Gamepad
    pads[1]={connected=true,down={.Dpad_Down},pressed={.Dpad_Down,.South}}
    r:Pad_Repeat
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.016),ui.Pads{.Down,.Accept})
    // Another player's gamepad does not reach this one.
    other:Pad_Repeat
    testing.expect_value(t,pad_input(&other,pads[:],0,0.016),ui.Pads{})
    pads[1].pressed={}
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.3),ui.Pads{})
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.15),ui.Pads{.Down}) // past the delay it repeats
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.05),ui.Pads{})
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.06),ui.Pads{.Down})
    // The stick past half its travel is a direction too.
    pads[1].down={}
    pads[1].axes[.Left_X]=0.8
    testing.expect_value(t,pad_input(&r,pads[:],-1,0.016),ui.Pads{.Right})
    testing.expect_value(t,pad_input(&r,pads[:],1,0.016),ui.Pads{})
}

@(test)
the_family_of_a_player_follows_the_devices_it_has :: proc(t:^testing.T) {
    pads:[core.GAMEPAD_CAPACITY]core.Gamepad
    pads[0]={connected=true,family=.PlayStation}
    pads[1]={connected=true,family=.Nintendo}
    first,second:ui.Prompt_Family
    // The first player has the keyboard and gamepad 0; the second, gamepad 1.
    used :: proc(first,second:^ui.Prompt_Family,device:core.Device,pads:[]core.Gamepad) {
        family_update(first,device,pads,true,0)
        family_update(second,device,pads,false,1)
    }
    used(&first,&second,{gamepad=true,slot=0},pads[:])
    testing.expect(t,first==.PlayStation && second==.Keyboard)
    used(&first,&second,{gamepad=true,slot=1},pads[:])
    testing.expect(t,first==.PlayStation && second==.Nintendo)
    used(&first,&second,{},pads[:])
    testing.expect(t,first==.Keyboard && second==.Nintendo)
}

@(test)
a_context_without_changes_or_input_shows_its_last_frame :: proc(t:^testing.T) {
    s:Surface
    key:=Surface_Key{size={1280,720},scale=1,density=1}
    input:=ui.Input{size={1280,720},pointer={10,10}}
    testing.expect(t,!surface_skips(&s,false,input,key,{},false)) // nothing shown yet
    s.shown,s.key,s.input=true,key,input
    testing.expect(t,surface_skips(&s,false,input,key,{},false))
    testing.expect(t,!surface_skips(&s,true,input,key,{},false))  // a ui step draws in it
    testing.expect(t,!surface_skips(&s,false,input,key,{},true))  // an interface changed
    moved:=input
    moved.pointer={11,10}
    testing.expect(t,!surface_skips(&s,false,moved,key,{},false))
    moved.pointer_absent=true
    s.input.pointer_absent=true
    testing.expect(t,surface_skips(&s,false,moved,key,{},false))  // a pointer that is absent moves nothing
    pressed:core.Input
    pressed.gamepads[2].pressed={.North}
    testing.expect(t,!surface_skips(&s,false,input,key,pressed,false))
    resized:=key
    resized.scale=1.5
    testing.expect(t,!surface_skips(&s,false,input,resized,{},false))
    s.viewed=true
    testing.expect(t,!surface_skips(&s,false,input,key,{},false))  // a camera is drawn every frame
}

@(test)
the_reference_scales_the_interfaces_with_the_scale_of_the_player :: proc(t:^testing.T) {
    testing.expect_value(t,surface_scale({1920,1080},{reference={1280,720}},1),f32(1.5))
    testing.expect_value(t,surface_scale({960,540},{reference={1280,720}},2),f32(1.5))
    testing.expect_value(t,surface_scale({1920,1080},{},0),f32(1))
    app:=new(host.App)
    defer free(app)
    app.density,app.drawable=1,{960,540}
    app.ui_input={size={960,540},pointer={420,352}}
    settings:=UI_Settings{reference={1920,1080}}
    repeat:Pad_Repeat
    for area in ([2][4]i32{{44,84,916,456},{}}) {
        app.scene=area
        for p in 0..=1 {
            rect:=surface_rect(app,p,1)
            input:=surface_input(&repeat,app,settings,1,nil,rect,true,-1)
            testing.expect_value(t,input.scale,f32(456.0/1080.0) if area.w>0 else f32(0.5))
            testing.expect_value(t,input.size,app.ui_input.size)
            testing.expect_value(t,input.pointer,app.ui_input.pointer)
        }
    }
    // Before the first window frame populates ui_input.size (headless offscreen audit), fall back to drawable/density.
    app.scene={}
    app.density=2
    testing.expect_value(t,host.app_ui_size(app),app.ui_input.size)
    for size in ([][2]f32{{},{900,0},{0,500}}) {
        app.ui_input.size=size
        testing.expect_value(t,host.app_ui_size(app),[2]f32{480,270})
        rect:=surface_rect(app,0,1)
        testing.expect_value(t,rect,[4]f32{0,0,480,270})
        testing.expect_value(t,surface_scale(rect.zw,settings,1),f32(0.25))
        testing.expect_value(t,app.ui_input.size,size)
    }
}

@(test)
a_modal_on_top_blocks_the_seats_it_covers_until_it_leaves :: proc(t:^testing.T) {
    w:Seats_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    first,second,menu,pause:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,first,inp.Seat{})
    core.add(&w.seats,second,inp.Seat{slot=1})
    test_world_settle(&w)
    state:inp.Seats
    requests:inp.Seat_Requests
    defer delete(requests.items)
    contexts:inp.Input_Contexts
    context_requests:inp.Context_Requests
    defer delete(context_requests.items)
    gui:Gui
    defer {delete(gui.instances);delete(gui.unblock)}
    append(&gui.instances,Instance{entity=menu,modal=true,taking=true,player=2},Instance{entity=pause,modal=true,taking=true})
    testing.expect(t,modal_apply(&gui,{&state},core.read(&w.seats),&requests,{&contexts},&context_requests))
    testing.expect_value(t,len(requests.items),2)
    testing.expect(t,requests.items[0].kind==.Block_Add && requests.items[0].seat==second && requests.items[0].owner==menu)
    testing.expect(t,requests.items[1].kind==.Block_Add && requests.items[1].seat==core.NONE && requests.items[1].owner==pause)
    testing.expect_value(t,len(context_requests.items),0)
    clear(&requests.items)
    // Applied by input, the blocks are not asked again.
    state.blocks[0]={owner=menu,seat=second,mask=inp.ALL_ACTIONS,active=true}
    state.blocks[1]={owner=pause,mask=inp.ALL_ACTIONS,active=true}
    testing.expect(t,modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests) && len(requests.items)==0)
    // Off the top, or gone, they give the seats back.
    gui.instances[0].modal,gui.instances[0].taking=false,false
    pop(&gui.instances)
    append(&gui.unblock,pause)
    testing.expect(t,!modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests))
    testing.expect_value(t,len(requests.items),2)
    testing.expect(t,requests.items[0].kind==.Block_Remove && requests.items[1].kind==.Block_Remove)
    testing.expect(t,!gui.instances[0].blocking)
    // Reopening before the next tick cancels the pending release of the applied block.
    gui.instances[0].modal,gui.instances[0].taking=true,true
    modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests)
    testing.expect(t,len(requests.items)==2 && requests.items[0].kind==.Block_Remove &&
        requests.items[1].kind==.Block_Add && requests.items[1].owner==menu)
}

// What a Modal takes from the seats it covers, its own buttons still get:
// they read the actions they name past its block, and the game does not.
@(test)
the_buttons_of_a_modal_get_the_actions_it_takes_from_the_game :: proc(t:^testing.T) {
    DROP :: inp.Action(4)
    w:Seats_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    seat,inventory,cinematic:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,seat,inp.Seat{})
    test_world_settle(&w)
    bindings:inp.Input_Map
    inp.input_map_action(&bindings,DROP,.Button)
    inp.input_map_bind(&bindings,DROP,inp.binding_key(.X))
    inp.input_map_compile(&bindings)
    device:=core.Input{keys_down={.X},keys_pressed={.X}}
    inp.seat_feed(inp.seat_runtime_edit(&w.seat_runtime,seat),&device,&bindings,false,1.0/60)
    state:inp.Seats
    state.blocks[0]={owner=inventory,mask=inp.ALL_ACTIONS,active=true}
    inp.seat_runtime_edit(&w.seat_runtime,seat).blocked=inp.ALL_ACTIONS
    names:=[1]core.Name_Info{{type=inp.Action,value=i64(DROP),name="drop_item"}}
    info:=test_world_info(&w)
    info.names=names[:]
    test_info_index(info)
    app:=new(host.App)
    defer free(app)
    app.info=info
    gui:Gui
    instance:=Instance{entity=inventory}
    src:=Source{gui=&gui,app=app,player=1,seat=seat,seat_state=core.ref(&state),seat_runtime=core.ref(&w.seat_runtime),seats=core.read(&w.seats),building=&instance}
    down,pressed,held:=source_action(&src,base.name_hash("drop_item"))
    testing.expect(t,down && pressed && held>0)
    testing.expect(t,!inp.seat_action(core.ref(&w.seat_runtime),seat,DROP).down,"the game does not get it")
    instance.entity=cinematic
    down,pressed,held=source_action(&src,base.name_hash("drop_item"))
    testing.expect(t,!down && !pressed && held==0,
        "another interface does not read past the block of the Modal")
}

// A screen on top with an input context puts the seats it covers in it,
// modal for a Modal, instead of blocking them, and takes them out as it leaves.
@(test)
a_screen_with_an_input_context_puts_the_seats_it_covers_in_it :: proc(t:^testing.T) {
    MENU :: inp.Input_Context(1)
    w:Seats_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    inventory:=core.create(&w.entities)
    state:inp.Seats
    requests:inp.Seat_Requests
    defer delete(requests.items)
    contexts:inp.Input_Contexts
    context_requests:inp.Context_Requests
    defer delete(context_requests.items)
    gui:Gui
    defer {delete(gui.instances);delete(gui.unblock)}
    append(&gui.instances,Instance{entity=inventory,modal=true,taking=true,input_context=MENU})
    testing.expect(t,modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests))
    testing.expect_value(t,len(requests.items),0)
    if testing.expect_value(t,len(context_requests.items),1) {
        r:=context_requests.items[0]
        testing.expect(t,!r.leave && r.owner==inventory && r.seat==core.NONE && r.input_context==MENU && r.modal)
    }
    clear(&context_requests.items)
    // Applied by input, it is not asked again.
    contexts.entries[0]={owner=inventory,input_context=MENU,modal=true,active=true}
    testing.expect(t,modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests) && len(context_requests.items)==0)
    gui.instances[0].modal,gui.instances[0].taking=false,false
    testing.expect(t,!modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests))
    testing.expect(t,len(context_requests.items)==1 && context_requests.items[0].leave && !gui.instances[0].entered)
    gui.instances[0].modal,gui.instances[0].taking=true,true
    modal_apply(&gui,{&state},&w.seats,&requests,{&contexts},&context_requests)
    testing.expect(t,len(context_requests.items)==1 && !context_requests.items[0].leave)
}

@(test)
a_screen_kept_from_its_last_frame_is_built_again_for_another_device_or_language :: proc(t:^testing.T) {
    app:=new(host.App)
    defer free(app)
    instance:Instance
    entry:Planned
    ctx:ui.Context
    rect:=[4]f32{0,0,800,600}
    first:=screen_key(app.assets,&ctx,&instance,&entry,0,rect)
    ctx.game.family=.PlayStation
    pad:=screen_key(app.assets,&ctx,&instance,&entry,0,rect)
    testing.expect(t,pad!=first,"the prompts of another device")
    ctx.game.language="pl"
    testing.expect(t,screen_key(app.assets,&ctx,&instance,&entry,0,rect)!=pad,"the texts of another language")
}

@(test)
the_last_event_of_a_kind_is_what_a_widget_asks_for :: proc(t:^testing.T) {
    screen:=core.entity_make(4,2)
    events:UI_Events
    defer delete(events.items)
    typed :: proc(kind:ui.Tree_Event_Kind,text:string) -> ui.Tree_Event {
        e:=ui.Tree_Event{name=base.name_hash("name"),kind=kind,item=-1}
        _=base.text_set(e.text[:],text)
        return e
    }
    append(&events.items,event_of(screen,typed(.Changed,"A")),event_of(screen,typed(.Submitted,"Ad")))
    append(&events.items,event_of(screen,typed(.Changed,"Ada")),event_of(screen,typed(.Submitted,"Ada")))
    field,ok:=ui_event(core.ref(&events),screen,"name",.Changed)
    testing.expect(t,ok && base.text_get(field.text[:])=="Ada")
    field,ok=ui_event(core.ref(&events),screen,"name",.Submitted)
    testing.expect(t,ok && base.text_get(field.text[:])=="Ada")
    _,ok=ui_event(core.ref(&events),screen,"other",.Changed)
    testing.expect(t,!ok)
}

@(test)
a_screen_that_shows_a_camera_or_particles_is_built_every_frame :: proc(t:^testing.T) {
    ctx:ui.Context
    testing.expect(t,ui.context_init(&ctx,{no_font=true}))
    defer ui.context_destroy(&ctx)
    gui:Gui
    instance:=Instance{shown=true}
    entry:Planned
    testing.expect(t,screen_retains(&gui,&ctx,&instance,&entry))
    // Drawn again from what it drew, it would show a texture its source let go.
    instance.live=true
    testing.expect(t,!screen_retains(&gui,&ctx,&instance,&entry))
    instance.live=false
    instance_built(&instance,&entry,{present=true,watches_hold=true})
    testing.expect(t,!screen_retains(&gui,&ctx,&instance,&entry))
}

@(test)
the_instances_of_an_entity_are_found_after_others_go :: proc(t:^testing.T) {
    gui:Gui
    defer {delete(gui.instances);delete(gui.unblock);core.entity_map_destroy(&gui.index)}
    a,b:=core.entity_make(1,1),core.entity_make(2,1)
    put :: proc(gui:^Gui,e:core.Entity,slot:int) {
        slots:=core.entity_map_get(&gui.index,e)
        if slots==nil {slots,_=core.entity_map_put(&gui.index,e,Instance_Slots{})}
        append(&gui.instances,Instance{entity=e,slot=slot})
        slots[slot]=i32(len(gui.instances))
    }
    put(&gui,a,0);put(&gui,b,instance_slot(true,2));put(&gui,a,instance_slot(true,0))
    gui.frame=1
    gui.instances[1].seen,gui.instances[2].seen=1,1
    // The screen of a goes and the last instance takes its place.
    instances_sweep(&gui)
    testing.expect_value(t,len(gui.instances),2)
    testing.expect(t,instance_find(&gui,a,0)==nil)
    widget:=instance_find(&gui,a,instance_slot(true,0))
    testing.expect(t,widget!=nil && widget.entity==a && widget.slot==1)
    other:=instance_find(&gui,b,instance_slot(true,2))
    testing.expect(t,other!=nil && other.entity==b)
    gui.frame=2
    instances_sweep(&gui)
    testing.expect(t,len(gui.instances)==0 && core.entity_map_get(&gui.index,a)==nil && core.entity_map_get(&gui.index,b)==nil)
}

@(test)
a_fixed_panel_shows_its_face_toward_the_forward_of_its_entity :: proc(t:^testing.T) {
    rotation:=panel_rotation(quaternion128(1))
    face:=linalg.quaternion_mul_vector3(rotation,[3]f32{0,0,1})
    right:=linalg.quaternion_mul_vector3(rotation,[3]f32{1,0,0})
    testing.expect(t,linalg.distance(face,[3]f32{0,0,-1})<1e-5,"it faces -Z, as any entity")
    testing.expect(t,linalg.distance(right,[3]f32{-1,0,0})<1e-5,"so what looks at it reads it from left to right")
    // Half a turn more and the panel looks at +Z.
    turned:=panel_rotation(quaternion128(quaternion(w=0,x=0,y=1,z=0)))
    testing.expect(t,linalg.distance(linalg.quaternion_mul_vector3(turned,[3]f32{0,0,1}),[3]f32{0,0,1})<1e-5)
}

@(test)
widgets_out_of_sight_are_not_built_and_the_nearest_come_first :: proc(t:^testing.T) {
    view:=Player_View{camera={position={0,0,5},forward={0,0,-5},up={0,1,0},fov_y=90,near=0.1,far=100},rect={0,0,1000,1000}}
    widget:=WORLD_WIDGET_DEFAULT
    _,ahead:=widget_seen(&view,widget,{0,0,0},{},1)
    _,behind:=widget_seen(&view,widget,{0,0,10},{},1)
    _,aside:=widget_seen(&view,widget,{20,0,4},{},1)
    _,edge:=widget_seen(&view,widget,{5.5,0,0},{},1) // its panel, 2 m wide, reaches into the view
    testing.expect(t,ahead && !behind && !aside && edge)
    // A Screen widget keeps the size of the screens: the reference fitted to the view, times the
    // player's scale; a Meters one does not change.
    on_screen:=widget
    on_screen.sizing,on_screen.scale=.Screen,2
    testing.expect_value(t,widget_unit(&view,on_screen,{},1),f32(2))
    testing.expect_value(t,widget_unit(&view,on_screen,{reference={2000,1000}},1),f32(1))
    testing.expect_value(t,widget_unit(&view,on_screen,{reference={2000,1000}},1.5),f32(1.5))
    testing.expect_value(t,widget_unit(&view,widget,{reference={2000,1000}},1.5),widget.scale)
    app:host.App
    _,mesh:=mesh_seen(app.renderer,nil,&view,core.Entity(7),{0,0,10})
    testing.expect(t,mesh,"a mesh not drawn yet is seen: the frame that draws it says where it is")
    candidates:=[?]Widget_Candidate{{player=1,distance=3},{player=0,distance=9},{player=1,distance=1},{player=0,distance=2}}
    sort_candidates(candidates[:])
    testing.expect(t,candidates[0].distance==2 && candidates[1].distance==9 && candidates[2].distance==1 && candidates[3].distance==3)
}

@(test)
the_depth_read_around_the_ray_hides_what_is_behind_where_the_point_falls_in_its_frame :: proc(t:^testing.T) {
    camera:=gpu.Camera{position={0,0,5},forward={0,0,-1},up={0,1,0},fov_y=90,near=0.1}
    view:=Player_View{camera=camera,index=1}
    probes:=[2]gpu.Depth_Probe_Result{{probe={pixel={10,10},view=0,camera=camera,size={1000,600}}},{probe={pixel={500,300},view=1,camera=camera,size={1000,600}}}}
    for &cell in probes[1].cells {cell=3} // a wall 3 m along the view
    view.depth=probe_nearest(probes[:],1,{520,300})
    testing.expect(t,view.depth==&probes[1],"the probe of its view")
    testing.expect(t,scene_hides(&view,{0,0,0},1.01,0.02),"5 m along the view is behind the wall")
    testing.expect(t,!scene_hides(&view,{0,0,2.5},1.01,0.02),"2.5 m is in front of it")
    testing.expect(t,!scene_hides(&view,{0,0,2},1.01,0.02),"on the wall it is what the scene shows")
    // A point off the pixel of the probe falls in the cell where its frame shows it.
    testing.expect(t,scene_hides(&view,{0.1,0,0},1.01,0.02))
    // Out of the patch the probe cannot say, and nothing is reached there until one reads it.
    testing.expect(t,scene_hides(&view,{4,0,0},1.01,0.02))
    for &cell in probes[1].cells {cell=0}
    testing.expect(t,!scene_hides(&view,{0,0,0},1.01,0.02),"where nothing is drawn nothing hides")
    view.depth=nil
    testing.expect(t,!scene_hides(&view,{4,0,0},1.01,0.02),"without a probe yet nothing is known to be in the way")
}

@(test)
what_a_frame_nests_too_deep_is_a_problem_of_the_frame_that_did_it :: proc(t:^testing.T) {
    ctx:ui.Context
    testing.expect(t,ui.context_init(&ctx,{no_font=true}))
    defer ui.context_destroy(&ctx)
    problems:=new(core.Problems,context.temp_allocator)
    s:=Surface{ctx=&ctx}
    for deep in ([]bool{true,false}) {
        ui.frame_begin(&ctx,{size={100,100}})
        if deep {
            for i in 0..=ui.ID_STACK_DEPTH {ui.id_push(&ctx,ui.id(&ctx,"scope",i+1))}
            for _ in 0..=ui.ID_STACK_DEPTH {ui.id_pop(&ctx)}
        }
        ui.frame_end(&ctx)
        overflow_report(&s,problems)
    }
    problem:=core.problem_find(problems,core.NONE,"gui.overflow")
    testing.expect(t,problem!=nil && problem.count==1)
}

@(private)
@(test_world)
Two_Way_Test_World :: struct {
    using world:Test_World,
    settings:Two_Way_Settings,
}
@(private) @(storage,life="machine")
Two_Way_Settings :: struct {
    muted:bool,
    volume:f32,
    name:[16]u8 `mirai:"text"`,
    flags:[2]bool,
}

@(test)
storage_two_way_controls_commit_and_refresh_siblings :: proc(t:^testing.T) {
    w:Two_Way_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    w.settings.volume=0.25
    copy(w.settings.name[:],"Ada")

    gui:Gui
    gui.allocator=context.allocator
    defer gui_free(&gui)
    b:=Bind{gui=&gui,world=core.world_read(test_world_ref(&w)),write=test_world_ref(&w)}
    h:=bind_host(&b)

    tree:ui.Widget_Tree
    testing.expect(t,ui.tree_init(&tree))
    defer ui.tree_destroy(&tree)
    style,_:=ui.tree_style(&tree,{text={size=12,color=ui.WHITE},fill=ui.WHITE})
    root:=ui.tree_node(&tree,-1,{kind=.Box,name="root",layout={direction=.Column}})
    n_check:=ui.tree_node(&tree,root,{kind=.Checkbox,name="mute",style=style,bind_value="Two_Way_Settings.muted",layout={width=ui.fixed(20),height=ui.fixed(20)}})
    n_slider:=ui.tree_node(&tree,root,{kind=.Slider,name="vol",style=style,bind_value="Two_Way_Settings.volume",layout={width=ui.fixed(100),height=ui.fixed(20)}})
    n_field:=ui.tree_node(&tree,root,{kind=.Field,name="nick",style=style,bind_value="Two_Way_Settings.name",layout={width=ui.fixed(100),height=ui.fixed(20)}})
    n_list:=ui.tree_node(&tree,root,{kind=.List,name="flags",bind_items="Two_Way_Settings.flags",layout={direction=.Row}})
    n_item:=ui.tree_node(&tree,n_list,{kind=.Checkbox,name="flag",style=style,bind_value=".",layout={width=ui.fixed(20),height=ui.fixed(20)}})
    ui.tree_node(&tree,root,{kind=.Text,name="echo",style=style,text="{Two_Way_Settings.volume:0.00} {Two_Way_Settings.name}"})

    inst:ui.Tree_Instance
    if !testing.expect(t,ui.tree_instance_init(&inst,&tree,&h)) {return}
    defer ui.tree_instance_destroy(&inst)

    ctx:ui.Context
    testing.expect(t,ui.context_init(&ctx,{no_font=true}))
    defer ui.context_destroy(&ctx)

    // Initial refresh + build populates sibling echo text.
    ui.tree_values_refresh(&inst,&h,0)
    ui.frame_begin(&ctx,{size={320,240}})
    ui.tree_build(&ctx,&tree,&inst,{})
    ui.frame_end(&ctx)

    // Simulate two-way commits from Checkbox, Slider, Field (bind_value), and fixed-array List Checkbox.
    revs:=w.storage_revisions
    ev_check:=ui.Tree_Event{kind=.Changed,node=i32(n_check),item=-1,value=1}
    ev_slider:=ui.Tree_Event{kind=.Changed,node=i32(n_slider),item=-1,value=0.75}
    ev_field:=ui.Tree_Event{kind=.Changed,node=i32(n_field),item=-1}
    _=base.text_set(ev_field.text[:],"Grace")
    ev_item:=ui.Tree_Event{kind=.Changed,node=i32(n_item),item=1,value=1}

    testing.expect(t,ui.tree_commit_event(&inst,&ev_check,&h),"Checkbox commits to storage")
    testing.expect(t,ui.tree_commit_event(&inst,&ev_slider,&h),"Slider commits to storage")
    testing.expect(t,ui.tree_commit_event(&inst,&ev_field,&h),"Field bind_value commits to storage")
    testing.expect(t,ui.tree_commit_event(&inst,&ev_item,&h),"Checkbox inside fixed-array List commits to storage")

    testing.expect(t,w.settings.muted,"muted updated in storage")
    testing.expect_value(t,w.settings.volume,f32(0.75))
    testing.expect_value(t,base.text_get(w.settings.name[:]),"Grace")
    testing.expect(t,!w.settings.flags[0] && w.settings.flags[1],"flags[1] updated in storage")
    testing.expect(t,w.storage_revisions!=revs,"storage revisions bumped")

    // Refresh + build updates the sibling text text immediately.
    ui.tree_values_refresh(&inst,&h,0)
    ui.frame_begin(&ctx,{size={320,240}})
    ui.tree_build(&ctx,&tree,&inst,{})
    ui.frame_end(&ctx)
    found_echo:=false
    for &p in ctx.paints[:ctx.paint_count] {
        if p.text=="0.75 Grace" {found_echo=true}
    }
    testing.expect(t,found_echo,"sibling text text refreshed after two-way commit")
}

@(test)
an_idle_screen_follows_its_player_fonts_assets_and_language :: proc(t:^testing.T) {
    gui:Gui
    app:host.App
    assets:host.Assets
    app.assets=&assets
    app.texts.loaded=true
    input:=ui.Input{size={1280,720}}
    before:=surface_key(&gui,&app,0,input,.Keyboard)
    testing.expect_value(t,surface_key(&gui,&app,0,input,.Keyboard),before)
    for i in 0..<6 {
        switch i {
        case 0: gui.surfaces[0].rect.x=5
        case 1: input.safe.y=10
        case 2: app.ui_font.revision+=1
        case 3: assets.revision+=1
        case 4: gui.preferences.language[0]='a'
        case 5: app.texts.set.generation+=1
        }
        after:=surface_key(&gui,&app,0,input,.Keyboard)
        testing.expect(t,before!=after)
        before=after
    }
}

@(test)
ui_hosts_resolve_typed_record_rows_and_the_selected_translation :: proc(t:^testing.T) {
    Item :: struct {title:core.Text,icon:base.Asset_Id}
    info:=core.World_Info{records=[]core.Record_Info{{name="Item",type=Item,ref=core.Record(Item),info=type_info_of(Item)}}}
    assets:host.Assets
    app:=host.App{assets=&assets,info=&info,allocator=context.allocator}
    rows:=[1]Item{{icon={3,4}}}
    row:=core.Record(Item){table={1,2},row=7}
    app.records.scanned=true
    app.records.files.allocator=context.allocator
    app.records.sets=[]host.Record_Load{{loaded=true,set={generation=3,size=size_of(Item),
        rows=[]core.Record_Row{{table=row.table,row=row.row}},index=[]u32{0},values=mem.slice_to_bytes(rows[:])}}}
    slots:[8]base.Text_Slot
    for lang,i in ([2]string{"en","es"}) {
        key,code:=base.name_hash("tea"),base.name_hash(lang)
        at:=base.text_slot(code,key)&7
        for slots[at].key!=0 {at=(at+1)&7}
        slots[at]={code,key,u32(3*i),3}
    }
    app.texts.loaded=true
    app.texts.set={slots=slots[:],text=transmute([]u8)string("TeaTé"),generation=4}
    gui:=Gui{allocator=context.allocator}
    defer gui_free(&gui)
    b:=Bind{gui=&gui,app=&app,world={info=&info}}
    h:=bind_host(&b)
    testing.expect(t,h.record_type(h.user,core.Record(Item))==type_info_of(Item))
    testing.expect(t,h.record_type(h.user,core.Record(int))==nil)
    data,stamp:=h.record(h.user,core.Record(Item),&row)
    testing.expect(t,data==&rows[0] && stamp==3)
    row.row=0
    none,_:=h.record(h.user,core.Record(Item),&row)
    testing.expect(t,none==nil)
    previous:u64
    for lang,i in ([3]string{"en","es","es"}) {
        ui.tree_text_set(gui.preferences.language[:],lang)
        if i==2 {app.texts.set.generation+=1}
        h=bind_host(&b)
        word,generation:=h.localize(h.localize_user,"tea")
        testing.expect_value(t,word,"Tea" if i==0 else "Té")
        testing.expect(t,generation!=previous)
        previous=generation
    }
}

@(private)
Edit_Mode :: enum u8 {Off,Fast=7}
@(private)
Edit_Row :: struct {
    target,other:core.Entity,
    gain:f32 `mirai:"min=1,max=5"`,
    mode:Edit_Mode,
    level:i8,
    count:u8,
    locked:bool `mirai:"readonly"`,
    limits:[2]u8 `mirai:"readonly"`,
    slots:[3]i32,
    hand:i32,
    title:[12]u8 `mirai:"text"`,
}
@(private) @(test_world)
Edit_World :: struct {
    using world:Test_World,
    rows:core.Table(Edit_Row),
    remotes:core.Table(core.Remote),
}

@(test)
component_edits_use_the_bound_row_and_respect_permissions_and_ranges :: proc(t:^testing.T) {
    w:Edit_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    local,remote:=core.create(&w.entities),core.create(&w.entities)
    for e in ([2]core.Entity{local,remote}) {
        core.add(&w.rows,e,Edit_Row{target=local,other=remote,gain=3,slots={1,2,3},hand=4})
    }
    core.add(&w.remotes,remote,core.Remote{})
    test_world_settle(&w)
    gui:=Gui{allocator=context.allocator}
    defer gui_free(&gui)
    world:=test_world_ref(&w)
    bind:=Bind{gui=&gui,world=core.world_read(world),write=world}
    h:=bind_host(&bind)
    tree:ui.Widget_Tree
    if !testing.expect(t,ui.tree_init(&tree)) {return}
    defer ui.tree_destroy(&tree)
    rows:=ui.tree_node(&tree,-1,{kind=.List,bind_items="Edit_Row"})
    cell:=ui.tree_node(&tree,rows,{kind=.Number,bind_value="gain"})
    frozen:=ui.tree_node(&tree,rows,{kind=.Checkbox,bind_value="locked"})
    through:=ui.tree_node(&tree,rows,{kind=.Number,bind_value="target.Edit_Row.gain"})
    hop:=ui.tree_node(&tree,-1,{kind=.Number,bind_value="Edit_Row.target.Edit_Row.gain"})
    denied:=ui.tree_node(&tree,-1,{kind=.Number,bind_value="Edit_Row.other.Edit_Row.gain"})
    gain:=ui.tree_node(&tree,-1,{kind=.Slider,bind_value="Edit_Row.gain",range={0,10,1}})
    mode:=ui.tree_node(&tree,-1,{kind=.Dropdown,bind_value="Edit_Row.mode"})
    level:=ui.tree_node(&tree,-1,{kind=.Number,bind_value="Edit_Row.level"})
    count:=ui.tree_node(&tree,-1,{kind=.Number,bind_value="Edit_Row.count"})
    locked:=ui.tree_node(&tree,-1,{kind=.Checkbox,bind_value="Edit_Row.locked"})
    limits:=ui.tree_node(&tree,-1,{kind=.List,bind_items="Edit_Row.limits"})
    limit:=ui.tree_node(&tree,limits,{kind=.Number,bind_value="."})
    title:=ui.tree_node(&tree,-1,{kind=.Field,bind_value="Edit_Row.title"})
    slots:=ui.tree_node(&tree,-1,{kind=.List,bind_items="Edit_Row.slots"})
    slot:=ui.tree_node(&tree,slots,{kind=.Box,name="slot",flags={.Draggable,.Drop},drop_mode=.Reorder})
    hand:=ui.tree_node(&tree,-1,{kind=.Box,bind_value="Edit_Row.hand",flags={.Drop},drop_mode=.Swap})
    wrong:=ui.tree_node(&tree,-1,{kind=.Box,bind_value="Edit_Row.gain",flags={.Drop},drop_mode=.Swap})
    inst:ui.Tree_Instance
    if !testing.expectf(t,ui.tree_instance_init(&inst,&tree,&h),"%s",base.text_get(inst.failure.reason[:])) {return}
    defer ui.tree_instance_destroy(&inst)
    ui.tree_values_refresh(&inst,&h,local)
    before:=w.rows.version
    for c in ([]struct{node:i32,value:f64,ok:bool,want:f64}{
        {gain,-2,true,1},{gain,10,true,5},{gain,math.inf_f64(1),false,0},
        {mode,7,true,7},{mode,1,false,0},{level,-128,true,-128},{level,128,false,0},
        {count,256,false,0},{count,-1,false,0},{count,1.5,false,0},{count,255,true,255},
        {locked,1,false,0},{limit,6,false,0},{title,0,true,0},
    }) {
        e:=ui.Tree_Event{node=c.node,kind=.Changed,value=c.value,item=1}
        if c.node==title {base.text_set(e.text[:],"Ada")}
        ok:=ui.tree_commit_event(&inst,&e,&h)
        testing.expectf(t,ok==c.ok && (!ok || e.value==c.want),"node %d: %v",c.node,c.value)
        if c.node==gain && c.value==10 {testing.expect_value(t,e.previous,f64(1))}
    }
    row,_:=core.get(&w.rows,local)
    testing.expect(t,w.rows.version!=before && row.gain==5 && row.mode==.Fast && row.level== -128)
    testing.expect(t,row.count==255 && !row.locked && row.limits=={} && base.text_get(row.title[:])=="Ada")
    for c in ([]struct{node:i32,mode:ui.Drop_Mode,a,b:i32,ok:bool,want:[3]i32}{
        {slot,.Reorder,0,2,true,{2,3,1}},{slot,.Reorder,2,0,true,{1,2,3}},
        {slot,.Reorder,-1,2,false,{1,2,3}},{slot,.Reorder,0,3,false,{1,2,3}},
        {wrong,.Swap,0,-1,false,{1,2,3}},{hand,.Swap,1,-1,true,{1,4,3}},
    }) {
        e:=ui.Tree_Event{kind=.Dropped,node=c.node,from_node=slot,from=base.name_hash("slot"),
            drop_mode=c.mode,from_item=c.a,item=c.b}
        testing.expect_value(t,ui.tree_commit_drop(&inst,&inst,e,&h),c.ok)
        row,_=core.get(&w.rows,local)
        testing.expect_value(t,row.slots,c.want)
    }
    testing.expect_value(t,row.hand,i32(2))
    for c in ([]struct{node,item:i32,value,want:f64,ok:bool}{
        {cell,0,-2,1,true},{cell,1,3,1,false},{cell,-1,4,1,false},{cell,2,4,1,false},
        {frozen,0,1,1,false},{through,1,3,3,true},{hop,-1,7,5,true},{denied,-1,2,5,false},
    }) {
        event:=ui.Tree_Event{kind=.Changed,node=c.node,item=c.item,value=c.value}
        ok:=ui.tree_commit_event(&inst,&event,&h)
        row,_=core.get(&w.rows,local)
        testing.expectf(t,ok==c.ok && row.gain==f32(c.want) && !row.locked,
            "node %d row %d: ok=%v gain=%v",c.node,c.item,ok,row.gain)
    }
    ui.tree_values_refresh(&inst,&h,remote)
    testing.expect(t,!ui.tree_commit_event(&inst,&ui.Tree_Event{node=gain,kind=.Changed,value=4},&h))
    testing.expect(t,!ui.tree_commit_drop(&inst,&inst,{kind=.Dropped,node=hand,drop_mode=.Swap,
        from_node=slot,from=base.name_hash("slot"),from_item=0},&h))
    row,_=core.get(&w.rows,remote)
    testing.expect(t,row.gain==3 && row.hand==4 && row.slots=={1,2,3})
}

@(test)
a_surface_reports_overflow_and_rebuilds_only_when_it_can_grow :: proc(t:^testing.T) {
    for limited in ([]bool{true,false}) {
        ctx:ui.Context
        desc:=ui.Context_Desc{no_font=true,max_commands=1}
        if limited {desc.max_text=ui.CONTEXT_LIMIT.max_text}
        if !testing.expect(t,ui.context_init(&ctx,desc)) {return}
        defer ui.context_destroy(&ctx)
        problems:=new(core.Problems,context.temp_allocator)
        s:=Surface{ctx=&ctx,draws=make([]gpu.Ui_Draw,1),offscreen_draws=make([]gpu.Ui_Draw,1)}
        defer delete(s.draws)
        defer delete(s.offscreen_draws)
        for pass in 0..<2 {
            surface_grow(&s,problems)
            s.animating=false
            ui.frame_begin(&ctx,{size={100,100}})
            if limited {
                ui.text_reserve(&ctx,ui.CONTEXT_LIMIT.max_text+1)
            } else {
                for i in 1..=2 {
                    ui.scissor_push(&ctx,{0,0,100,f32(20*i)})
                    ui.draw_rect(&ctx,{1,1,10,10},{255,255,255,255})
                    ui.scissor_pop(&ctx)
                }
            }
            frame:=ui.frame_end(&ctx)
            overflow_report(&s,problems)
            testing.expect_value(t,frame.overflow,limited || pass==0)
            testing.expect_value(t,s.animating,!limited && pass==0)
            if !limited && pass==1 {
                out:=host.ui_frame_split(frame,s.draws,nil,nil,s.offscreen_draws)
                testing.expect(t,out.draw_count==2 && out.dropped==0 && len(s.offscreen_draws)==2)
            }
        }
        problem:=core.problem_find(problems,core.NONE,"gui.overflow")
        if !testing.expect(t,problem!=nil) {return}
        testing.expect_value(t,problem.count,u64(2 if limited else 1))
        message:=core.problem_text(problem)
        testing.expectf(t,strings.contains(message,"Text" if limited else "Commands") &&
                         strings.contains(message,"Reduce"),"actionable overflow: %s",message)
    }
}

@(test)
semantic_sources_refresh_expressions_without_permitting_writes :: proc(t:^testing.T) {
    Provider :: struct {provider:host.UI_Bind_Provider}
    info:=core.World_Info{storages=[]core.Storage_Info{{
        place=.Shared,info=type_info_of(Provider),
        default=proc(dst:rawptr) {
            (^Provider)(dst).provider={namespace="stats",
                resolve=proc(_:^core.World_Info,path:string) -> (host.UI_Bind,bool) {
                    return {read=proc(w:core.World_Read,e:core.Entity,key:int,set:^core.Record_Set) -> (host.UI_Bind_Value,bool) {
                        return {number=(^f32)(w.data)^},e==7
                    }},path=="health"
                },
            }
        },
    }}}
    health:=f32(75)
    gui:=Gui{allocator=context.allocator}
    defer gui_free(&gui)
    world:=core.world_ref(&health,&info)
    b:=Bind{gui=&gui,world=core.world_read(world),write=world}
    h:=bind_host(&b)
    tree:ui.Widget_Tree
    if !testing.expect(t,ui.tree_init(&tree)) {return}
    defer ui.tree_destroy(&tree)
    ui.tree_node(&tree,-1,{kind=.Text,name="hp",text="{@stats.health / 5:0}",bind_visible="@stats.health > 0"})
    inst:ui.Tree_Instance
    if !testing.expect(t,ui.tree_instance_init(&inst,&tree,&h)) {return}
    defer ui.tree_instance_destroy(&inst)
    for c in ([]struct{value:f32,changed:bool,text:string}{{75,true,"15"},{75,false,"15"},{0,true,"0"}}) {
        health=c.value
        changed,missing:=ui.tree_values_refresh(&inst,&h,7)
        testing.expect(t,missing==0 && changed==c.changed)
        detail:=ui.tree_inspect(&tree,&inst,0,{400,300},"","")
        testing.expect(t,len(detail.bindings)==2 && detail.bindings[1].value==c.text)
    }
    name:=base.name_hash("@stats.health")
    testing.expect(t,h.edit(h.user,name,7)==nil)
    _,missing:=ui.tree_values_refresh(&inst,&h,8)
    testing.expect_value(t,missing,name)
    testing.expect_value(t,len(gui.sources),1)
}

@(test)
prompt_names_resolve_glyphs_and_hold_seconds_from_the_same_action :: proc(t:^testing.T) {
    info:=core.World_Info{names={{type=inp.Action,value=1,name="use"},
        {type=inp.Action,value=2,name="look"}}}
    app:=new(host.App)
    defer free(app)
    app.info=&info
    gui:Gui
    m:inp.Input_Map
    inp.input_map_action(&m,1,.Button)
    inp.input_map_bind(&m,1,inp.binding_key(.E))
    inp.input_map_bind(&m,1,inp.binding_gamepad_button(.West))
    inp.input_map_action(&m,2,.Axis2)
    inp.input_map_bind(&m,2,inp.binding_mouse_delta())
    actions:=inp.Actions{count=3}
    actions.states[1]={down=true,held=0.375}
    src:=Source{gui=&gui,app=app,bindings=&m,actions=&actions,gamepad=-1}
    for c in ([]struct{name:string,family:ui.Prompt_Family,glyph:ui.Prompt_Input,n:int,held:f32}{
        {"use",.Keyboard,.Key,1,0.375},{"use",.Nintendo,.West,1,0.375},
        {"look",.Keyboard,.Mouse_Move,1,0},{"unknown",.Xbox,.Key,0,0},{"",.Keyboard,.Key,0,0},
    }) {
        out:[ui.PROMPT_CAPACITY]ui.Prompt
        hash:=base.name_hash(c.name)
        n:=source_prompts(&src,hash,c.family,out[:])
        testing.expect_value(t,n,c.n)
        if n>0 {testing.expect_value(t,out[0].input,c.glyph)}
        _,_,held:=source_action(&src,hash)
        testing.expect_value(t,held,c.held)
    }
}

@(test)
captured_pointer_clicks_a_world_button_once :: proc(t:^testing.T) {
    app:=new(host.App)
    defer free(app)
    p,err:=platform.create({headless=true})
    if !testing.expect_value(t,err,platform.Error.None) {return}
    defer platform.destroy(p)
    app.platform=p
    app.density=1
    gui:=new(Gui)
    defer free(gui)
    s:=&gui.surfaces[0]
    gui.views[0]={camera={forward={0,0,-1},up={0,1,0},fov_y=60},rect={100,0,600,400}}
    tree:ui.Widget_Tree
    testing.expect(t,ui.tree_init(&tree))
    defer ui.tree_destroy(&tree)
    ui.tree_node(&tree,-1,{kind=.Button,name="reset",layout={width=ui.GROW,height=ui.GROW}})
    inst:ui.Tree_Instance
    testing.expect(t,ui.tree_instance_init(&inst,&tree,nil))
    defer ui.tree_instance_destroy(&inst)
    for c in ([]struct{relative,scripted,keyboard:bool,clicks:int}{
        {true,false,true,1},{false,true,true,1},{false,false,true,0},{true,false,false,0},
    }) {
        platform.window_set_relative_mouse(p,c.relative)
        testing.expect_value(t,platform.window_relative_mouse(p),c.relative)
        ctx:ui.Context
        testing.expect(t,ui.context_init(&ctx,{no_font=true}))
        defer ui.context_destroy(&ctx)
        ctx.release_activates=true
        clicks:=0
        for i in 0..<5 {
            app.ui_input={size={800,400},pointer={3,4},pointer_absent=!c.relative,
                          center_aim=c.scripted}
            if i==1 {app.ui_input.pressed={.Left}}
            if i==1 || i==2 {app.ui_input.down={.Left}}
            if i==3 {app.ui_input.released={.Left}}
            input:=surface_input(&s.repeat,app,{},1,nil,gui.views[0].rect,c.keyboard,-1)
            surface_aim(gui,app,s,0,&input,c.keyboard)
            if c.clicks==1 {
                testing.expect(t,input.pointer_absent && input.ray.valid &&
                    linalg.length(input.ray.direction-[3]f32{0,0,-1})<1e-5)
            }
            ui.frame_begin(&ctx,input)
            events:[8]ui.Tree_Event
            if ui.world_panel_begin(&ctx,1,{position={0,0,-2},pivot=.Center,size={100,50}}) {
                result:=ui.tree_build(&ctx,&tree,&inst,{passive=true,events=events[:]})
                for e in events[:result.count] {if e.kind==.Clicked {clicks+=1}}
                ui.world_panel_end(&ctx)
            }
            ui.frame_end(&ctx)
        }
        testing.expect_value(t,clicks,c.clicks)
    }
}

@(test)
animation_replay_keeps_new_items_and_distinct_ticks_before_a_frame :: proc(t:^testing.T) {
    requests:UI_Requests
    defer delete(requests.items)
    e:=core.entity_make(1,1)
    for tick in ([2]u64{4,5}) {
        play_animation(&requests,e,"badge","hit")
        if tick==4 {play_animation(&requests,e,"badge","hit")}
        gui_playback_filter(&requests,{tick=tick,playing=true})
    }
    testing.expect_value(t,len(requests.items),3)
    for _ in 0..<2 {
        play_animation(&requests,e,"badge","hit")
        play_animation(&requests,e,"badge","hit")
        play_animation(&requests,e,"badge","hit",2)
        gui_playback_filter(&requests,{tick=4,playing=true,resimulating=true})
        testing.expect_value(t,len(requests.items),4)
    }
    focus(&requests,e,"badge")
    gui_playback_filter(&requests,{tick=5,playing=true,resimulating=true})
    if !testing.expect_value(t,len(requests.items),5) {return}
    for item in requests.items[:3] {testing.expect(t,item.kind==.Play && item.item== -1)}
    testing.expect(t,requests.items[3].item==2 && requests.items[4].kind==.Focus)
}
