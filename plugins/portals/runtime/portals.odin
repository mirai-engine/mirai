package portals

import inp "mirai:engine/input"
import "core:math"
import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import phys "plugins:physics/runtime"
import mm "mirai:std/math"

// Portals: an opening that shows another place of the scene and leads to it.
// What is in front of a portal continues behind its exit, turned around, so
// two portals that name each other join two places as a door joins two rooms.
// A mirror is a portal whose exit is its own plane: what is in front of it
// continues behind it, reflected. The other side is drawn as a nested view
// of each view that sees the opening, rays that go into it go on from the
// exit, and the lights behind a portal reach this side through it (gpu.odin).
// What has a Traveler goes through a portal; nothing goes through a mirror.
// A world has as many portals as it wants: each frame draws the PORTAL_CAPACITY
// that matter most to its views, and each tick opens the walls of those nearest
// to its travelers. A portal whose exit is in a section that is not loaded and
// on leads nowhere: its wall is whole, nothing is seen in it nor goes through.

PORTAL_CAPACITY :: 16 // drawn in a frame, and open to the physics in a tick

@(component,description="An opening that shows the place of another entity and leads to it, or a mirror. It is the unit square of this entity seen from its +Z; its scale is its size.")
Portal :: struct {
    exit:core.Entity,    // what is in front of this portal continues behind that entity: a portal that leads back, or any entity
    mirror:bool,         // what is in front continues behind its own plane, reflected, and exit is not read
    ellipse:bool,        // the opening is the ellipse inside the square
    layers:u32,          // the layers of meshes seen through it; 0: every one
    wall:core.Entity,    // the collider the opening is cut into while it leads somewhere; NONE: the only static one whose face it lies on, or it stands free
    exit_section:core.Entity, // the Scene_Reference whose section holds the exit, or the ground around it: the portal leads nowhere until that section is loaded and on; NONE: it waits for its exit, whose section preload keeps
    preload:f32 `mirai:"min=0,unit=m"`, // while a Traveler is this near, exit_section and what surrounds the exit stream in, as around a Streaming_Source; 0: nothing loads ahead
}

// The entity has to be a body or a character of the physics: it is carried by a request to them.
@(component,description="Goes through the portals its point crosses, with its velocity and what hangs from it.")
Traveler :: struct {
    point:[3]f32 `mirai:"unit=m"`, // in the space of the entity: what has to cross the opening; the eyes of who looks through them
}

// What a portal keeps loaded holds a Streaming_Source of the portals: it goes
// with the last traveler near one that leads there.
@(component,description="Kept loaded by the portals that lead here while a traveler is near one of them.")
Portal_Preload :: struct {}

Crossing :: struct {
    who,portal:core.Entity,
    turn:mm.Quat, // how the portal turned what went through it
}

// Who goes through a portal in this tick. Whoever keeps a direction of its
// own for a traveler, as where it looks, turns it by `turn`.
@(storage)
Portal_Crossings :: struct {
    using queue:core.Events(Crossing),
}

// How near the eye of the view is to the way of the traveler it looks through the eyes of.
RIDE_DISTANCE :: 0.25
// How far from where a portal takes its last eye a view can be and still have been taken there by it: what it moves in a frame.
CARRY_REACH :: 2
// s: the time a view takes to right a turn or a step that a portal gave it beyond what it would see by moving through it, by a factor of e.
RIGHTING_TIME :: 0.12

// Where the last frame was seen from, and what the view still keeps of the
// last crossing that turned or moved it other than the portal carried it. Of
// the host: a world that goes back some ticks does not take what was drawn
// with it.
@(storage,life="host")
Portal_View :: struct {
    eye:[3]f32,
    rotation:mm.Quat,
    seen:bool,
    righting:mm.Quat, // turns the view as it is drawn; identity when it is upright again
    shift:[3]f32,     // m, moves it
    crossed:u64,      // tick of the last crossing taken
}

PORTAL_VIEW_DEFAULT :: Portal_View{rotation=1,righting=1}

