package input

import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:project"
import "mirai:std/serial"

@(private="file") MOVE :: Action(0)
@(private="file") JUMP :: Action(2)
@(private="file") CONFIRM :: Action(16)
@(private="file") SAVE :: Action(17)
@(private="file") MAP_AXIS :: Action(18)
@(private="file") MENU :: Input_Context(1)
@(private="file") MAP :: Input_Context(2)

// Jump on Space and on South of the first gamepad, move on WASD; the menu
// confirms on Space and on South of every gamepad.
@(private="file")
menu_bindings :: proc() -> (m:Input_Map) {
    input_map_action(&m,MOVE,.Axis2)
    input_map_bind(&m,MOVE,binding_keys(.A,.D,.S,.W))
    input_map_action(&m,JUMP,.Button)
    input_map_bind(&m,JUMP,binding_key(.Space))
    input_map_bind(&m,JUMP,binding_gamepad_button(.South,1))
    input_map_action(&m,CONFIRM,.Button)
    input_map_bind(&m,CONFIRM,binding_key(.Space))
    input_map_bind(&m,CONFIRM,binding_gamepad_button(.South))
    m.actions[CONFIRM].input_context=MENU
    input_map_compile(&m)
    return
}

@(test)
a_context_takes_shared_controls_and_only_a_modal_one_hides_other_actions :: proc(t:^testing.T) {
    PAUSE :: Action(18)
    m:=menu_bindings()
    input_map_action(&m,PAUSE,.Button)
    input_map_bind(&m,PAUSE,binding_key(.Escape))
    m.actions[PAUSE].input_context=CONTEXT_ALWAYS
    input_map_compile(&m)
    device:=core.Input{keys_down={.Space,.W,.Escape},keys_pressed={.Space,.W,.Escape}}
    device.gamepads[0]={connected=true,down={.South},pressed={.South}}
    menu:=Context_Stack{layers={0=MENU},count=1}
    modal:=menu
    modal.modal=1
    for stack in ([3]^Context_Stack{nil,&menu,&modal}) {
        actions:Actions
        actions_update(&actions,&m,&device,1.0/60,stack)
        testing.expect_value(t,action(&actions,JUMP).pressed,stack==nil)
        testing.expect_value(t,action(&actions,CONFIRM).pressed,stack!=nil)
        testing.expect_value(t,action(&actions,MOVE).vector.y,stack==&modal?f32(0):f32(1))
        testing.expect(t,action(&actions,PAUSE).pressed)
    }
    input_map_bind(&m,CONFIRM,binding_key(.Escape))
    input_map_compile(&m)
    device={keys_down={.Escape},keys_pressed={.Escape}}
    actions:Actions
    actions_update(&actions,&m,&device,1.0/60,&modal)
    testing.expect(t,action(&actions,CONFIRM).pressed && !action(&actions,PAUSE).down)
}

@(test)
a_non_modal_chord_keeps_consumed_keys_until_release :: proc(t:^testing.T) {
    m:=menu_bindings()
    input_map_bind(&m,JUMP,binding_key(.S))
    input_map_action(&m,SAVE,.Button)
    input_map_bind(&m,SAVE,binding_chord(binding_key(.S),.Left_Control))
    m.actions[SAVE].input_context=MENU
    input_map_compile(&m)
    menu:=Context_Stack{layers={0=MENU},count=1}
    actions:Actions
    for key in ([4]core.Key{.W,.A,.D,.S}) {
        device:=core.Input{keys_down={key}}
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,MOVE).down)
        testing.expect_value(t,action(&actions,JUMP).pressed,key==.S)
        testing.expect(t,!action(&actions,SAVE).down)
    }
    for stack in ([2]^Context_Stack{&menu,nil}) {
        device:=core.Input{keys_down={.Left_Control,.S}}
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,SAVE).pressed && action(&actions,JUMP).released)
        testing.expect(t,!action(&actions,MOVE).down)
        device={keys_down={.S},keys_released={.Left_Control}}
        actions_update(&actions,&m,&device,1.0/60,stack)
        testing.expect(t,action(&actions,SAVE).released)
        for a in ([2]Action{JUMP,MOVE}) {
            testing.expect(t,!action(&actions,a).pressed && !action(&actions,a).down)
        }
        device={keys_down={.W},keys_released={.S}}
        actions_update(&actions,&m,&device,1.0/60,stack)
        testing.expect(t,action(&actions,MOVE).down)
        device={keys_down={.S},keys_pressed={.S}}
        actions_update(&actions,&m,&device,1.0/60,stack)
        testing.expect(t,action(&actions,JUMP).pressed && action(&actions,MOVE).vector.y<0)
    }
}

