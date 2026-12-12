package scene

import "core:math"
import "core:math/linalg"
import "mirai:core"
import input "mirai:engine/input"
import mm "mirai:std/math"

// Targets a body can use (a door, a lever, a shop, or a spatial-provider
// instance such as interactable foliage): each Interactor focuses the target
// it reaches with the highest priority, then the nearest, then the lowest
// entity and instance key; Look mode needs it inside a cone of the aim of the
// player who drives the body (input.aim), or of where the body faces without
// one, and sight a clear line from that eye (core.World_Queries; nothing
// blocks it without a library that simulates the world). The player uses it
// with the action the Interactor names, read from its seat on every end: a
// press starts a hold of hold_seconds, letting go or losing the focus cancels
// it, and its end completes it; one more press starts it again. Every change
// is an Interaction_Event; the state is written when it changes, never while
// a hold runs. Spatial providers register through Interaction_Providers so
// engine/scene stays decoupled from plugins. What the target does and what a
// HUD shows is the game's.

Interaction_Mode :: enum u8 {Proximity,Look}
Interaction_Origin :: enum u8 {
    Aim,    // body reach, camera cone and sight
    Body,   // all three from the body
    Camera, // all three from the camera, falling back to the body
}

@(component,description="A target that a nearby body can focus and use.")
Interactable :: struct {
    reach:f32 `mirai:"unit=m,min=0"`,                   // from the selected origin
    mode:Interaction_Mode,
    look_angle:f32 `mirai:"unit=deg,min=0,max=180,mode=Look"`, // half the cone the aim keeps it in
    hold_seconds:f32 `mirai:"unit=s,min=0"`,            // 0: a press uses it
    priority:i16,                                        // the highest is focused first
    sight:bool,                                          // it needs a clear line from the eye
    enabled:bool,
    exclusive:bool, // one actor at a time, through the tick of completion
}

INTERACTABLE_DEFAULT :: Interactable{reach=2,look_angle=30,sight=true,enabled=true}

@(component,description="A body that focuses Interactables and uses them with an action of the player who drives it.")
Interactor :: struct {
    action:input.Action, // none: it only focuses
    origin:Interaction_Origin,
}

INTERACTOR_DEFAULT :: Interactor{action=max(input.Action)}

@(component,derived,description="The target an Interactor focuses and its hold on it.")
Interaction_State :: struct {
    target:core.Entity,
    instance:u64,        // 0 for entity targets; non-zero instance key for spatial-provider targets
    available:u64,       // first tick after completion of an exclusive use
    hold:core.Countdown, // from the press to the end of the hold; stopped when it completes or is cancelled
    busy:bool,           // focused exclusive target is held or just completed by another actor
}

// How far the hold on the focused target has come, 0 to 1; 0 without one.
interaction_progress :: proc "contextless" (state:Interaction_State,time:core.Time) -> f32 {
    return core.countdown_progress(state.hold,time)
}

Interaction_Kind :: enum u8 {Started,Completed,Cancelled,Focused,Unfocused,Busy}

Interaction_Event :: struct {
    actor,target:core.Entity,
    instance:u64, // 0 for entity targets; non-zero instance key for spatial-provider targets
    kind:Interaction_Kind,
}

@(storage)
Interaction_Events :: struct {using queue:core.Events(Interaction_Event)}

INTERACTION_EVENT_CAPACITY :: 4096
INTERACTION_PROVIDERS_MAX :: 8

// A target emitted by a spatial provider (non-zero instance key).
Interaction_Candidate :: struct {
    entity:core.Entity, // owning entity (for sight self-hit and event routing), or core.NONE
    instance:u64,       // non-zero stable key for this instance
    position:[3]f32,    // world position for reach, Look cone and sight
    item:Interactable,
}

// Hook for a plugin (such as foliage) to feed non-entity spatial targets into
// interaction_step without engine/scene importing that plugin. Must not allocate.
Interaction_Provider :: struct {
    query:proc(
        w:core.World_Read,
        actor:core.Entity,
        reach_origin:[3]f32,
        visit:proc(user:rawptr,candidate:Interaction_Candidate),
        user:rawptr,
    ),
}

@(storage,shared)
Interaction_Providers :: struct {
    providers:[INTERACTION_PROVIDERS_MAX]Interaction_Provider,
    count:u32,
}