// The rigid transform that carries what is in front of a portal to behind its
// exit, turned around its vertical: who walks in through one walks out of the other.
through_of :: proc "contextless" (entrance,exit:mm.Transform) -> mm.Transform {
    rotation:=linalg.normalize(exit.rotation*mm.quat_axis_angle({0,1,0},math.PI)*conj(entrance.rotation))
    return {exit.position-mm.quat_rotate(rotation,entrance.position),rotation,{1,1,1}}
}

// Whether the way from a to b goes into the opening of a portal from its
// front, and after which share of it.
crosses :: proc "contextless" (portal:mm.Transform,ellipse:bool,a,b:[3]f32) -> (share:f32,ok:bool) {
    inverse:=conj(portal.rotation)
    from,to:=mm.quat_rotate(inverse,a-portal.position),mm.quat_rotate(inverse,b-portal.position)
    if !(from.z>=0 && to.z<0) {return}
    size:=[2]f32{abs(portal.scale.x),abs(portal.scale.y)}
    if size.x<1e-6 || size.y<1e-6 {return}
    share=from.z/(from.z-to.z)
    at:=(from.xy+(to.xy-from.xy)*share)/size
    if ellipse {return share,linalg.dot(at,at)<=0.25}
    return share,abs(at.x)<=0.5 && abs(at.y)<=0.5
}

// The transform that mirrors the world in a plane: xyz its unit normal, w its offset.
reflection :: proc "contextless" (plane:[4]f32) -> (m:mm.Mat4) {
    m=1
    for row in 0..<3 {
        for column in 0..<3 {m[row,column]-=2*plane[row]*plane[column]}
        m[row,3]=-2*plane.w*plane[row]
    }
    return
}

// Where a portal that is no mirror leads: its exit, once it is placed and, with
// an exit_section, once that section is loaded and on.
portal_exit :: proc(portal:Portal,worlds:^core.Table(core.World_Transform,$A),sections:^core.Table(scene.Scene_Reference,.Read)) -> (exit:core.World_Transform,ok:bool) {
    if portal.mirror {return}
    if portal.exit_section!=core.NONE {
        if sections==nil {return}
        section:=core.get(sections,portal.exit_section) or_return
        if scene.section_state(section)!=.Active || section.scene=={} || section.loaded!=section.scene || section.held {return}
    }
    return core.get(worlds,portal.exit)
}

// The section a portal leads into: the one it names or, without one, the nearest its exit hangs from, on or
// off, unless the portal is in it too. NONE for an exit of the root, or not loaded.
exit_section_of :: proc "contextless" (entity:core.Entity,portal:Portal,sections:^core.Table(scene.Scene_Reference,.Read),hierarchy:core.Ref(core.Hierarchy)) -> core.Entity {
    if portal.exit_section!=core.NONE || portal.mirror || sections==nil {return portal.exit_section}
    rows:=core.raw(sections)
    for section:=portal.exit;section!=core.NONE;section=core.parent_of(hierarchy,section) {
        if core.raw_row(rows,section)<0 {continue}
        for at:=entity;at!=core.NONE;at=core.parent_of(hierarchy,at) {
            if at==section {return core.NONE}
        }
        return section
    }
    return core.NONE
}

// How far a point is from the square of an opening, squared.
opening_distance2 :: proc "contextless" (portal:mm.Transform,p:[3]f32) -> f32 {
    local:=mm.quat_rotate(conj(portal.rotation),p-portal.position)
    half:=0.5*[2]f32{abs(portal.scale.x),abs(portal.scale.y)}
    return linalg.length2(local-[3]f32{clamp(local.x,-half.x,half.x),clamp(local.y,-half.y,half.y),0})
}

// The rows that rank first of any number of them, the first one first: those
// not behind before those behind, then the nearest, then the order they came in.
Ranked :: struct {row:int,distance2:f32,behind:bool}
Ranking :: struct {
    items:[PORTAL_CAPACITY]Ranked,
    count:int,
}

ranking_add :: proc "contextless" (r:^Ranking,one:Ranked) {
    at:=r.count
    for at>0 {
        before:=r.items[at-1]
        if before.behind==one.behind?before.distance2<=one.distance2:one.behind {break}
        at-=1
    }
    if at>=len(r.items) {return}
    r.count=min(r.count+1,len(r.items))
    copy(r.items[at+1:r.count],r.items[at:])
    r.items[at]=one
}