@(test)
only_matching_chords_on_shared_inputs_clash_between_contexts :: proc(t:^testing.T) {
    s,w:=binding_key(.S),binding_key(.W)
    ctrl_s:=binding_chord(s,.Left_Control)
    Case :: struct {lower,upper:Input_Binding,clash:bool}
    for c in ([]Case{
        {ctrl_s,ctrl_s,true},
        {binding_chord(s,.Left_Shift,.Left_Control),
            binding_chord(s,.Left_Control,.Left_Shift),true},
        {ctrl_s,binding_chord(w,.Left_Control),false},
        {ctrl_s,binding_chord(s,.Left_Shift),false},
    }) {
        m:Input_Map
        input_map_action(&m,JUMP,.Button)
        input_map_bind(&m,JUMP,c.lower)
        input_map_action(&m,SAVE,.Button)
        input_map_bind(&m,SAVE,c.upper)
        m.actions[SAVE].input_context=MENU
        input_map_compile(&m)
        menu:=Context_Stack{layers={0=MENU},count=1}
        device:=core.Input{keys_down={.Left_Control,.Left_Shift,.S,.W}}
        actions:Actions
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,SAVE).pressed)
        testing.expect_value(t,action(&actions,JUMP).pressed,!c.clash)
    }
}

@(test)
pass_through_actions_leave_shared_controls_available :: proc(t:^testing.T) {
    m:=menu_bindings()
    m.actions[CONFIRM].pass_through=true
    input_map_action(&m,SAVE,.Button)
    input_map_bind(&m,SAVE,binding_chord(binding_key(.S),.Left_Control))
    m.actions[SAVE].input_context=MENU
    m.actions[SAVE].pass_through=true
    menu:=Context_Stack{layers={0=MENU},count=1}
    for mixed in ([2]bool{false,true}) {
        if mixed {input_map_bind(&m,JUMP,binding_chord(binding_key(.S),.Left_Shift))}
        input_map_compile(&m)
        device:=core.Input{keys_down={.Space,.S}}
        actions:Actions
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,CONFIRM).pressed && action(&actions,JUMP).pressed)
        testing.expect(t,action(&actions,MOVE).down && !action(&actions,SAVE).down)
        device.keys_down={.Left_Control,.S}
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,SAVE).pressed && action(&actions,MOVE).down)
        device={keys_down={.S},keys_released={.Left_Control}}
        actions_update(&actions,&m,&device,1.0/60,&menu)
        testing.expect(t,action(&actions,SAVE).released && action(&actions,MOVE).down)
        if mixed {
            device={keys_down={.Left_Shift,.Left_Control,.S}}
            actions_update(&actions,&m,&device,1.0/60,&menu)
            testing.expect(t,action(&actions,JUMP).pressed && action(&actions,SAVE).pressed)
            testing.expect(t,!action(&actions,MOVE).down)
            device={keys_down={.Left_Control,.S},keys_released={.Left_Shift}}
            actions_update(&actions,&m,&device,1.0/60,&menu)
            testing.expect(t,action(&actions,SAVE).down && !action(&actions,MOVE).down)
            device={keys_down={.S},keys_released={.S,.Left_Control},keys_pressed={.S}}
            actions_update(&actions,&m,&device,1.0/60,&menu)
            testing.expect(t,action(&actions,MOVE).pressed)
        }
    }
}

