package input

import "mirai:core"
import "mirai:std/base"
import si "mirai:std/input"

// Input contexts. Every action is in one context (the base one unless its
// default or Input_Settings name another), and a seat takes the actions of a
// context only while it is in it. Every seat is always in the base context;
// something (a menu, a vehicle) puts seats in others until its owner takes
// them out. Higher priority wins, then the most recent entry. A context
// takes shared controls from those below unless the action passes them
// through. A modal one hides the layers below. A menu can confirm on South
// while jump waits under it. Requests apply before device sampling
// and again after game intent, before the consumers in apply.

CONTEXT_LAYERS :: 8          // contexts a seat is in at once, over the base one
CONTEXT_ENTRY_CAPACITY :: 32

// The contexts a seat is in, from the bottom up, over the base one.
Context_Stack :: struct {
    layers:[CONTEXT_LAYERS]Input_Context,
    ignore_held:u16, // bit per context that filters held controls on entry and exit
    count:u8,
    modal:u8, // bit i: layers[i] leaves nothing to the layers under it
}

Context_Entry :: struct {
    owner,seat:core.Entity, // seat none: every local seat
    input_context:Input_Context,
    modal,ignore_held_until_release:bool,
    active:bool,
    priority:i16,
    order:u32,
}

// The contexts something put seats in, until its owner takes them out.
@(storage)
Input_Contexts :: struct {
    entries:[CONTEXT_ENTRY_CAPACITY]Context_Entry,
    order:u32,
    changed:bool,
}

// One row on each owner in the save snapshot. A missing seat reference must
// not turn a context that was local to one seat into one for every player.
@(component,life="save")
Saved_Input_Context :: struct {
    seat:core.Entity,
    input_context:Input_Context,
    modal,all_local,anonymous,ignore_held_until_release:bool,
    priority:i16,
    order:u32,
}

input_contexts_save_prepare :: proc(state:^Input_Contexts,world:core.World_Ref) -> bool {
    saved:=core.world_table_of(world,Saved_Input_Context)
    if saved==nil {return true}
    es:=core.world_entities(world)
    for entry in state.entries {
        if !entry.active || entry.seat!=core.NONE && !core.alive(es,entry.seat) {continue}
        owner:=entry.owner
        if owner==core.NONE {
            owner=core.create(es)
            if owner==core.NONE {return false}
        } else if !core.alive(es,owner) {continue}
        if !core.add(saved,owner,Saved_Input_Context{
            seat=entry.seat,input_context=entry.input_context,modal=entry.modal,
            priority=entry.priority,ignore_held_until_release=entry.ignore_held_until_release,
            all_local=entry.seat==core.NONE,anonymous=entry.owner==core.NONE,order=entry.order,
        }) {return false}
    }
    return true
}

@(step="fixed",stage="begin",before="input_contexts",requires="Saved_Input_Context")
input_contexts_restore :: proc(
    es:core.Commands,saved:^core.Table(Saved_Input_Context),seats:^core.Table(Seat,.Read),
    state:^Input_Contexts,problems:^core.Problems,
) {
    for value,row in saved.values[:core.count(saved)] {
        owner:=core.entity_at(saved,row)
        if value.anonymous {
            if !core.destroy(es,owner) {
                core.report(problems,owner,"input.context_restore","out of memory removing the saved input context")
                continue
            }
            owner=core.NONE
        } else {core.remove(saved,owner)}
        if !value.all_local && value.seat==core.NONE {continue}
        context_request_apply(es.entities,seats,state,{
            owner=owner,seat=value.seat,input_context=value.input_context,modal=value.modal,
            priority=value.priority,ignore_held_until_release=value.ignore_held_until_release,
        },problems,value.order)
    }
}

Context_Request :: struct {
    owner,seat:core.Entity,
    input_context:Input_Context,
    modal,ignore_held_until_release:bool,
    leave:bool,
    priority:i16,
}

@(storage,queue)
Context_Requests :: struct {
    using queue:core.Queue(Context_Request),
}