// The portals that lead somewhere, the nearest to any traveler first, wherever
// the cameras are: a server ranks them as every client does. A traveler that a
// portal carries in this tick counts also from where it lands.
portals_nearest :: proc(portals:^core.Table(Portal,.Read),travelers:^core.Table(Traveler,.Read),worlds:^core.Table(core.World_Transform,.Read),sections:^core.Table(scene.Scene_Reference,.Read),crossings:[]Crossing) -> (r:Ranking) {
    for row in 0..<core.count(portals) {
        placed:=core.get(worlds,core.entity_at(portals,row)) or_continue
        _=portal_exit(core.at(portals,row),worlds,sections) or_continue
        nearest:=max(f32)
        for t in 0..<core.count(travelers) {
            who:=core.entity_at(travelers,t)
            world:=core.get(worlds,who) or_continue
            point:=mm.transform_point(world.transform,core.at(travelers,t).point)
            nearest=min(nearest,opening_distance2(placed.transform,point))
            for crossing in crossings {
                if crossing.who!=who {continue}
                entrance:=core.get(worlds,crossing.portal) or_continue
                config:=core.get(portals,crossing.portal) or_continue
                exit:=portal_exit(config,worlds,sections) or_continue
                nearest=min(nearest,opening_distance2(placed.transform,mm.transform_point(through_of(entrance.transform,exit.transform),point)))
            }
        }
        ranking_add(&r,{row=row,distance2=nearest})
    }
    return
}

// Whether a traveler of this end is near enough to a portal for what is behind
// it to load, or, loaded already, to stay.
@(private)
portal_preloads :: proc(portal:Portal,placed:mm.Transform,travelers:^core.Table(Traveler,.Read),worlds:^core.Table(core.World_Transform,.Read),remotes:^core.Table(core.Remote,.Read),loaded:bool) -> bool {
    if portal.mirror || !(portal.preload>0) {return false}
    reach:=portal.preload*(loaded?scene.RESIDENT_KEEP:1)
    for t in 0..<core.count(travelers) {
        who:=core.entity_at(travelers,t)
        // Each end streams for the travelers it moves.
        if !core.owned(remotes,who) {continue}
        world:=core.get(worlds,who) or_continue
        if opening_distance2(placed,mm.transform_point(world.transform,core.at(travelers,t).point))<=reach*reach {return true}
    }
    return false
}

// What is behind a portal is there before a traveler reaches it: a
// Streaming_Source on its section (exit_section_of), which loads it, and on its exit once it
// is placed, which loads the terrain and the foliage around it. A
// Streaming_Source of the game on either is left as it is. An exit inside a
// section names none until the section loads (scene.Unresolved_References).
@(step="fixed",loops="game",stage="input",stale="World_Transform")
portals_preload :: proc(
    portals:^core.Table(Portal,.Read),travelers:^core.Table(Traveler,.Read),worlds:^core.Table(core.World_Transform,.Read),
    remotes:^core.Table(core.Remote,.Read),sources:^core.Table(scene.Streaming_Source),preloads:^core.Table(Portal_Preload),
    sections:^core.Table(scene.Scene_Reference,.Read),hierarchy:core.Ref(core.Hierarchy),
) {
    for row in 0..<core.count(portals) {
        portal:=core.at(portals,row)
        placed:=core.get(worlds,core.entity_at(portals,row)) or_continue
        if !portal_preloads(portal,placed.transform,travelers,worlds,remotes,false) {continue}
        for target in ([2]core.Entity{exit_section_of(core.entity_at(portals,row),portal,sections,hierarchy),portal.exit}) {
            if !core.has(worlds,target) || core.raw_row(core.raw(sources),target)>=0 {continue}
            core.add(sources,target,scene.Streaming_Source{})
            core.add(preloads,target,Portal_Preload{})
        }
    }
    for held:=core.count(preloads)-1;held>=0;held-=1 {
        target:=core.entity_at(preloads,held)
        wanted:=false
        for row in 0..<core.count(portals) {
            portal:=core.at(portals,row)
            if portal.exit!=target && exit_section_of(core.entity_at(portals,row),portal,sections,hierarchy)!=target {continue}
            placed:=core.get(worlds,core.entity_at(portals,row)) or_continue
            if portal_preloads(portal,placed.transform,travelers,worlds,remotes,true) {wanted=true;break}
        }
        if wanted {continue}
        core.remove(sources,target)
        core.remove(preloads,target)
    }
}

