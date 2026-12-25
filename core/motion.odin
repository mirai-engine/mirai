package core

import mm "mirai:std/math"

// How an entity a simulation moves is moving: only the library that
// simulates it writes its row (physics, for its bodies and characters;
// navigation, for its agents without a Character). What a saved game holds is
// applied when the body is made again.
@(component,shared,description="The velocities the simulation gives this entity.")
Motion :: struct {
    linear:[3]f32 `mirai:"readonly,unit=m/s"`,
    angular:[3]f32 `mirai:"readonly,unit=rad/s"`,
    center:[3]f32 `mirai:"transient,readonly,hidden,unit=m"`, // of mass, in the frame of the entity
    island:u32 `mirai:"transient,readonly,hidden"`, // shared this tick with what touches it or is joined to it, awake, while some entity has a Pose_Target; 0: none
    awake:bool `mirai:"transient,readonly"`,
}

// The vertical of an entity its simulation turns, as a character that walks
// around a planet: the +Y of frame is its up, and the yaw of its look
// (input.Move_Input) turns about that up. The frame turns with the up without
// twisting about it, so a look that keeps its yaw keeps heading the same way
// along the ground. Only the library that simulates the entity writes it
// (physics, for its characters), from the state it keeps; without it the up
// is +Y of the world.
@(component,life="runtime",description="The up of this entity and the frame its look turns in, as its simulation turns them.")
Vertical :: struct {
    frame:mm.Quat `mirai:"transient,readonly"`,
    turn:f32 `mirai:"transient,readonly"`, // radians the ground turned it about its up in the last step: whoever writes where it looks (input.Move_Input) adds it
}

// The frame of the vertical of e: the identity without one.
vertical_of :: proc(verticals:^Table(Vertical,$A),e:Entity) -> mm.Quat {
    if verticals!=nil {
        if vertical,ok:=get(verticals,e);ok && vertical.frame!=0 {return vertical.frame}
    }
    return mm.QUAT_IDENTITY
}

// An entity that rides another (input.Mount): it hangs from what carries it
// and moves with it. What simulates it holds it off (physics makes no body of
// it and leaves its Transform to the parents), the network sends no pose of
// it, and hidden stops drawing it with what hangs from it. Only the library
// that seats riders writes it, on every end alike, from the mount that names
// the rider.
@(component,life="runtime",description="This entity rides another and moves with it: its simulation and its pose on the network stay off while it rides.")
Carried :: struct {
    by:Entity `mirai:"transient,readonly"`,   // the mount it rides
    hidden:bool `mirai:"transient,readonly"`, // it is not drawn while it rides
}

// Whether e, or something it hangs from, rides a mount.
carried_under :: proc(carried:^Table(Carried,$A),parents:^Table(Parent,$B),e:Entity) -> bool {
    return carried!=nil && count(carried)>0 && ancestor_with(parents,carried,e)!=NONE
}

// Where another owner of an entity asks its owner to put it (the network,
// for the state of another end). A change of placed asks to put it at the
// pose, with those velocities, at once; a following one heads for the pose
// in each tick besides, pushing what it touches. Whoever owns the Transform
// of the entity takes it at the start of the tick: the library that
// simulates it (physics, for a body), or pose_targets_place for a Transform
// nobody owns.
@(component,life="runtime",description="A pose another owner asks for this entity.")
Pose_Target :: struct {
    follow:bool `mirai:"transient,readonly"`,
    behind:u16 `mirai:"transient,readonly,hidden"`, // ticks the state shown is behind Time.tick (tick_shown)
    placed:u32 `mirai:"transient,readonly,hidden"`, // grows with every place asked
    rest:bool `mirai:"transient,readonly,hidden"`,  // the place asked leaves it at rest
    position:[3]f32 `mirai:"transient,readonly,unit=m"`,
    rotation:mm.Quat `mirai:"transient,readonly"`,
    scale:[3]f32 `mirai:"transient,readonly"`,
    linear:[3]f32 `mirai:"transient,readonly,hidden,unit=m/s"`,
    angular:[3]f32 `mirai:"transient,readonly,hidden,unit=rad/s"`,
}

// The tick of the owner an entity is shown at here: Time.tick, less what another end shows it
// behind. What hangs from an entity shown behind is as far behind as its nearest ancestor that has a
// Pose_Target. What follows a replicated tick (a clip, a sound, a burst) measures from this one, as
// the pose does.
tick_shown :: proc(targets:^Table(Pose_Target,$A),parents:^Table(Parent,$B),e:Entity,time:Time) -> u64 {
    if targets==nil || count(targets)==0 {return time.tick}
    target,_:=get(targets,e if parents==nil else ancestor_with(parents,targets,e))
    return time.tick-min(u64(target.behind),time.tick)
}

@(storage)
Pose_Target_Places :: struct {seen:Seen}

// The pose a target asks of a Transform no component owns, at the start of
// the tick. A rider (Carried) is placed by its mount, not by a target.
@(step="fixed",loops="game",stage="begin")
pose_targets_place :: proc(targets:^Table(Pose_Target,.Read),transforms:^Table(Transform),places:^Pose_Target_Places,carried:^Table(Carried,.Read)) {
    c:=changes(targets,&places.seen)
    for row in each_changed(targets,&c) {
        if carried!=nil && has(carried,entity_at(targets,row)) {continue}
        local:=free(transforms,entity_at(targets,row))
        if local==nil {continue}
        target:=at(targets,row)
        local^={target.position,target.rotation,target.scale}
    }
}
