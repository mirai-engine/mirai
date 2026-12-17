package scene

import "mirai:core"
import "mirai:std/base"

Signal_Action :: base.Signal_Action
Signal_Event :: enum u8 {
    On_Interacted,
    On_Entered,
    On_Exited,
    On_Started,
    On_Point_Reached,
    On_Completed,
    On_Reset,
}

// Libraries declare their own receiver ids alongside the components they drive.
@(names="SIGNAL_")
Signal_Component :: distinct u8
SIGNAL_ANY :: Signal_Component(0)
@(name_requires="Mover") SIGNAL_MOVER :: Signal_Component(1)

Signal_Output :: struct {
    event:Signal_Event,
    target:core.Entity, // an empty slot has no target
    component:Signal_Component,
    action:Signal_Action,
    indexed:bool, // Activate a specific point, including point zero
    index:i32,
}

@(component,description="Actions sent to individual entities when an event occurs here.")
Signals :: struct {
    outputs:[16]Signal_Output,
}

Signal :: struct {
    source,target:core.Entity,
    component:Signal_Component,
    action:Signal_Action,
    index:i32, // -1 for ordinary activation
}

@(storage,queue)
Signal_Requests :: struct {using queue:core.Queue(Signal)}

@(storage)
Signal_Events :: struct {using queue:core.Events(Signal)}

SIGNALS_PER_TICK :: 1024

// Send an action to a receiver such as Mover. Activate with an index selects a point.
signal :: proc(requests:^Signal_Requests,target:core.Entity,action:Signal_Action,index:i32=-1,
               component:=SIGNAL_ANY,source:=core.NONE) -> bool {
    if requests==nil {return false}
    if target==core.NONE || action>max(Signal_Action) || index< -1 ||
       index>=0 && action!=.Activate {
        core.refuse(&requests.queue)
        return false
    }
    // A restored queue can have room for only the items in the snapshot.
    if cap(requests.items)<SIGNALS_PER_TICK && reserve(&requests.items,SIGNALS_PER_TICK)!=nil {
        requests.dropped+=1
        return false
    }
    dropped:=requests.dropped
    core.offer(&requests.queue,Signal{source,target,component,action,index})
    return dropped==requests.dropped
}

emit :: proc(requests:^Signal_Requests,bindings:^core.Table(Signals,$A),source:core.Entity,
             event:Signal_Event) {
    row:=core.row_of(bindings,source)
    if row<0 {return}
    for output in bindings.values[row].outputs {
        if output.event!=event || output.target==core.NONE {continue}
        signal(requests,output.target,output.action,output.index if output.indexed else -1,
               output.component,source)
    }
}

// Every receiver gets the same ordered batch through its own event cursor. Outputs produced
// while reacting to the batch wait until the next tick, even for a binding back to its source.
@(step="fixed",stage="apply")
signals_dispatch :: proc(requests:^Signal_Requests,events:^Signal_Events,
    bindings:^core.Table(Signals,.Read),uses:core.Ref(Interaction_Events),
    entities:core.Ref(core.Entities),remotes:^core.Table(core.Remote,.Read),problems:^core.Problems,
) {
    for use in uses.items {
        if use.kind==.Completed && core.owned(remotes,use.target) {
            emit(requests,bindings,use.target,.On_Interacted)
        }
    }
    if len(requests.items)==0 && requests.refused==0 && requests.dropped==0 {return}
    core.queue_serve(&requests.queue,SIGNALS_PER_TICK,problems,"scene.signals","signals",
                     "SIGNALS_PER_TICK","use a target and an optional nonnegative Activate index")
    batch:=core.take(&requests.queue)
    room :: SIGNALS_PER_TICK*2
    if cap(events.items)<room && reserve(&events.items,room)!=nil {
        core.report(problems,core.NONE,"scene.signals","out of memory for signal events")
        return
    }
    // Frame aging can be many fixed ticks away during catch-up or replay. Keep at least
    // the preceding tick for fixed readers that run before dispatch, preserving cursors.
    if drop:=len(events.items)+len(batch)-room;drop>0 {
        core.log_drop(&events.log,drop)
        events.kept=max(0,events.kept-drop)
    }
    for item in batch {
        if !core.alive(entities.ptr,item.target) {continue}
        if !core.owned(remotes,item.target) {
            if core.problem_find(problems,item.target,"scene.signal_authority")==nil {
                core.report(problems,item.target,"scene.signal_authority",
                    "send the action to the server and signal this replicated target there")
            }
            continue
        }
        core.events_push(&events.queue,item,room)
    }
}

@(params)
Signal_IO :: struct {
    signals:^core.Table(Signals,.Read),
    events:core.Ref(Signal_Events),
    requests:^Signal_Requests,
}
