package spawn

import "mirai:core"
import cam "mirai:engine/camera"
import input "mirai:engine/input"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// Bodies at spawn points. A Spawn_Point is a place where bodies of its prefab
// appear: those of the players when its `players` is on, and those the game
// asks for (enemies, pickups) when it is off. A player's body appears at the
// point asked for, or else at the next point with players on, in turn in the
// order of the table; its prefab is the one the request names, or else the
// point's, or else Spawn_Settings.prefab, the body of the project. While a
// player's body is to be had that way (the project names one, or a point with
// players on does), every seat (local or of a connection) that has no body
// gets one: it arrived, its body was destroyed, it came back. spawn gives a
// body when the game asks, to a seat or to nobody (at the points with players
// off), and respawn places an existing body at a point of its kind. On a
// client the server decides: it spawns nothing. In the Play of the editor a
// player's body without a point appears where the editor put the player
// (Play_Origin); one it asked for there (Play from here) is the first body of
// player 1, before any point.

SPAWN_CAPACITY :: 8 // bodies that appear for seats in one tick
SPAWN_RETRY :: 0.5  // s the seats wait after a body could not appear for one

@(component,description="A place where bodies of its prefab appear: with players on, one for each seat that has none, of its prefab or else of the project setting Spawn_Settings.prefab; with it off, those the game asks for with spawn.spawn, such as enemies.")
Spawn_Point :: struct {
    prefab:base.Asset_Id, // what appears here; none: the point only places bodies the request or Spawn_Settings.prefab names
    players:bool,         // the players' bodies appear here; off: only what the game spawns without a seat
}

// A body that appeared for a seat: it goes when its seat goes (a player who
// left the game).
@(component,derived,description="A body the spawn library gave to a seat: it is destroyed when that seat goes away.")
Seat_Body :: struct {
    seat:core.Entity `mirai:"transient,readonly"`,
}

// How spawn gives bodies to the players. A project setting.
@(storage,setting)
Spawn_Settings :: struct {
    prefab:base.Asset_Id, // the body of a player where the request and the point name none; none and no point with one: the game gives them bodies
}

// What this library derives while the world runs.
@(storage)
Spawning :: struct {
    next:[2]u32,      // the point that comes next in turn: among the game's, among the players'
    retry_after:u64,  // tick before which the seats without a body wait
    asked_given:bool, // player 1 got its body where the Play of the editor asked
}

// The bodies placed in this tick where the Play of the editor put the player
// and not at a Spawn_Point: a library that knows their shape fits them
// there (spawn_physics).
@(storage)
Spawned_At_Origin :: struct {
    using queue:core.Events(core.Entity),
}

Spawn_Kind :: enum u8 {
    Spawn,   // a body appears at a spawn point and seat drives it
    Respawn, // entity (a body) is placed at a spawn point
}

Spawn_Request :: struct {
    kind:Spawn_Kind,
    seat:core.Entity,
    entity:core.Entity,
    point:core.Entity,     // none: the next one in turn
    path:[scene.SCENE_PATH_CAPACITY]u8 `mirai:"text"`, // of the prefab; empty: the one of the point
}

@(storage,queue)
Spawn_Requests :: struct {
    using queue:core.Queue(Spawn_Request),
}

// A body for seat (none: for the game, such as an enemy) at point (none: the
// next one in turn of its kind), of the prefab at path of the assets ("": the
// one of the point).
spawn :: proc(r:^Spawn_Requests,seat:core.Entity,path:="",point:=core.NONE) {
    request:=Spawn_Request{kind=.Spawn,seat=seat,point=point}
    base.text_set(request.path[:],path)
    core.offer(&r.queue,request)
}
// Places body at point (none: the next one in turn) at rest: it stops there, and what moves it
// (its locomotion) starts over.
respawn :: proc(r:^Spawn_Requests,body:core.Entity,point:=core.NONE) {
    core.offer(&r.queue,Spawn_Request{kind=.Respawn,entity=body,point=point})
}