// Owners put seats in contexts and take them out; the one entered last is on
// top. What cannot be entered is a problem that says why.
@(test)
seats_enter_and_leave_contexts_by_owner :: proc(t:^testing.T) {
    w:Test_Seats
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    first,second,inventory,map_screen:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,first,Seat{})
    core.add(&w.seats,second,Seat{slot=1})
    test_world_settle(&w)
    state:Input_Contexts
    problems:core.Problems
    stack :: proc(states:^Seat_States,e:core.Entity) -> Context_Stack {return seat_runtime_edit(states,e).contexts}

    input_context_enter(&w.context_requests,inventory,core.NONE,MENU)
    input_context_enter(&w.context_requests,map_screen,second,MAP,modal=true)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,&w.context_requests,&problems)
    testing.expect(t,stack(&w.runtime,first)==Context_Stack{layers={0=MENU},count=1},"none puts every local seat in it")
    testing.expect(t,stack(&w.runtime,second)==Context_Stack{layers={0=MENU,1=MAP},count=2,modal=0b10},"the one entered last is on top")
    testing.expect(t,in_context(&state,inventory) && in_context(&state,map_screen))

    // Asked again with the same context, it keeps its place.
    input_context_enter(&w.context_requests,inventory,core.NONE,MENU)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,&w.context_requests,&problems)
    testing.expect(t,stack(&w.runtime,second).layers[1]==MAP)

    // Changing only priority can move the newest entry below an older one.
    input_context_enter(&w.context_requests,map_screen,second,MAP,modal=true,priority=-1)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,
        &w.context_requests,&problems)
    testing.expect_value(t,stack(&w.runtime,second),
        Context_Stack{layers={0=MAP,1=MENU},count=2,modal=1})

    input_context_leave(&w.context_requests,inventory)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,&w.context_requests,&problems)
    testing.expect(t,stack(&w.runtime,first).count==0 && stack(&w.runtime,second)==Context_Stack{layers={0=MAP},count=1,modal=1})

    // An owner that goes takes its seats out.
    core.destroy(&w.entities,map_screen)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,&w.context_requests,&problems)
    testing.expect(t,stack(&w.runtime,second).count==0 && !in_context(&state,map_screen))
    testing.expect_value(t,problems.count,0)

    for c in ([]struct{seat:core.Entity,ctx:Input_Context,code:string}{
        {core.NONE,CONTEXT_BASE,"input.context_base"},
        {core.NONE,Input_Context(CONTEXT_CAPACITY),"input.context_value"},
        {map_screen,MENU,"input.context_seat"},
    }) {
        input_context_enter(&w.context_requests,inventory,c.seat,c.ctx)
        input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.runtime,&state,
            &w.context_requests,&problems)
        testing.expectf(t,core.problem_find(&problems,inventory,c.code)!=nil,
            "%s is a problem",c.code)
    }
    testing.expect(t,!in_context(&state,inventory))
}

@(test)
pending_contexts_keep_one_slot_per_owner_even_when_full :: proc(t:^testing.T) {
    r:Context_Requests
    defer delete(r.items)
    owner,seat:=core.entity_make(1,1),core.entity_make(2,1)
    for _ in 0..<300 {input_context_enter(&r,owner,core.NONE,MENU)}
    testing.expect_value(t,len(r.items),1)
    for i in 1..<cap(r.items) {input_context_enter(&r,core.entity_make(i+1,1),seat,MAP)}
    input_context_leave(&r,owner)
    testing.expect_value(t,r.items[len(r.items)-1],Context_Request{owner=owner,leave=true})
    input_context_enter(&r,owner,seat,MAP,modal=true,ignore_held_until_release=true,priority=3)
    testing.expect_value(t,r.items[len(r.items)-1],Context_Request{owner=owner,seat=seat,input_context=MAP,
        modal=true,ignore_held_until_release=true,priority=3})
    testing.expect_value(t,r.items[0].owner,seat)
    testing.expect_value(t,r.changes,u64(301+cap(r.items)))
    testing.expect_value(t,r.dropped,0)
}