// Puts a seat (none: every local seat) in a context until owner leaves it.
// An owner has one context: entering another replaces it.
input_context_enter :: proc(r:^Context_Requests,owner,seat:core.Entity,input_context:Input_Context,
    modal:=false,ignore_held_until_release:=false,priority:i16=0) {
    offer_by_owner(&r.queue,Context_Request{owner=owner,seat=seat,input_context=input_context,
        modal=modal,ignore_held_until_release=ignore_held_until_release,priority=priority})
}
input_context_leave :: proc(r:^Context_Requests,owner:core.Entity) {
    offer_by_owner(&r.queue,Context_Request{owner=owner,leave=true})
}

// Whether an owner has seats in a context now.
in_context :: proc "contextless" (state:^Input_Contexts,owner:core.Entity) -> bool {
    for entry in state.entries {
        if entry.active && entry.owner==owner {return true}
    }
    return false
}

// The contexts as they were asked, without what refers to what no longer
// exists, in the stack of each seat.
@(step="fixed",stage="begin")
input_contexts :: proc(es:core.Ref(core.Entities),seats:^core.Table(Seat,.Read),states:^Seat_States,state:^Input_Contexts,requests:^Context_Requests,problems:^core.Problems) {
    core.queue_serve(&requests.queue,CONTEXT_ENTRY_CAPACITY*2,problems,"input.contexts_requests",
        "context requests","the input request capacity")
    for request in core.take(&requests.queue) {context_request_apply(es.ptr,seats,state,request,problems)}
    for &entry in state.entries {
        if !entry.active {continue}
        if entry.seat!=core.NONE && !core.alive(es.ptr,entry.seat) || entry.owner!=core.NONE && !core.alive(es.ptr,entry.owner) {entry.active=false}
    }
    if core.touched(seats,&states.seen) {
        for i:=len(states.entries.entities)-1;i>=0;i-=1 {
            e:=states.entries.entities[i]
            if core.raw_find(core.raw(seats),type_info_of(Seat),e)==nil {
                core.entity_map_remove_at(&states.entries,i)
            }
        }
    }
    for &seat,row in seats.values[:core.count(seats)] {
        entity:=core.entity_at(seats,row)
        stack:=context_stack(state,entity,seat_local(seat))
        if source:=seat_runtime_edit(states,entity);source!=nil {source.contexts=stack}
    }
    state.changed=false
}

@(params)
Context_Changes :: struct {
    es:core.Ref(core.Entities),
    seats:^core.Table(Seat,.Read),
    states:^Seat_States,
    state:^Input_Contexts,
    requests:^Context_Requests,
    players:core.Ref(Seats),
    bindings:core.Ref(Input_Map),
    device:core.Ref(core.Input),
    time:core.Time,
    problems:^core.Problems,
}

@(step="fixed",stage="input",after="input_mounts",before="camera_drive")
input_mount_contexts :: proc(c:Context_Changes) {
    if c.state.changed {input_contexts_apply(c)}
}

@(step="fixed",stage="apply")
input_contexts_apply :: proc(c:Context_Changes) {
    if !c.state.changed && len(c.requests.items)==0 {return}
    input_contexts(c.es,c.seats,c.states,c.state,c.requests,c.problems)
    for seat,row in c.seats.values[:core.count(c.seats)] {
        if !seat_local(seat) {continue}
        s:=seat_runtime(core.ref(c.states),core.entity_at(c.seats,row))
        if s==nil || s.contexts==s.fed || s.received {continue}
        slot:=int(seat.slot)
        count:=c.players.local_count
        own:=slot<count?slot_input(c.device.ptr^,slot,count,c.players.focus):core.Input{}
        // Reuse the tick's edges and hold times for actions that stayed active.
        previous:=s.actions
        seat_feed(s,&own,c.bindings.ptr,false,c.time.dt)
        for &now,i in s.actions.states[:s.actions.count] {
            was:=action(&previous,Action(i))
            if now.down==was.down && (now.down || !was.pressed || now.pressed) {
                was.value,was.vector=now.value,now.vector
                now=was
            } else if !now.down {now={}}
        }
    }
}