@(private)
Apply :: struct {
    commands:core.Commands,
    assets:^host.Assets,
    bodies:^core.Table(Seat_Body),
    seats:^core.Table(input.Seat,.Read),
    state:core.Ref(input.Seats),
    points:^core.Table(Spawn_Point,.Read),
    placer:core.Placer,
    driving:^input.Seat_Requests,
    spawning:^Spawning,
    settings:Spawn_Settings,
    origin:scene.Play_Origin,
    at_origin:^Spawned_At_Origin,
    given:[SPAWN_CAPACITY]core.Entity, // the seats a body appeared for in this tick
    given_count:int,
    problems:^core.Problems,
}

// The bodies whose seat went away go with it, before input_drive lets go of them.
@(step="fixed",stage="input",before="input_drive")
spawn_seat_bodies :: proc(es:core.Commands,bodies:^core.Table(Seat_Body,.Read)) {
    for row in 0..<core.count(bodies) {
        if seat:=core.at(bodies,row).seat;!core.alive(es.entities,seat) {core.destroy(es,core.entity_at(bodies,row))}
    }
}

@(params)
Spawn_Placement :: struct {
    spawner:scene.Spawner,
    placer:core.Placer,
    points:^core.Table(Spawn_Point,.Read),
    origin:core.Ref(scene.Play_Origin),
    at_origin:^Spawned_At_Origin,
}

// Before driving in the tick (input_drive), which gives the bodies that
// appear to their seats in the same tick.
@(step="fixed",stage="input",after="input_seats")
spawn_step :: proc(
    placement:Spawn_Placement,free:core.Ref(cam.Free_Camera),bodies:^core.Table(Seat_Body),
    seats:^core.Table(input.Seat,.Read),state:core.Ref(input.Seats),driving:^input.Seat_Requests,
    requests:^Spawn_Requests,spawning:^Spawning,settings:core.Ref(Spawn_Settings),
    network:core.Ref(core.Network),time:core.Time,
) {
    a:=Apply{commands=placement.spawner.commands,assets=placement.spawner.assets,bodies=bodies,seats=seats,state=state,points=placement.points,placer=placement.placer,driving=driving,spawning=spawning,at_origin=placement.at_origin,problems=placement.spawner.problems}
    if settings.ptr!=nil {a.settings=settings.ptr^}
    if placement.origin.ptr!=nil {a.origin=placement.origin.ptr^}
    client:=network.role==.Client
    core.queue_serve(&requests.queue,core.QUEUE_FIRST_ROOM,placement.spawner.problems,"spawn.requests","spawn requests","the spawn request capacity")
    for request in core.take(&requests.queue) {
        switch request.kind {
        case .Spawn:
            if client {
                core.report(placement.spawner.problems,request.seat,"spawn.client_spawn","a client asked to spawn a body for this seat: in a network game the server gives bodies; ask on the server, or give Spawn_Settings.prefab the body of the players")
            } else {spawn_body(&a,request)}
        case .Respawn:
            respawn_body(&a,request)
        }
    }
    if client || !core.due(time,spawning.retry_after) || !prefab_found(&a) {return}
    for row in 0..<core.count(seats) {
        seat:=core.entity_at(seats,row)
        // The camera player 1 flies without a body is not one.
        if body:=input.body_of(seats,seat);body!=core.NONE && body!=free.entity {continue}
        given:=false
        for other in a.given[:a.given_count] {given ||= other==seat}
        if given {continue}
        if !spawn_body(&a,{kind=.Spawn,seat=seat}) {
            spawning.retry_after=core.deadline(time,SPAWN_RETRY)
            return
        }
    }
}

// Whether a seat can be given a body without naming its prefab: the project
// names one, or a point of the players does.
@(private)
prefab_found :: proc(a:^Apply) -> bool {
    if a.settings.prefab!={} {return true}
    for point in a.points.values[:core.count(a.points)] {
        if point.players && point.prefab!={} {return true}
    }
    return false
}