// Input_Settings puts an action in a context and gives a binding a chord,
// and its text names them.
@(test)
input_settings_name_contexts_and_chords :: proc(t:^testing.T) {
    names:=[]core.Name_Info{
        {type=Action,value=2,name="jump",file="game/game.odin",line=1},
        {type=Action,value=17,name="save",file="game/game.odin",line=2},
        {type=Input_Context,value=1,name="menu",file="game/game.odin",line=3},
    }
    info,made:=test_info(t,Test_Seats)
    if !made {return}
    defer test_info_destroy(&info)
    info.names=names
    settings:Input_Settings
    input_settings_put(&settings,"jump",action_default(.Button,binding_key(.S)))
    input_settings_put(&settings,"save",action_default_in(MENU,.Button,binding_chord(binding_key(.S),code_key(.Left_Control))))
    problems:core.Problems
    m:Input_Map
    input_map_make(&m,&info,&settings,&problems)
    testing.expect_value(t,problems.count,0)
    testing.expect(t,m.actions[SAVE].input_context==MENU && m.actions[JUMP].input_context==CONTEXT_BASE)

    menu:=Context_Stack{layers={0=MENU},count=1}
    actions:Actions
    device:=core.Input{keys_down={.Left_Control,.S},keys_pressed={.Left_Control,.S}}
    actions_update(&actions,&m,&device,1.0/60)
    testing.expect(t,action(&actions,JUMP).pressed && !action(&actions,SAVE).down,
        "the disabled chord cannot consume the base binding")
    actions_update(&actions,&m,&device,1.0/60,&menu)
    testing.expect(t,action(&actions,SAVE).pressed && !action(&actions,JUMP).down,"the menu takes S, and Ctrl+S saves")

    input_settings_find(&settings,"save").driven.pass_through=true
    input_map_make(&m,&info,&settings,&problems)
    actions_update(&actions,&m,&device,1.0/60,&menu)
    testing.expect(t,action(&actions,SAVE).down && action(&actions,JUMP).pressed)

    named:=make(map[typeid]serial.Named,context.temp_allocator)
    named[Input_Context]={choices={{"base",0},{"menu",1}}}
    list:=[]project.Setting{{name="Input_Settings",info=type_info_of(Input_Settings),value=&settings,named=named}}
    text:=project.settings_text(list,allocator=context.temp_allocator)
    for want in ([]string{`"context": "menu"`,`"inputs": ["S"]`,`"chord": ["Left_Control"]`}) {testing.expectf(t,strings.contains(text,want),"%q is not in %s",want,text)}
    back:Input_Settings
    list[0].value=&back
    testing.expect_value(t,project.settings_parse(text,list).code,project.Error_Code.None)
    testing.expect(t,back==settings)
}

@(test)
duplicate_bindings_are_checked_after_overrides_within_each_context :: proc(t:^testing.T) {
    names:=[]core.Name_Info{
        {type=Action,value=2,name="jump"},{type=Action,value=16,name="confirm"},
        {type=Input_Context,value=1,name="menu"},
    }
    info,ok:=test_info(t,Test_Seats)
    if !ok {return}
    defer test_info_destroy(&info)
    info.names=names
    space:=binding_key(.Space)
    ctrl:=binding_chord(space,.Left_Control)
    pad:=binding_gamepad_button(.South,1)
    Case :: struct {left,right:Input_Binding,layer:Input_Context,duplicate:bool}
    for c in ([]Case{
        {space,space,MENU,true},
        {space,space,MAP,false},
        {ctrl,space,MENU,false},
        {ctrl,ctrl,MENU,true},
        {binding_chord(space,.Left_Control,.Left_Shift),binding_chord(space,.Left_Shift,.Left_Control),MENU,true},
        {pad,binding_gamepad_button(.South),MENU,true},
        {pad,binding_gamepad_button(.South,2),MENU,false},
    }) {
        settings:Input_Settings
        input_settings_put(&settings,"jump",action_default_in(MENU,.Button,c.left))
        input_settings_put(&settings,"confirm",action_default_in(c.layer,.Button,c.right))
        issue:=input_settings_problem(&info,&settings)
        testing.expect_value(t,issue!="",c.duplicate)
        if c.duplicate {
            for name in ([]string{"jump","confirm","menu"}) {
                testing.expect(t,strings.contains(issue,name),issue)
            }
        }
        m:Input_Map
        problems:core.Problems
        input_map_make(&m,&info,&settings,&problems)
        testing.expect_value(t,core.problem_find(&problems,core.NONE,"input.duplicate_binding")!=nil,c.duplicate)
    }
}