// The portal that leads somewhere the way from a to b goes into first, where
// it is, what it carries by and after which share of the way. Mirrors carry
// nothing, nor, without sections, a portal with an exit_section.
portal_way :: proc(portals:^core.Table(Portal,$A),worlds:^core.Table(core.World_Transform,$B),a,b:[3]f32,sections:^core.Table(scene.Scene_Reference,.Read)=nil) -> (portal:core.Entity,entrance,through:mm.Transform,share:f32,found:bool) {
    share=2
    openings:=core.join(portals,worlds)
    for e,config,placed in core.each_joined(&openings) {
        exit:=portal_exit(config,worlds,sections) or_continue
        at,crossed:=crosses(placed.transform,config.ellipse,a,b)
        if !crossed || at>=share {continue}
        portal,entrance,through,share,found=e,placed.transform,through_of(placed.transform,exit.transform),at,true
    }
    return
}

// A traveler whose point went into a portal in the last tick comes out of its
// exit in this one. The crossing is known before the physics of the tick and
// before the game reads its input, so both act on it in the same tick; the
// frames in between are seen through the portal by portals_view. The
// teleport of the physics is a jump: the traveler is drawn as coming from
// behind the exit, and its next way does not start at the entrance. A
// traveler this end drives looks where the portal turned its look, also out
// of a floor.
@(step="fixed",loops="game",stage="input",before="camera_drive",stale="Character_State World_Transform")
portals_travel :: proc(
    portals:^core.Table(Portal,.Read),travelers:^core.Table(Traveler,.Read),worlds:^core.Table(core.World_Transform,.Read),
    motions:^core.Table(core.Motion,.Read),characters:^core.Table(phys.Character_State,.Read),
    colliders:^core.Table(phys.Collider,.Read),moves:^core.Table(inp.Move_Input),remotes:^core.Table(core.Remote,.Read),
    placer:core.Placer,crossings:^Portal_Crossings,sections:^core.Table(scene.Scene_Reference,.Read),
) {
    if core.count(portals)==0 {return}
    // Only the physics carries an entity: one it does not move stays where it is.
    carried:=core.join(travelers,worlds,motions)
    for e,traveler,world,_ in core.each_joined(&carried) {
        if world.previous==world.transform {continue}
        walking:=core.has(characters,e)
        point:=traveler.point
        portal,_,through,_,found:=portal_way(portals,worlds,mm.transform_point(world.previous,point),mm.transform_point(world.transform,point),sections)
        if !found {continue}
        if !walking {
            core.place(placer,e,mm.transform_point(through,world.position),through.rotation*world.rotation,turn=through.rotation)
        } else {
            config,_:=core.get(portals,portal)
            exit,_:=core.get(worlds,config.exit)
            capsule,_:=core.get(colliders,e)
            look:=mm.quat_forward(world.rotation)
            if move,driven:=core.get(moves,e);driven {look=mm.quat_forward(mm.quat_from_euler({move.look_pitch,move.look_yaw,0}))}
            feet,yaw:=character_through(through,exit.transform,world.transform,point,look,capsule)
            core.place(placer,e,feet,mm.quat_axis_angle({0,1,0},yaw),turn=through.rotation)
        }
        if move:=core.edit(moves,e);move!=nil && core.owned(remotes,e) {look_through(move,through.rotation)}
        core.push(&crossings.queue,Crossing{who=e,portal=portal,turn=through.rotation})
    }
}

