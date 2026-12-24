package scene

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:host"
import input "mirai:engine/input"
import mm "mirai:std/math"

// Targets a body can use (a door, a lever, a shop, or a spatial-provider
// instance such as interactable foliage): priority first, then the collider the
// aim hits (by ray, then the best aligned of its sweep), then distance, entity and instance key. The
// player uses it with the action the Interactor names, read from its seat on each end that
// decides the body (core.owned): a press starts a hold of hold_seconds, letting go or losing
// the focus cancels it, and its end completes it; one more press starts it again. Every change
// is an Interaction_Event; the state is written when it changes, never while
// a hold runs. The other ends take the state of the body from the network, so an exclusive
// target another player holds is busy there too, and have no events of it. What the target
// does and what a HUD shows is the game's.

Interaction_Mode :: enum u8 {
    Proximity, // its point in reach
    Look,      // its collider under the aim, or its point inside look_angle
    Direct,    // only its collider under the aim
}
Interaction_Origin :: enum u8 {
    Aim,    // body reach, camera cone and sight
    Body,   // all three from the body
    Camera, // all three from the camera, falling back to the body
}

@(component,replicated,description="A target that a nearby body can focus and use.")
Interactable :: struct {
    reach:f32 `mirai:"unit=m,min=0"`,                   // from the selected origin
    mode:Interaction_Mode,
    look_angle:f32 `mirai:"unit=deg,min=0,max=180,mode=Look"`, // half the cone the aim keeps it in
    hold_seconds:f32 `mirai:"unit=s,min=0"`,            // 0: a press uses it
    priority:i16,                                        // highest wins across all targets
    sight:bool,                                          // it needs a clear line from the eye
    enabled:bool,
    exclusive:bool, // one actor at a time, through the tick of completion
    offset:[3]f32 `mirai:"unit=m"`, // local point for Proximity and the Look cone
}

INTERACTABLE_DEFAULT :: Interactable{reach=2,look_angle=30,sight=true,enabled=true}

@(component,description="A body that focuses Interactables and uses them with an action of the player who drives it.")
Interactor :: struct {
    action:input.Action, // none: it only focuses
    origin:Interaction_Origin,
    sweep_radius:f32 `mirai:"unit=m,min=0"`, // how far off a Look or Direct collider the aim may pass; 0: an exact ray
}

INTERACTOR_DEFAULT :: Interactor{action=max(input.Action)}

@(component,life="runtime",replicated,description="The target an Interactor focuses and its hold on it.")
Interaction_State :: struct {
    target:core.Entity,
    instance:u64,        // 0 for an entity, otherwise a stable instance key
    available:u64,       // first tick after completion of an exclusive use
    hold:core.Countdown, // from the press to the end of the hold; stopped when it completes or is cancelled
    busy:bool `mirai:"local"`, // focused exclusive target is held or just completed by another actor: each end tells it from the states it has
}

// How far the hold on the focused target has come, 0 to 1; 0 without one.
interaction_progress :: proc "contextless" (state:Interaction_State,time:core.Time) -> f32 {
    return core.countdown_progress(state.hold,time)
}

Interaction_Kind :: enum u8 {Started,Completed,Cancelled,Focused,Unfocused,Busy}

Interaction_Event :: struct {
    actor,target:core.Entity,
    instance:u64, // 0 for an entity, otherwise a stable instance key
    kind:Interaction_Kind,
}

@(storage)
Interaction_Events :: struct {using queue:core.Events(Interaction_Event)}

INTERACTION_EVENT_CAPACITY :: 4096

// An entity or a spatial instance. Only an instance may have no owner.
Interaction_Candidate :: struct {
    entity:core.Entity, // owning entity (for sight self-hit and event routing), or core.NONE
    instance:u64,       // 0 for the entity itself, otherwise a stable instance key
    position:[3]f32,    // final world point, already including item.offset
    item:Interactable,
}

// The default of a single-field host storage supplies a spatial query.
// A query reads this world's index and visits candidates without allocating.
Interaction_Provider :: struct {
    query:proc(
        w:core.World_Read,
        actor:core.Entity,
        reach_origin:[3]f32,
        visit:proc(user:rawptr,candidate:Interaction_Candidate),
        user:rawptr,
    ),
}

@(private)
interaction_provider_next :: proc(storages:[]core.Storage_Info) -> (Interaction_Provider,[]core.Storage_Info) {
    for &s,i in storages {
        if !host.provider_is(&s,.Shared,Interaction_Provider) {continue}
        provider:Interaction_Provider
        s.default(&provider)
        if provider.query!=nil {return provider,storages[i+1:]}
    }
    return {},nil
}

// What the interaction step sees of the world.
@(params)
Interaction_View :: struct {
    aims:input.Aims,
    parents:^core.Table(core.Parent,.Read),
    world:core.World_Read,
    queries:core.Ref(core.World_Queries),
    remotes:^core.Table(core.Remote,.Read),
}