// Registers a spatial interaction provider once (deduplicated by query proc).
// False when providers is nil, query is nil, or INTERACTION_PROVIDERS_MAX is full.
interaction_provider_register :: proc(providers:^Interaction_Providers,provider:Interaction_Provider) -> bool {
    if providers==nil || provider.query==nil {return false}
    for p in providers.providers[:min(int(providers.count),INTERACTION_PROVIDERS_MAX)] {
        if p.query==provider.query {return true}
    }
    if providers.count>=INTERACTION_PROVIDERS_MAX {return false}
    providers.providers[providers.count]=provider
    providers.count+=1
    return true
}

// What the interaction step sees of the world.
@(params)
Interaction_View :: struct {
    aims:input.Aims,
    parents:^core.Table(core.Parent,.Read),
    world:core.World_Read,
    queries:core.Ref(core.World_Queries),
    providers:core.Ref(Interaction_Providers),
}

@(step="fixed",stage="apply",loops="game")
interaction_step :: proc(
    interactables:^core.Table(Interactable,.Read),actors:^core.Table(Interactor,.Read),
    states:^core.Table(Interaction_State),events:^Interaction_Events,view:Interaction_View,
    time:core.Time,problems:^core.Problems,
) {
    has_providers:=view.providers.ptr!=nil && view.providers.count>0
    active:=(core.count(interactables)>0 || has_providers) && core.count(actors)>0
    if !active && core.count(states)==0 {return}
    for actor,row in states.entities[:core.count(states)] {
        if active && core.has(actors,actor) {continue}
        _=interaction_update(core.at(states,row),actor,core.NONE,0,{},{},false,time,events,problems)
        core.remove(states,actor)
    }
    if !active {return}
    query:=core.world_query_read(view.world,view.queries)
    for row in 0..<core.count(actors) {
        actor:=core.entity_at(actors,row)
        interactor:=core.at(actors,row)
        target,instance,item:=interaction_target(interactables,view,query,actor,interactor.origin)
        was,exists:=core.get(states,actor)
        if !exists && target==core.NONE && instance==0 {continue}
        use:input.Action_State
        if interactor.action!=max(input.Action) {
            if int(interactor.action)>=input.ACTION_CAPACITY {
                core.report(problems,actor,"interaction.action","the Interactor of entity 0x%016x names action %d, which no input map holds; choose one of the actions of the game",u64(actor),int(interactor.action))
            } else {
                use=input.seat_action(view.aims.runtime,input.seat_of(view.aims.seat_state,actor),interactor.action)
            }
        }
        busy:=item.exclusive && (target!=core.NONE || instance!=0) &&
            interaction_occupied(states,actors,actor,target,instance,time)
        next:=interaction_update(was,actor,target,instance,item,use,busy,time,events,problems)
        if exists {
            if next!=was {core.edit(states,actor)^=next}
        } else if !core.add(states,actor,next) {
            core.report(problems,actor,"interaction.state","out of memory for interaction state")
        }
    }
}

@(private)
interaction_busy :: proc(state:Interaction_State,target:core.Entity,instance:u64,time:core.Time) -> bool {
    return state.target==target && state.instance==instance &&
        (state.hold.active || time.tick<state.available)
}

@(private)
interaction_occupied :: proc(
    states:^core.Table(Interaction_State),actors:^core.Table(Interactor,.Read),
    actor,target:core.Entity,instance:u64,time:core.Time,
) -> bool {
    // Newly focused actors may still have their first row pending in states.added.
    for state,i in states.values[:core.count(states)] {
        other:=states.entities[i]
        if other!=actor && core.has(actors,other) && interaction_busy(state,target,instance,time) {return true}
    }
    for state in states.added {
        if interaction_busy(state,target,instance,time) {return true}
    }
    return false
}

@(private)
Interaction_Best :: struct {
    reach,eye,forward:[3]f32,
    actor:core.Entity,
    parents:^core.Table(core.Parent,.Read),
    query:core.World_Query,
    target:core.Entity,
    instance:u64,
    item:Interactable,
    distance:f32,
}