@(private)
context_request_apply :: proc(es:^core.Entities,seats:^core.Table(Seat,.Read),state:^Input_Contexts,r:Context_Request,problems:^core.Problems,order:=u32(0)) {
    own:^Context_Entry
    for &entry in state.entries {
        if entry.active && entry.owner==r.owner {own=&entry;break}
    }
    if r.leave {
        if own!=nil {own.active=false;state.changed=true}
        return
    }
    switch {
    case int(r.input_context)>=CONTEXT_CAPACITY:
        core.report(problems,r.owner,"input.context_value","a seat was asked to enter the input context of value %d; contexts take values below %d: declare it as a free one",r.input_context,CONTEXT_CAPACITY)
        return
    case r.input_context==CONTEXT_BASE || r.input_context==CONTEXT_ALWAYS:
        core.report(problems,r.owner,"input.context_base","a seat was asked to enter the %s input context, which every seat is always in; enter a context of the actions to take, or leave the one entered",r.input_context==CONTEXT_BASE?"base":"always")
        return
    case r.seat!=core.NONE && !(core.alive(es,r.seat) && (seats==nil || core.has(seats,r.seat))):
        core.report(problems,r.owner,"input.context_seat","entity 0x%016x was asked to enter an input context and is not a live Seat; ask with the seat of a player (local_seat), or none for every local seat",u64(r.seat))
        return
    }
    if own!=nil && own.seat==r.seat && own.input_context==r.input_context &&
        own.modal==r.modal && own.priority==r.priority &&
        own.ignore_held_until_release==r.ignore_held_until_release {return}
    deep:=0
    free:=own
    for &entry in state.entries {
        if !entry.active {
            if free==nil {free=&entry}
            continue
        }
        if &entry!=own && (entry.seat==r.seat || entry.seat==core.NONE || r.seat==core.NONE) {deep+=1}
    }
    if free==nil || deep>=CONTEXT_LAYERS {
        core.report(problems,r.owner,"input.contexts_full","an input context was refused: its seats are in %d contexts already, as many as fit (or %d are entered); leave the ones no longer needed with input_context_leave",CONTEXT_LAYERS,CONTEXT_ENTRY_CAPACITY)
        return
    }
    entered:=order if order!=0 else state.order+1
    state.order=max(state.order,entered)
    state.changed=true
    free^={owner=r.owner,seat=r.seat,input_context=r.input_context,modal=r.modal,order=entered,
        priority=r.priority,ignore_held_until_release=r.ignore_held_until_release,active=true}
}

// The contexts of a seat, from lowest priority to highest, oldest first on ties.
@(private)
context_stack :: proc "contextless" (state:^Input_Contexts,seat:core.Entity,local:bool) -> (stack:Context_Stack) {
    sorted:[CONTEXT_LAYERS]^Context_Entry
    count:=0
    for &entry in state.entries {
        if !entry.active || !(entry.seat==seat || entry.seat==core.NONE && local) || count>=CONTEXT_LAYERS {continue}
        at:=count
        for at>0 {
            prev:=sorted[at-1]
            if prev.priority<entry.priority ||
                prev.priority==entry.priority && prev.order<=entry.order {break}
            sorted[at]=prev
            at-=1
        }
        sorted[at]=&entry
        count+=1
    }
    for entry,i in sorted[:count] {
        stack.layers[i]=entry.input_context
        if entry.modal {stack.modal|=1<<u8(i)}
        if entry.ignore_held_until_release {stack.ignore_held|=1<<u8(entry.input_context)}
    }
    stack.count=u8(count)
    return
}

@(private)
context_levels :: proc "contextless" (contexts:^Context_Stack) -> (layers:[CONTEXT_CAPACITY]u8,higher:[CONTEXT_CAPACITY]u16) {
    layers[CONTEXT_BASE],layers[CONTEXT_ALWAYS]=1,1
    if contexts==nil || contexts.count==0 {return}
    floor:=u8(1)
    for c,i in contexts.layers[:min(int(contexts.count),CONTEXT_LAYERS)] {
        if int(c)>=CONTEXT_CAPACITY {continue}
        layers[c]=u8(i+2)
        if contexts.modal&(1<<u8(i))!=0 {floor=u8(i+2)}
    }
    for &level,c in layers {
        if c==int(CONTEXT_ALWAYS) {level=1}
        else if level<floor {level=0}
    }
    at_level:[CONTEXT_LAYERS+2]u16
    for level,c in layers {
        if level>0 {at_level[level]|=u16(1)<<u8(c)}
    }
    for i:=len(at_level)-2;i>=1;i-=1 {at_level[i]|=at_level[i+1]}
    for level,c in layers {
        if level>0 && int(level)+1<len(at_level) {higher[c]=at_level[level+1]}
    }
    return
}