@(private)
@(storage)
Switch_Mode :: struct {
    seat:core.Entity,
    enter,ignore:bool,
}

@(step="fixed")
request_mode :: proc(mode:Switch_Mode,requests:^Context_Requests) {
    if mode.enter {input_context_enter(requests,mode.seat,mode.seat,MENU,ignore_held_until_release=mode.ignore)}
    else {input_context_leave(requests,mode.seat)}
}

@(private)
Context_Host :: struct {problems:core.By_World(core.Problems)}

@(private)
@(test_world,shared="Context_Host",steps="input_contexts_restore input_buttons_restore input_contexts input_seats request_mode input_contexts_apply")
Switch_World :: struct {
    using world:Test_World,
    seats:core.Table(Seat),
    keeps:core.Table(core.Keep),
    saved:core.Table(Saved_Input_Context),
    buttons:core.Table(Saved_Context_Buttons),
    network:core.Network,
    views:Slot_Views,
    run:Run_Players,
    states:Seat_States,
    players:Seats,
    contexts:Input_Contexts,
    requests:Context_Requests,
    bindings:Input_Map,
    device:core.Input,
    time:core.Time,
    id:core.World_Id,
    mode:Switch_Mode,
}

@(test)
the_save_hook_restores_contexts_before_the_first_device_sample :: proc(t:^testing.T) {
    w:Switch_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    seat,owner:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,seat,Seat{})
    test_world_settle(&w)
    input_context_enter(&w.requests,core.NONE,core.NONE,MENU,modal=true,priority=5)
    input_context_enter(&w.requests,owner,seat,MAP)
    input_contexts(core.ref(&w.entities),core.read(&w.seats),&w.states,&w.contexts,&w.requests,nil)
    expected:=Context_Stack{layers={0=MAP,1=MENU},modal=2,count=2}
    testing.expect_value(t,seat_runtime(core.ref(&w.states),seat).contexts,expected)
    if !testing.expect(t,core.world_prepare_save(test_world_ref(&w))) {return}
    test_world_settle(&w)
    testing.expect_value(t,core.count(&w.saved),2)
    w.contexts={}
    w.run.count=1
    w.mode.seat=seat
    w.bindings=menu_bindings()
    w.bindings.actions[JUMP].input_context=MAP
    input_map_compile(&w.bindings)
    w.device.keys_down={.Space}
    shared:Context_Host
    test_world_info(&w).loops[.Game][.Fixed](&w,&shared,nil,nil)
    state:=seat_runtime(core.ref(&w.states),seat)
    if !testing.expect(t,state!=nil) {return}
    testing.expect(t,in_context(&w.contexts,owner) && in_context(&w.contexts,core.NONE))
    testing.expect_value(t,state.fed,expected)
    testing.expect(t,action(&state.actions,CONFIRM).down && !action(&state.actions,JUMP).down)
    testing.expect_value(t,core.count(&w.saved),0)
    testing.expect_value(t,w.entities.alive,2)
}