@(private)
interaction_consider :: proc(best:^Interaction_Best,candidate:Interaction_Candidate) {
    item:=candidate.item
    if !item.enabled || !(item.reach>0) {return}
    if candidate.instance==0 && (candidate.entity==core.NONE || candidate.entity==best.actor) {return}
    offset:=candidate.position-best.reach
    distance:=linalg.dot(offset,offset)
    if !(distance<=item.reach*item.reach) {return}
    if best.target!=core.NONE || best.instance!=0 {
        if item.priority<best.item.priority {return}
        if item.priority==best.item.priority {
            if distance>best.distance {return}
            if distance==best.distance && (candidate.entity>best.target || candidate.entity==best.target && candidate.instance>=best.instance) {return}
        }
    }
    ray:=candidate.position-best.eye
    along:=linalg.length(ray)
    if item.mode==.Look && along>0 &&
        !(linalg.dot(ray/along,best.forward)>=math.cos(item.look_angle*mm.RAD_PER_DEG)) {return}
    if item.sight && best.query.probe!=nil && along>0 {
        if hit,blocked:=best.query.probe(best.query.user,best.eye,ray/along,along,0,best.actor,~u32(0));blocked &&
            (candidate.entity==core.NONE || !core.is_under(best.parents,hit.entity,candidate.entity)) {return}
    }
    best.target,best.instance,best.item,best.distance=candidate.entity,candidate.instance,item,distance
}

@(private)
interaction_target :: proc(
    interactables:^core.Table(Interactable,.Read),view:Interaction_View,query:core.World_Query,actor:core.Entity,
    origin:Interaction_Origin,
) -> (target:core.Entity,instance:u64,item:Interactable) {
    body,placed:=core.get(view.aims.worlds,actor)
    if !placed {return}
    eye,forward:=body.position,mm.quat_forward(body.rotation)
    if origin!=.Body {
        if camera,direction,_,aimed:=input.aim(view.aims,actor);aimed {eye,forward=camera,direction}
    }
    reach:=eye if origin==.Camera else body.position
    best:=Interaction_Best{
        reach=reach,eye=eye,forward=forward,
        actor=actor,parents=view.parents,query=query,
    }
    for row in 0..<core.count(interactables) {
        entity:=core.entity_at(interactables,row)
        pose,exists:=core.get(view.aims.worlds,entity)
        if !exists {continue}
        interaction_consider(&best,{entity=entity,instance=0,position=pose.position,item=core.at(interactables,row)})
    }
    if view.providers.ptr!=nil && view.world.data!=nil {
        visit :: proc(user:rawptr,candidate:Interaction_Candidate) {
            if candidate.instance==0 {return}
            interaction_consider(cast(^Interaction_Best)user,candidate)
        }
        for p in view.providers.providers[:min(int(view.providers.count),INTERACTION_PROVIDERS_MAX)] {
            if p.query!=nil {p.query(view.world,actor,reach,visit,&best)}
        }
    }
    return best.target,best.instance,best.item
}

@(private)
interaction_update :: proc(
    previous:Interaction_State,actor,target:core.Entity,instance:u64,item:Interactable,use:input.Action_State,busy:bool,
    time:core.Time,events:^Interaction_Events,problems:^core.Problems,
) -> Interaction_State {
    next:=previous
    if next.target!=target || next.instance!=instance {
        if next.hold.active {interaction_emit(events,actor,next.target,next.instance,.Cancelled,problems)}
        if next.target!=core.NONE || next.instance!=0 {interaction_emit(events,actor,next.target,next.instance,.Unfocused,problems)}
        next={target=target,instance=instance}
        if target!=core.NONE || instance!=0 {interaction_emit(events,actor,target,instance,.Focused,problems)}
    }
    if target==core.NONE && instance==0 {return next}
    next.busy=busy && !next.hold.active
    if use.pressed && !next.hold.active {
        if busy {
            interaction_emit(events,actor,target,instance,.Busy,problems)
        } else {
            core.countdown_start(&next.hold,time,item.hold_seconds)
            interaction_emit(events,actor,target,instance,.Started,problems)
        }
    }
    if !next.hold.active {return next}
    switch {
    case core.countdown_ended(next.hold,time):
        if item.exclusive {next.available=time.tick+1}
        interaction_emit(events,actor,target,instance,.Completed,problems)
        core.countdown_stop(&next.hold)
    case !use.down && !use.pressed:
        interaction_emit(events,actor,target,instance,.Cancelled,problems)
        core.countdown_stop(&next.hold)
    }
    return next
}

@(private)
interaction_emit :: proc(
    events:^Interaction_Events,actor,target:core.Entity,instance:u64,kind:Interaction_Kind,problems:^core.Problems,
) {
    if cap(events.items)==0 && reserve(&events.items,INTERACTION_EVENT_CAPACITY)!=nil ||
       len(events.items)>=INTERACTION_EVENT_CAPACITY {
        core.report(problems,actor,"interaction.events","interaction event capacity exhausted")
        return
    }
    core.push(&events.queue,Interaction_Event{actor,target,instance,kind})
}
