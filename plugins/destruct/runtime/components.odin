package destruct

import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:std/base"

// Destruction as a game declares it. An entity with Mesh_Renderer and
// Destructible is fractured when the game starts simulating it: one convex
// piece per site, joined to its neighbours. Contacts and the game damage it;
// the pieces that come loose become bodies of the simulation. The pieces are
// data of the simulation, not entities: once the destructible is broken this
// library draws each piece where its body is, and gives each body that came
// off, debris aside, an entity of its own at its center of mass.
//
// Damage is a speed, so it does not depend on mass: a bond breaks when the
// speed change it is asked to carry reaches strength. A contact strains the
// piece it hits by how much faster than min_impact_speed it came in; a cup and
// a block of stone made of as many pieces break alike when they fall from the
// same height.

Destruct_Pattern :: enum u8 {
    Uniform,   // sites spread evenly in the bounds of the mesh
    Clustered, // gathered around a few centers
    Radial,    // around the center of the bounds, denser towards it
}

Fracture_Kind :: phys.Break_Kind
Piece_Info :: phys.Piece_Info
Piece_Flags :: phys.Piece_Flags
Piece_Flag :: phys.Piece_Flag
Group_Pose :: phys.Breakable_Pose

// The mesh must be closed. Its pieces replace the Collider of the entity, of
// any kind, and take its surface and collision (none: COLLIDER_DEFAULT); they
// move as its Rigid_Body says (none: dynamic): of a kinematic or static one
// the body it is made as is alike, and every piece falls with its
// gravity_scale. Physics moves it as a body: physics.move_kinematic moves a
// kinematic one.
@(component)
Destructible :: struct {
    fracture:base.Asset_Id `mirai:"kind=.fracture,section=Fracture"`, // authored pieces and bonds; zero: the mesh is cut into pieces
    pieces:u32 `mirai:"min=1"`,
    seed:u64,
    pattern:Destruct_Pattern,
    anchored:bool, // the pieces that reach the base of the mesh, its lowest local Y, are fixed to the world
    strength:f32 `mirai:"min=0,unit=m/s,section=Damage"`, // speed change a bond carries before it breaks
    impact_damage:bool,
    min_impact_speed:f32 `mirai:"min=0,unit=m/s"`, // a contact slower than this does no damage
    brittleness:f32 `mirai:"min=0,max=1"`,        // share of the strain a broken bond had beyond its strength that goes on to its neighbours
    collapse:bool `mirai:"section=Weight"`, // when anchored: it carries its weight, and what loses its support comes down in waves
    debris_lifetime:f32 `mirai:"min=0,unit=s,section=Debris"`, // of the small pieces that come off, which have no entity and touch only static bodies; 0: they stay
    interior:base.Asset_Id `mirai:"kind=.mat,section=Appearance"`, // material of the faces a fracture opens; zero: the one of the first slot
}

DESTRUCTIBLE_DEFAULT :: Destructible{
    pieces=16,seed=1,strength=phys.BREAKABLE_DESC_DEFAULT.strength,impact_damage=phys.BREAKABLE_DESC_DEFAULT.impact_damage,
    min_impact_speed=phys.BREAKABLE_DESC_DEFAULT.min_impact_speed,brittleness=phys.BREAKABLE_DESC_DEFAULT.brittleness,debris_lifetime=8,
}

destructible :: proc "contextless" (pieces:u32=16,anchored:=false,seed:u64=1) -> Destructible {
    d:=DESTRUCTIBLE_DEFAULT
    d.pieces,d.anchored,d.seed=pieces,anchored,seed
    return d
}

// What this library keeps of a destructible. Only it writes it.
@(component,life="runtime")
Destructible_State :: struct {
    handle:phys.Breakable_Handle `mirai:"transient,readonly,hidden"`,
    revision:u32 `mirai:"transient,readonly,hidden"`,         // of the simulation destructible that the groups mirror
    detached:u32 `mirai:"transient,readonly"`,                // pieces that left the body of the entity
    lost_applied:u32 `mirai:"transient,readonly,hidden"`,
    sequence:u32 `mirai:"transient,readonly,hidden"`,         // fracture events applied to it since it was made; a state that broke it counts as one
    passive:bool `mirai:"transient,readonly,hidden"`,           // made on a client: only what the server says damages it
    anchored:bool `mirai:"transient,readonly,hidden"`,          // Destructible.anchored when it was made
    broken:bool `mirai:"transient,readonly"`,                 // drawn piece by piece instead of by its own mesh
    waiting:bool `mirai:"transient,readonly,hidden"`,         // its pieces are being cut
    failed:bool `mirai:"transient,readonly,hidden"`,          // it could not be made: not tried again until what it is made from changes
}

// On the entity this library makes for a body that came off a broken
// destructible, debris aside: it stands at the center of mass of the pieces
// that body had when it came off, with the axes of the destructible, and is a
// proxy of that body in physics, which writes its Transform. It has no mesh:
// the destructible draws its pieces.
@(component,life="runtime",locks="core.Transform")
Destructible_Group :: struct {
    owner:core.Entity `mirai:"transient,readonly"`, // the destructible
    group:u32 `mirai:"transient,readonly"`,         // physics.Piece_Info.group: the same on every end of a network session
}

// What is asked of a destructible, or of one body that broke off it: the event each of its bodies gets.
Destruct_Request :: struct {
    entity:core.Entity,
    using event:phys.Break_Event,
}

// A fracture event applied to a destructible, in the frame of the body it was
// about, so that it applies the same to the same destructible made from the
// same mesh wherever that body is: what another end replays.
Fracture_Record :: struct {
    tick,batch:u32, // of the simulation that applied it: the strains of one tick and batch are replayed at once, as they were applied
    piece:u32,     // place in the list of pieces of one of the body it is about, whose frame point and vector are in; max: the destructible's own body
    kind:Fracture_Kind,
    point,vector:[3]f32,
    radius:f32,
    strain:f32,
    half_extents:[3]f32,
    rotation:quaternion128,
    blend:f32,
}