// The look of a Move_Input turned by a portal. A look the portal turned
// upright faces the way it carries what falls in: out of its exit.
@(private)
look_through :: proc "contextless" (move:^inp.Move_Input,turn:mm.Quat) {
    PITCH_LIMIT :: 89*mm.RAD_PER_DEG
    aim:=mm.quat_rotate(turn,mm.quat_forward(mm.quat_from_euler({move.look_pitch,move.look_yaw,0})))
    facing:=linalg.length2(aim.xz)>0.1?aim:mm.quat_rotate(turn,[3]f32{0,-1,0})
    if linalg.length2(facing.xz)>1e-6 {move.look_yaw=mm.yaw_of_direction(facing)}
    move.look_pitch=clamp(math.asin(clamp(aim.y,-1,1)),-PITCH_LIMIT,PITCH_LIMIT)
}

// Where a character that a portal carries comes out: it stays upright, with
// its point where the portal takes it and turned to where the portal turns
// its look, a yaw (-Z at 0) that its body faces. A portal that turns
// it about another axis than the vertical, as one in the floor to one in a
// wall, puts its capsule wholly in front of the exit and no lower than its
// opening.
character_through :: proc "contextless" (through,exit,placed:mm.Transform,point,look:[3]f32,capsule:phys.Collider) -> (feet:[3]f32,yaw:f32) {
    UP :: [3]f32{0,1,0}
    // A look the portal turns upright faces the way the portal carries what falls into it: out of its exit.
    turned:=mm.quat_rotate(through.rotation,look)
    if linalg.length2(turned.xz)<0.1 {turned=mm.quat_rotate(through.rotation,-UP)}
    if linalg.length2(turned.xz)<0.1 {turned=mm.quat_rotate(through.rotation,mm.quat_forward(placed.rotation))}
    yaw=linalg.length2(turned.xz)>1e-8?mm.yaw_of_direction(turned):0
    upright:=mm.quat_axis_angle(UP,yaw)
    feet=mm.transform_point(through,mm.transform_point(placed,point))-mm.quat_rotate(upright,point*placed.scale)
    if linalg.dot(mm.quat_rotate(through.rotation,UP),UP)>0.999 {return}
    MARGIN :: 0.02
    normal:=mm.quat_rotate(exit.rotation,[3]f32{0,0,1})
    if abs(normal.y)<0.7 {
        bottom:=max(f32)
        for i in 0..<4 {
            corner:=exit.position+mm.quat_rotate(exit.rotation,[3]f32{(i&1!=0?0.5:-0.5)*abs(exit.scale.x),(i&2!=0?0.5:-0.5)*abs(exit.scale.y),0})
            bottom=min(bottom,corner.y)
        }
        feet.y=max(feet.y,bottom+MARGIN)
    }
    scale:=[3]f32{abs(placed.scale.x),abs(placed.scale.y),abs(placed.scale.z)}
    radius,half:=capsule.size.x*max(scale.x,scale.z),capsule.size.y*scale.y
    center:=feet+mm.quat_rotate(upright,capsule.center*scale)
    lowest:=min(linalg.dot(center-UP*half-exit.position,normal),linalg.dot(center+UP*half-exit.position,normal))-radius
    if lowest<MARGIN {feet+=normal*(MARGIN-lowest)}
    return
}

// How far p is from the way from a to b, squared.
@(private)
way_distance2 :: proc "contextless" (p,a,b:[3]f32) -> f32 {
    along:=b-a
    length2:=linalg.length2(along)
    share:=length2>1e-12?clamp(linalg.dot(p-a,along)/length2,0,1):0
    return linalg.length2(p-(a+along*share))
}