@(private)
next_point :: proc(points:^core.Table(Spawn_Point,.Read),next:^u32,players,needs_prefab:bool) -> core.Entity {
    count:=core.count(points)
    for i in 0..<count {
        row:=int((next^+u32(i))%u32(count))
        candidate:=points.values[row]
        if candidate.players!=players || needs_prefab && candidate.prefab=={} {continue}
        next^=u32(row+1)
        return core.entity_at(points,row)
    }
    return core.NONE
}

// The opening draw precedes input_seats and spawn_step. Preview the same
// round-robin without advancing it or creating bodies before a fixed tick.
@(step="frame",loops="game",before="scene_sources")
spawn_opening :: proc(
    app:^host.App,frame:core.Ref(core.Frame_Input),network:core.Ref(core.Network),run:core.Ref(input.Run_Players),
    free:core.Ref(cam.Free_Camera),seats:^core.Table(input.Seat,.Read),points:^core.Table(Spawn_Point,.Read),
    transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    spawning:core.Ref(Spawning),settings:core.Ref(Spawn_Settings),origin:core.Ref(scene.Play_Origin),
    opening:^scene.Opening_Sources,
) {
    opening.count=0
    if !frame.awaiting_view || network.role!=.Standalone {return}
    needs_prefab:=settings.prefab=={}
    if needs_prefab && core.count(points)==0 {return}
    next:=spawning.next[1]
    count:=run.count
    if count==0 && app!=nil {count=app.launch.players}
    count=clamp(count,1,input.LOCAL_CAPACITY)
    for slot in 0..<count {
        if body:=input.body_of(seats,input.local_seat(seats,slot));body!=core.NONE && body!=free.entity {continue}
        asked:=slot==0 && origin.asked && !spawning.asked_given
        point:=core.NONE
        if !asked || needs_prefab {point=next_point(points,&next,true,needs_prefab)}
        if asked || point==core.NONE {
            if !origin.set || needs_prefab && point==core.NONE {continue}
            opening.positions[opening.count]=origin.position
        } else {
            at,placed:=core.world_of(transforms,parents,point)
            if !placed {continue}
            opening.positions[opening.count]=at.position
        }
        opening.count+=1
    }
}

// The point asked for, or else the next one in turn of the players' or of
// the game's that has what is needed; without one it is a problem of subject.
@(private)
spawn_pick :: proc(a:^Apply,subject,asked:core.Entity,players,needs_prefab:bool) -> (point:core.Entity,ok:bool) {
    if asked!=core.NONE {
        if !core.has(a.points,asked) {
            core.report(a.problems,subject,"spawn.not_a_point","entity 0x%016x was asked as a spawn point and has no Spawn_Point; give it one, or ask for no point to take the next one in turn",u64(asked))
            return
        }
        return asked,true
    }
    if e:=next_point(a.points,&a.spawning.next[int(players)],players,needs_prefab);e!=core.NONE {return e,true}
    // In the Play of the editor a player's body without a point appears at its camera.
    if players && a.origin.set {return core.NONE,true}
    switch {
    case !players:
        core.report(a.problems,subject,"spawn.no_spawn_point","no Spawn_Point with players off%s is there for the game to spawn at; add one, or ask for a point",needs_prefab?" and a prefab":"")
    case needs_prefab:
        core.report(a.problems,subject,"spawn.no_spawn_point","no Spawn_Point with players on has a prefab to spawn for this seat; turn on players of a Spawn_Point with a prefab, give Spawn_Settings.prefab the body of the project, or spawn with a prefab")
    case:
        core.report(a.problems,subject,"spawn.no_spawn_point","the scene has no Spawn_Point with players on to place this body at; add one, or turn on players of one")
    }
    return
}

// Where a point is in the world, from the locals: a point of a scene that
// loaded in this frame has no world transform yet.
@(private)
spawn_place :: proc(a:^Apply,point:core.Entity) -> (placed:mm.Transform,ok:bool) {
    placed,ok=core.world_of(a.placer.transforms,a.placer.parents,point)
    if !ok {core.report(a.problems,point,"spawn.spawn_point_place","this Spawn_Point or a parent of it has no Transform, so bodies have no place to appear at; give them one")}
    return
}