// A fracture recorded on another end, to apply to a destructible here. check,
// when not zero, is physics.breakable_check after it there: the replays of the
// destructible that follow in the tick wait when it is not the same here. tag
// is of who asked, back in Replayed.
Replay :: struct {
    entity:core.Entity,
    record:Fracture_Record,
    check:u32,
    tag:u64,
}

// The state another end, or another tick, had of a destructible (state_write);
// empty: as created. data is read in the tick it is asked.
State_Replay :: struct {
    entity:core.Entity,
    data:[]u8,
    tag:u64,
}

// Poses of the bodies of a destructible: [first,first+count) of
// Destruct_Requests.pose_values.
Pose_Replay :: struct {
    entity:core.Entity,
    first,count:u32,
    hold:bool,
}

// What damage and slice ask for, and the replays of what other ends or other
// ticks recorded; this library takes them after the step of the tick.
@(storage,queue)
Destruct_Requests :: struct {
    queue:core.Queue(Destruct_Request),
    waiting:core.Queue(Destruct_Request),
    replays:core.Queue(Replay),
    states:core.Queue(State_Replay),
    poses:core.Queue(Pose_Replay),
    pose_values:core.Queue(Group_Pose),
}

replay :: proc(requests:^Destruct_Requests,e:core.Entity,record:Fracture_Record,check:u32=0,tag:u64=0) {
    core.push(&requests.replays,Replay{entity=e,record=record,check=check,tag=tag})
}

// Makes a destructible what a state written of it, or of its equal on another
// end, says, in place: groups it keeps stay where they are, and Destructible_Group
// entities with them. Empty data makes it again as created, in the next tick.
state_replay :: proc(requests:^Destruct_Requests,e:core.Entity,data:[]u8,tag:u64=0) {
    core.push(&requests.states,State_Replay{entity=e,data=data,tag=tag})
}

// Puts the bodies of a destructible where poses (written by poses, blended by
// poses_blend) say, by group, after the states asked in the tick: what plays a
// recording of it back. hold keeps them there, kinematic and at rest, taking no
// hits and not expiring, for the poses of the next ticks to move; a replay
// without hold lets them go with the velocities of its poses.
poses_replay :: proc(requests:^Destruct_Requests,e:core.Entity,poses:[]Group_Pose,hold:=false) {
    core.push(&requests.poses,Pose_Replay{entity=e,first=u32(len(requests.pose_values.items)),count=u32(len(poses)),hold=hold})
    for pose in poses {core.push(&requests.pose_values,pose)}
}

// Damages a destructible, or a body that came off it, around a world point:
// every bond within the radius takes amount (m/s, compare Destructible.strength),
// fading to nothing at the radius; what comes off shares the impulse (N s),
// which may be zero.
damage :: proc(requests:^Destruct_Requests,e:core.Entity,point:[3]f32,radius,amount:f32,impulse:[3]f32={}) {
    core.push(&requests.queue,Destruct_Request{e,{kind=.Damage,region={point=point,radius=radius,blend=radius},vector=impulse,strain=amount}})
}

// damage that breaks nothing yet: the bonds keep the strain, and the next damage breaks them sooner.
weaken :: proc(requests:^Destruct_Requests,e:core.Entity,point:[3]f32,radius,amount:f32) {
    core.push(&requests.queue,Destruct_Request{e,{kind=.Weaken,region={point=point,radius=radius,blend=radius},strain=amount}})
}

// Cuts a destructible by the plane through a world point: the pieces the
// plane crosses become two and the two sides come apart.
slice :: proc(requests:^Destruct_Requests,e:core.Entity,point,normal:[3]f32) {
    core.push(&requests.queue,Destruct_Request{e,{kind=.Slice,region={point=point},vector=normal}})
}

// Takes a body that came off a destructible out of the world, with its pieces. False when e is not the
// entity of one (Destructible_Group).
remove :: proc(requests:^Destruct_Requests,groups:^core.Table(Destructible_Group,$A),e:core.Entity) -> bool {
    if !core.has(groups,e) {return false}
    core.push(&requests.queue,Destruct_Request{e,{kind=.Remove}})
    return true
}

Fracture :: struct {
    entity:core.Entity,
    kind:Fracture_Kind,
    point:[3]f32,   // world
    impulse:[3]f32, // N s; the normal of the plane for a Slice
    pieces:u32,     // that came off with it
}

Applied :: struct {
    entity:core.Entity,
    record:Fracture_Record,
}

// What a replay did: done is false when an event did not apply or did not
// leave the check it named, and when a state waits for the destructible to be
// made again, which the next tick does.
Replayed :: struct {
    entity:core.Entity,
    tag:u64,     // of the replay
    state:bool,  // of a State_Replay
    done:bool,
    failed:bool, // a state that does not apply here: the ends fracture different meshes
    check:u32,   // physics.breakable_check after it
}

// The entity of a group of a broken destructible in a network session, with
// the Id every end draws alike from the Id of the destructible and the group.
Grouped :: struct {
    owner,entity:core.Entity,
    id:base.Entity_Id,
}

// What happened to the destructibles in the tick: pieces that left their
// body, the events applied, in order, what the replays did and the groups made
// with an Id. This library clears it and fills it every tick.
@(storage)
Destruct_Events :: struct {
    fractured:core.Events(Fracture),
    applied:core.Events(Applied),
    replayed:core.Events(Replayed),
    grouped:core.Events(Grouped),
}