@(step="fixed",stage="apply",loops="game",stale="World_Transform")
interaction_step :: proc(
    interactables:^core.Table(Interactable,.Read),actors:^core.Table(Interactor,.Read),
    states:^core.Table(Interaction_State),events:^Interaction_Events,view:Interaction_View,
    time:core.Time,problems:^core.Problems,
) {
    first:Interaction_Provider
    rest:[]core.Storage_Info
    if core.count(actors)>0 && view.world.info!=nil && view.world.data!=nil {
        first,rest=interaction_provider_next(view.world.info.storages)
    }
    for actor,row in states.entities[:core.count(states)] {
        if core.has(actors,actor) || !core.owned(view.remotes,actor) {continue}
        _=interaction_update(core.at(states,row),actor,core.NONE,0,{},{},false,time,events,problems)
        core.remove(states,actor)
    }
    if core.count(actors)==0 {return}
    query:=core.world_query_read(view.world,view.queries)
    max_reach:f32
    if query.probe!=nil {
        for &item in interactables.values[:core.count(interactables)] {
            if item.enabled && item.mode!=.Proximity && item.reach>max_reach && item.reach<=max(f32) {
                max_reach=item.reach
            }
        }
    }
    for row in 0..<core.count(actors) {
        actor:=core.entity_at(actors,row)
        if !core.owned(view.remotes,actor) {continue}
        interactor:=core.at(actors,row)
        target,instance,item:=interaction_target(interactables,view,query,actor,interactor,max_reach,first,rest)
        // It has its state from its first tick: gained in play, it would widen its object on the network then.
        was,exists:=core.get(states,actor)
        use:input.Action_State
        if interactor.action!=max(input.Action) {
            if int(interactor.action)>=input.ACTION_CAPACITY {
                core.report(problems,actor,"interaction.action","the Interactor of entity 0x%016x names action %d, which no input map holds; choose one of the actions of the game",u64(actor),int(interactor.action))
            } else {
                use=input.seat_action(view.aims.runtime,input.seat_of(view.aims.seat_state,actor),interactor.action)
            }
        }
        busy:=item.exclusive && (target!=core.NONE || instance!=0) &&
            interaction_occupied(states,actors,view.remotes,actor,target,instance,time)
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
    states:^core.Table(Interaction_State),actors:^core.Table(Interactor,.Read),remotes:^core.Table(core.Remote,.Read),
    actor,target:core.Entity,instance:u64,time:core.Time,
) -> bool {
    // Newly focused actors may still have their first row pending in states.added.
    for state,i in states.values[:core.count(states)] {
        other:=states.entities[i]
        // Without its Interactor the state of an actor decided here is about to go; a replica may never have one.
        if other!=actor && (core.has(actors,other) || !core.owned(remotes,other)) && interaction_busy(state,target,instance,time) {return true}
    }
    for state in states.added {
        if interaction_busy(state,target,instance,time) {return true}
    }
    return false
}

// How a candidate was found. They are considered as Ray, Sweep and then Point:
// at one priority a collider hit keeps the focus from what comes after it, and
// among those of the sweep the one closest to the aim has it.
@(private)
Interaction_Found :: enum u8 {Point,Sweep,Ray}

@(private)
Interaction_Best :: struct {
    reach,eye,forward,body:[3]f32,
    front:[3]f32, // horizontal look when the camera is behind the body
    found:Interaction_Found,
    actor:core.Entity,
    parents:^core.Table(core.Parent,.Read),
    query:core.World_Query,
    target:core.Entity,
    instance:u64,
    item:Interactable,
    distance:f32,
    aim:f32, // cosine of the angle from the aim to a Sweep's point
}

// How much nearer than its point something must be to hide a target: a panel
// flush with its wall, or a coin on the floor, shares its edge with them.
@(private) INTERACTION_SIGHT_SLACK :: f32(1e-3) // m

// Colliders one sweep looks through for a target, the nearest.
@(private) INTERACTION_SWEEP_HITS :: 32

@(private)
interaction_consider :: proc(best:^Interaction_Best,candidate:Interaction_Candidate,found:=Interaction_Found.Point) {
    item:=candidate.item
    if item.mode==.Direct && found==.Point {return}
    if !item.enabled || !(item.reach>0) {return}
    if candidate.instance==0 && (candidate.entity==core.NONE || candidate.entity==best.actor) {return}
    offset:=candidate.position-best.reach
    distance:=linalg.dot(offset,offset)
    if !(distance<=item.reach*item.reach) {return}
    ray:=candidate.position-best.eye
    along:=linalg.length(ray)
    aim:f32
    if found==.Sweep {
        // The sphere also starts in what is beside or behind the eye.
        aim=linalg.dot(ray,best.forward)/along
        if !(aim>0) {return}
    }
    if best.target!=core.NONE || best.instance!=0 {
        if item.priority<best.item.priority {return}
        if item.priority==best.item.priority {
            if best.found>found || aim<best.aim {return}
            if aim==best.aim && distance>best.distance {return}
            if aim==best.aim && distance==best.distance && (candidate.entity>best.target || candidate.entity==best.target && candidate.instance>=best.instance) {return}
        }
    }
    if item.mode!=.Proximity {
        if best.front!={} && linalg.dot(candidate.position-best.body,best.front)<=0 {return}
        if found==.Point && along>0 && !(linalg.dot(ray/along,best.forward)>=math.cos(item.look_angle*mm.RAD_PER_DEG)) {return}
    }
    if found!=.Ray && item.sight && best.query.probe!=nil && along>0 {
        if hit,blocked:=best.query.probe(best.query.user,best.eye,ray/along,along,0,best.actor,~u32(0));blocked &&
            hit.distance<along-INTERACTION_SIGHT_SLACK && !core.is_under(best.parents,hit.collider,candidate.entity) {return}
    }
    best.target,best.instance,best.item,best.distance=candidate.entity,candidate.instance,item,distance
    best.found,best.aim=found,aim
}

// The Look or Direct targets whose colliders the aim meets: the first one of a
// ray, which stops there, or all those of a sphere of radius. The sphere goes
// through the walls, floors and clutter it grazes on the way and past where the
// ray stopped, since what lies against a wall is met beyond it; sight tells
// what they hide.
@(private)
interaction_probe :: proc(best:^Interaction_Best,interactables:^core.Table(Interactable,.Read),length,radius:f32) {
    hits:[INTERACTION_SWEEP_HITS]core.World_Hit
    count:int
    if radius>0 && best.query.probe_all!=nil {
        count=best.query.probe_all(best.query.user,best.eye,best.forward,length,radius,best.actor,~u32(0),hits[:])
    } else if hit,ok:=best.query.probe(best.query.user,best.eye,best.forward,length,radius,best.actor,~u32(0));ok {
        hits[0],count=hit,1
    }
    for hit in hits[:clamp(count,0,len(hits))] {
        if !(hit.distance>=0 && hit.distance<=length) {continue}
        e:=core.ancestor_with(best.parents,interactables,hit.collider)
        item,found:=core.get(interactables,e)
        if !found || item.mode==.Proximity {continue}
        interaction_consider(best,{entity=e,position=hit.point,item=item},.Sweep if radius>0 else .Ray)
    }
}

@(private)
interaction_target :: proc(
    interactables:^core.Table(Interactable,.Read),view:Interaction_View,query:core.World_Query,actor:core.Entity,
    interactor:Interactor,max_reach:f32,first:Interaction_Provider,rest:[]core.Storage_Info,
) -> (target:core.Entity,instance:u64,item:Interactable) {
    body,placed:=core.get(view.aims.worlds,actor)
    if !placed {return}
    eye,forward:=body.position,mm.quat_forward(body.rotation)
    if interactor.origin!=.Body {
        if camera,direction,_,aimed:=input.aim(view.aims,actor);aimed {eye,forward=camera,direction}
    }
    reach:=eye if interactor.origin==.Camera else body.position
    best:=Interaction_Best{
        reach=reach,eye=eye,forward=forward,body=body.position,
        actor=actor,parents=view.parents,query=query,
    }
    if eye!=body.position {
        up:=mm.quat_rotate(core.vertical_of(view.aims.verticals,actor),{0,1,0})
        horizontal:=forward-up*linalg.dot(forward,up)
        if linalg.dot(body.position-eye,horizontal)>1e-5 {best.front=horizontal}
    }
    if max_reach>0 && query.probe!=nil {
        length:=max_reach+linalg.length(eye-reach)
        interaction_probe(&best,interactables,length,0)
        if interactor.sweep_radius>0 && interactor.sweep_radius<=max(f32) {
            interaction_probe(&best,interactables,length,interactor.sweep_radius)
        }
    }
    surface:=best.target
    for row in 0..<core.count(interactables) {
        entity:=core.entity_at(interactables,row)
        item:=core.at(interactables,row)
        if !item.enabled || entity==surface {continue}
        pose,exists:=core.get(view.aims.worlds,entity)
        if !exists {continue}
        point:=mm.transform_point(pose.transform,item.offset)
        interaction_consider(&best,{entity=entity,position=point,item=item})
    }
    visit :: proc(user:rawptr,candidate:Interaction_Candidate) {
        interaction_consider(cast(^Interaction_Best)user,candidate)
    }
    provider,remaining:=first,rest
    for provider.query!=nil {
        provider.query(view.world,actor,reach,visit,&best)
        provider,remaining=interaction_provider_next(remaining)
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
