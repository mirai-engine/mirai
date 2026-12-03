package camera

import "mirai:core"
import input "mirai:engine/input"

// A seat whose look is held keeps its camera where it looks: the look action no longer turns the
// look of the body it drives (Eyes, an Orbit that aims) nor an Orbit that turns, and an Orbit does
// not recenter. The look action itself is not blocked, so the game goes on reading it (a reticle
// over the still view, reticle.odin). With move, the body it drives is asked to stay too: its
// move is 0. Released, the look goes on from where it was held, without a jump. What the game
// asks by code (camera_look, input.look_kick, modifiers, shakes) still turns or changes the view.
// Each owner holds one seat until it releases it; the seat is held while any owner holds it.

LOOK_HOLD_CAPACITY :: 64

Look_Hold :: struct {
    owner,seat:core.Entity,
    move:bool, // the body the seat drives stays: its move is 0
    active:bool,
}

// The holds asked, as served at the start of the tick. Loading a scene or a save starts it again:
// the libraries that held a look hold it again.
@(storage)
Look_Holds :: struct {
    holds:[LOOK_HOLD_CAPACITY]Look_Hold,
}

@(storage,queue)
Look_Hold_Requests :: struct {
    using queue:core.Queue(Look_Hold),
}

// Holds the look of seat, and with move what the body it drives does, until owner releases it.
// Asked again by the same owner, it changes what that owner holds.
camera_look_hold :: proc(r:^Look_Hold_Requests,owner,seat:core.Entity,move:=false) {
    core.offer(&r.queue,Look_Hold{owner=owner,seat=seat,move=move,active=true})
}

// What owner held is let go: the look goes on from where it stayed.
camera_look_release :: proc(r:^Look_Hold_Requests,owner:core.Entity) {
    core.offer(&r.queue,Look_Hold{owner=owner})
}

// Whether the look of seat is held, and whether its body stays too.
look_held :: proc "contextless" (holds:core.Ref(Look_Holds),seat:core.Entity) -> (held,move:bool) {
    if holds.ptr==nil || seat==core.NONE {return}
    for item in holds.holds {
        if !item.active || item.seat!=seat {continue}
        held=true
        move=move || item.move
    }
    return
}

// The holds as they were asked, without those of seats or owners that no longer exist: before the
// seats look with their bodies.
@(step="fixed",stage="input",after="camera_select")
camera_look_holds :: proc(es:core.Ref(core.Entities),holds:^Look_Holds,requests:^Look_Hold_Requests,seats:^core.Table(input.Seat,.Read),problems:^core.Problems) {
    core.queue_serve(&requests.queue,core.QUEUE_FIRST_ROOM,problems,"camera.look_holds","look holds","the look hold request capacity")
    for r in core.take(&requests.queue) {
        own,free:^Look_Hold
        for &item in holds.holds {
            if item.active && item.owner==r.owner {own=&item;break}
            if !item.active && free==nil {free=&item}
        }
        if !r.active {
            if own!=nil {own.active=false}
            continue
        }
        if !core.alive(es.ptr,r.seat) || !core.has(seats,r.seat) {
            core.report(problems,r.owner,"camera.look_hold_seat","holding the look of entity 0x%016x was refused: it is not a live Seat; hold the seat of a player",u64(r.seat))
            continue
        }
        if own==nil {own=free}
        if own==nil {
            core.report(problems,r.owner,"camera.look_holds_full","holding a look was refused: %d are held, as many as fit; release the ones no longer needed with camera_look_release",LOOK_HOLD_CAPACITY)
            continue
        }
        own^=r
    }
    for &item in holds.holds {
        if !item.active {continue}
        if !core.alive(es.ptr,item.seat) || item.owner!=core.NONE && !core.alive(es.ptr,item.owner) {item.active=false}
    }
}