@(test)
intent_switches_contexts_before_apply_without_advancing_holds_twice :: proc(t:^testing.T) {
    w:Switch_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    seat:=core.create(&w.entities)
    core.add(&w.seats,seat,Seat{})
    test_world_settle(&w)
    w.run.count=1
    w.time.dt=1.0/60
    w.bindings=menu_bindings()
    input_map_bind(&w.bindings,CONFIRM,binding_mouse_button(.Left))
    input_map_action(&w.bindings,MAP_AXIS,.Axis)
    input_map_bind(&w.bindings,MAP_AXIS,binding_key_axis(.S,.W))
    w.bindings.actions[MAP_AXIS].input_context=MENU
    input_map_action(&w.bindings,SAVE,.Button)
    input_map_bind(&w.bindings,SAVE,binding_key(.A))
    input_map_compile(&w.bindings)
    run:=test_world_info(&w).loops[.Game][.Fixed]
    if !testing.expect(t,run!=nil) {return}
    shared:Context_Host
    for ignore in ([2]bool{false,true}) {
        core.entity_map_destroy(&w.states.entries)
        w.device={keys_down={.Space,.W,.A},mouse_down={.Left}}
        w.device.gamepads[0]={connected=true,down={.South}}
        for entering,i in ([2]bool{true,false}) {
            w.mode={seat=seat,enter=entering,ignore=ignore}
            run(&w,&shared,nil,nil)
            state:=seat_runtime(core.ref(&w.states),seat)
            if !testing.expect(t,state!=nil) {return}
            testing.expect_value(t,in_context(&w.contexts,seat),entering)
            testing.expect_value(t,state.contexts.count,u8(entering))
            testing.expect_value(t,state.fed,state.contexts)
            testing.expect_value(t,action(&state.actions,MAP_AXIS).down,entering && !ignore)
            testing.expect_value(t,action(&state.actions,MOVE).down,!entering && !ignore)
            testing.expect_value(t,action(&state.actions,SAVE).held,w.time.dt*f32(i+1))
            testing.expect_value(t,action(&state.actions,SAVE).pressed,i==0)
            testing.expect_value(t,seat_buttons(core.ref(&w.states),seat,core.ref(&w.bindings)),action_bit(SAVE))
            if ignore {testing.expect(t,!action(&state.actions,CONFIRM).down && !action(&state.actions,JUMP).down)}
            else if !entering {testing.expect(t,state.rearm&action_bit(JUMP)!=0)}
        }
        w.device={keys_released={.Space}}
        run(&w,&shared,nil,nil)
        w.device={keys_down={.Space},keys_pressed={.Space}}
        run(&w,&shared,nil,nil)
        state:=seat_runtime(core.ref(&w.states),seat)
        testing.expect(t,state.rearm==0 && action(&state.actions,JUMP).pressed)
    }
}

@(test)
held_buttons_survive_a_save_and_rollback_and_rearm_independently :: proc(t:^testing.T) {
    w,snapshot:Switch_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    seat:=core.create(&w.entities)
    core.add(&w.seats,seat,Seat{})
    test_world_settle(&w)
    w.run.count,w.time.dt=1,1.0/60
    w.bindings=menu_bindings()
    w.mode={seat=seat,enter=true,ignore=true}
    w.device.keys_down={.Space}
    w.device.gamepads[0]={connected=true,down={.South}}
    shared:Context_Host
    run:=test_world_info(&w).loops[.Game][.Fixed]
    run(&w,&shared,nil,nil)
    // A new press on a different pad can confirm even with South held on pad zero.
    w.device.gamepads[1]={connected=true,down={.South},pressed={.South}}
    run(&w,&shared,nil,nil)
    testing.expect(t,seat_action(core.ref(&w.states),seat,CONFIRM).pressed)
    w.device.gamepads[1]={}
    for entering in ([2]bool{true,false}) {
        w.mode.enter=entering
        run(&w,&shared,nil,nil)
        if !testing.expect(t,core.world_prepare_save(test_world_ref(&w))) {return}
        test_world_settle(&w)
        testing.expect_value(t,core.count(&w.buttons),1)
        core.entity_map_destroy(&w.states.entries)
        w.contexts={}
        run(&w,&shared,nil,nil)
        state:=seat_runtime(core.ref(&w.states),seat)
        testing.expect_value(t,core.count(&w.buttons),0)
        testing.expect(t,state.ignored.codes!={} && !action(&state.actions,CONFIRM).down &&
            !action(&state.actions,JUMP).down)
        testing.expect_value(t,state.fed.ignore_held!=0,entering)
    }
    if !testing.expect(t,test_world_copy(&snapshot,&w)) {return}
    for same_tick in ([2]bool{false,true}) {
        for replay in ([2]bool{false,true}) {
            if !testing.expect(t,test_world_copy(&w,&snapshot)) {return}
            w.time.resimulating=replay
            for i in 0..<3 {
                if same_tick && i==1 {continue}
                w.device.keys_down={.Space} if i!=1 else {}
                w.device.keys_released={.Space} if i==1 || same_tick && i==2 else {}
                w.device.keys_pressed={.Space} if i==2 else {}
                run(&w,&shared,nil,nil)
                jump:=seat_action(core.ref(&w.states),seat,JUMP)
                testing.expect(t,jump.down==(i==2) && jump.pressed==(i==2) && !jump.released)
            }
        }
    }
}