// A body appears at a point, and the seat of the request drives it in the same tick.
@(private)
spawn_body :: proc(a:^Apply,r:Spawn_Request) -> bool {
    if r.seat!=core.NONE && a.given_count>=SPAWN_CAPACITY {
        core.report(a.problems,r.seat,"spawn.spawns_full","no body was spawned for this seat: %d bodies for seats were spawned in this tick, as many as fit; spawn fewer in one tick",SPAWN_CAPACITY)
        return false
    }
    point,asked:=spawn_where(a,r) or_return
    path:=r.path
    prefab:base.Asset_Id
    if path[0]==0 {
        if point!=core.NONE {prefab=core.at(a.points,core.row_of(a.points,point)).prefab}
        if prefab=={} && r.seat!=core.NONE {prefab=a.settings.prefab}
        if prefab=={} {
            core.report(a.problems,point!=core.NONE?point:r.seat,"spawn.no_prefab","a body was asked without a prefab where no point has one; give the point a prefab, Spawn_Settings.prefab the body of the project, or spawn with one")
            return false
        }
    }
    placed:=mm.Transform{a.origin.position,a.origin.rotation,{1,1,1}}
    if point!=core.NONE && !asked {placed=spawn_place(a,point) or_return}
    spawner:=scene.Spawner{a.commands,a.assets,a.problems}
    // A body for a seat goes with it and is no part of the world to keep; one for the game has its Id.
    seat_body:=r.seat!=core.NONE
    at:=core.Transform{placed.position,placed.rotation,{1,1,1}}
    root:=path[0]==0?scene.spawn(spawner,prefab,at,transient=seat_body):scene.spawn(spawner,base.text_get(path[:]),at,transient=seat_body)
    if root==core.NONE {return false}
    if asked || point==core.NONE {core.push(&a.at_origin.queue,root)}
    if asked {a.spawning.asked_given=true}
    if r.seat!=core.NONE {
        a.given[a.given_count]=r.seat
        a.given_count+=1
        input.drive(a.driving,r.seat,root)
        core.add(a.bodies,root,Seat_Body{r.seat})
    }
    return true
}

@(private)
respawn_body :: proc(a:^Apply,r:Spawn_Request) -> bool {
    point:=spawn_pick(a,r.entity,r.point,input.seat_of(a.state,r.entity)!=core.NONE,false) or_return
    placed:=mm.Transform{a.origin.position,a.origin.rotation,{1,1,1}}
    if point!=core.NONE {placed=spawn_place(a,point) or_return}
    if !core.place(a.placer,r.entity,placed.position,placed.rotation,at_rest=true) {
        core.report(a.problems,r.entity,"spawn.respawn_place","this body could not be placed at Spawn_Point 0x%016x: it has no Transform, or a parent of it has a scale of zero; give it a Transform and its parents a scale",u64(point))
        return false
    }
    if point==core.NONE {core.push(&a.at_origin.queue,r.entity)}
    return true
}

// The point of a request (spawn_pick), and whether its body appears instead
// where the Play of the editor asked: once, for player 1, the body the scene
// gives it there (the point only lends its prefab; none with a prefab of its own).
@(private)
spawn_where :: proc(a:^Apply,r:Spawn_Request) -> (point:core.Entity,asked,ok:bool) {
    needs_prefab:=r.path[0]==0 && (r.seat==core.NONE || a.settings.prefab=={})
    if a.origin.asked && !a.spawning.asked_given && r.point==core.NONE && seat_first(a.seats,r.seat) {
        if !needs_prefab {return core.NONE,true,true}
        point,ok=spawn_pick(a,r.seat,core.NONE,true,true)
        return point,true,ok
    }
    point,ok=spawn_pick(a,r.seat,r.point,r.seat!=core.NONE,needs_prefab)
    return
}

// Player 1 of this machine.
@(private)
seat_first :: proc(seats:^core.Table(input.Seat,$A),seat:core.Entity) -> bool {
    s,ok:=core.get(seats,seat)
    return ok && input.seat_local(s) && s.slot==0
}