// The view of a traveler that already went into a portal, in the frames
// before the tick that carries it, is seen from where it will be; and a view
// that a portal took to its other side says how: through its opening, which
// keeps the history of its image, or around it, which starts it again.
// A traveler that comes out upright where the portal would have turned it
// (out of a floor into a wall), or a step away from where it would have put
// it, is seen first where the portal took the last frame, and the view rights
// itself from there in RIGHTING_TIME.
@(step="late",loops="game",stage="end",after="camera_view")
portals_view :: proc(
    portals:^core.Table(Portal,.Read),travelers:^core.Table(Traveler,.Read),worlds:^core.Table(core.World_Transform,.Read),
    crossings:core.Ref(Portal_Crossings),last:^Portal_View,view:^core.View,time:core.Time,frame:core.Frame_Time,
    sections:^core.Table(scene.Scene_Reference,.Read),
) {
    view.carried,view.ahead={},{}
    if last.righting==0 {last.righting=1}
    if core.count(portals)==0 {
        last.eye,last.rotation,last.seen,last.righting,last.shift=view.position,view.rotation,true,1,{}
        return
    }
    placed:=core.join(travelers,worlds)
    for _,traveler,world in core.each_joined(&placed) {
        if world.previous==world.transform {continue}
        point:=traveler.point
        a,b:=mm.transform_point(world.previous,point),mm.transform_point(world.transform,point)
        // The view looks through the eyes of the traveler whose way it is on.
        if way_distance2(view.position,a,b)>RIDE_DISTANCE*RIDE_DISTANCE {continue}
        _,entrance,through,_,found:=portal_way(portals,worlds,a,b,sections)
        // Its eye is on or behind the opening already: it sees what it will see from there.
        if !found || mm.quat_rotate(conj(entrance.rotation),view.position-entrance.position).z>0 {continue}
        view.position=mm.transform_point(through,view.position)
        view.rotation=linalg.normalize(through.rotation*view.rotation)
        view.ahead=mm.transform_matrix(through)
        break
    }
    keep:=math.exp(-max(frame.dt,0)/RIGHTING_TIME)
    last.righting=linalg.normalize(mm.quat_nlerp(1,last.righting,keep))
    last.shift*=keep
    carried:=false
    if last.seen && time.tick!=last.crossed {
        for crossing in crossings.items {
            world,placed:=core.get(worlds,crossing.who)
            traveler,travels:=core.get(travelers,crossing.who)
            config,is_portal:=core.get(portals,crossing.portal)
            entrance,opened:=core.get(worlds,crossing.portal)
            exit,has_exit:=core.get(worlds,config.exit)
            if !placed || !travels || !is_portal || !opened || !has_exit {continue}
            // The view looks through the eyes of the traveler that came out.
            if linalg.length2(view.position-mm.transform_point(world.transform,traveler.point))>1 {continue}
            expected_position,expected_rotation:=last.eye,last.rotation
            // The last frame was still in front of the entrance: the portal carries it, and its history.
            through:=through_of(entrance.transform,exit.transform)
            if linalg.length2(view.position-mm.transform_point(through,last.eye))<linalg.length2(view.position-last.eye) {
                expected_position,expected_rotation=mm.transform_point(through,last.eye),through.rotation*last.rotation
                view.carried=mm.transform_matrix(through)
                carried=true
            }
            if linalg.dot(mm.quat_rotate(through.rotation,[3]f32{0,1,0}),[3]f32{0,1,0})>0.999 {
                last.righting=1
                last.shift={}
            } else {
                last.righting=linalg.normalize(expected_rotation*conj(view.rotation))
                if last.righting.w<0 {last.righting=-last.righting}
                last.shift=expected_position-view.position
            }
            last.crossed=time.tick
            break
        }
    }
    view.rotation=linalg.normalize(last.righting*view.rotation)
    view.position+=last.shift
    if last.seen && !carried {
        stayed:=linalg.length2(view.position-last.eye)
        for row in 0..<core.count(portals) {
            config:=core.at(portals,row)
            entrance,placed:=core.get(worlds,core.entity_at(portals,row))
            exit,has_exit:=portal_exit(config,worlds,sections)
            if !placed || !has_exit {continue}
            // The view is where the portal takes its last eye, and not near that eye.
            through:=through_of(entrance.transform,exit.transform)
            taken:=linalg.length2(view.position-mm.transform_point(through,last.eye))
            if taken>=stayed || taken>=CARRY_REACH*CARRY_REACH {continue}
            before:=mm.quat_rotate(conj(through.rotation),view.position-through.position)
            if _,passed:=crosses(entrance.transform,config.ellipse,last.eye,before);passed {
                view.carried=mm.transform_matrix(through)
            } else {
                view.cut=true
            }
            break
        }
    }
    last.eye,last.rotation,last.seen=view.position,view.rotation,true
}