// Track physical controls separately from the bindings that became active.
// A key shared with a binding that stayed active must keep driving that binding.
Context_Buttons :: struct {
    codes:[ACTION_CODES/64]u64,
    bindings:[COMPILED_CAPACITY/64]u64,
}

// An any-pad binding still takes a fresh press from a different pad.
@(private)
context_button :: proc(state:^si.Input,held:[]u64,next:^Context_Buttons,i:int,code:u16) -> u16 {
    ANY :: u16(si.CODE_GAMEPAD)+u16(GAMEPAD_ANY)*32
    UNUSED :: ACTION_CODES-1
    #assert(ANY+32<=UNUSED)
    suppress:=false
    if code>=ANY {
        fresh:=false
        for pad in 0..<core.GAMEPAD_CAPACITY {
            at:=int(si.code_gamepad(u16(pad),code-ANY))
            if base.bits_test(held,at) {
                base.bits_set(next.codes[:],at)
                suppress=true
            } else if base.bits_test(state.down,at) || base.bits_test(state.latched_down,at) {fresh=true}
        }
        if suppress {base.bits_set(next.bindings[:],i)}
        if fresh {return code}
    } else if base.bits_test(held,int(code)) {
        base.bits_set(next.codes[:],int(code))
        base.bits_set(next.bindings[:],i)
        suppress=true
    }
    return suppress?UNUSED:code
}

@(private)
context_buttons_update :: proc(state:^si.Input,m:^Input_Map,dt:f32,enabled:[]u64,
    ignored:^Context_Buttons,previous:^Context_Stack) {
    old,above:=context_levels(previous)
    // A release and a new press can both arrive in the same tick.
    for &word,i in ignored.codes {word&=state.down[i]&~state.latched_up[i]}
    // Redirect only held controls, leaving alternate bindings and fresh directions available.
    next:Context_Buttons
    filtered:[COMPILED_CAPACITY]si.Binding
    copy(filtered[:],state.bindings)
    for &b,i in filtered[:state.binding_count] {
        if !base.bits_test(enabled,i) {continue}
        capture:=previous!=nil && !binding_active(m,i,old,above)
        if !capture && !base.bits_test(ignored.bindings[:],i) {continue}
        held:=state.down if capture else ignored.codes[:]
        for &code in b.chord[:b.chord_count] {code=context_button(state,held,&next,i,code)}
        count:=0
        #partial switch b.kind {
        case .Code: count=1
        case .Code_Axis: count=2
        case .Codes_2D: count=4
        }
        for &code in b.codes[:count] {code=context_button(state,held,&next,i,code)}
    }
    ignored^=next
    local:=state^
    local.bindings=filtered[:state.binding_count]
    bindings_update(&local,dt,enabled,m.compiled.observers)
}

// A suppressed button may outlive the owner that closed the menu.
@(component,life="save")
Saved_Context_Buttons :: struct {
    ignored:Context_Buttons,
    fed:Context_Stack,
}

seat_states_save_prepare :: proc(states:^Seat_States,world:core.World_Ref) -> bool {
    saved:=core.world_table_of(world,Saved_Context_Buttons)
    if saved==nil {return true}
    for seat,i in states.entries.entities {
        s:=&states.entries.values[i]
        if s.ignored=={} && s.fed.ignore_held==0 || !core.alive(core.world_entities(world),seat) {continue}
        if !core.add(saved,seat,Saved_Context_Buttons{s.ignored,s.fed}) {return false}
    }
    return true
}

@(step="fixed",stage="begin",before="input_contexts",requires="Saved_Context_Buttons")
input_buttons_restore :: proc(saved:^core.Table(Saved_Context_Buttons),states:^Seat_States,problems:^core.Problems) {
    for &value,row in saved.values[:core.count(saved)] {
        seat:=core.entity_at(saved,row)
        if s:=seat_runtime_edit(states,seat);s!=nil {
            s.ignored,s.fed=value.ignored,value.fed
        } else {core.report(problems,seat,"input.context_restore","out of memory restoring held inputs")}
        core.remove(saved,seat)
    }
}
