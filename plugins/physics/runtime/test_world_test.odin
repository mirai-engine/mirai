package physics

import "mirai:core"
import "mirai:host"
import "mirai:std/jobs"
import cam "mirai:engine/camera"
import render "mirai:engine/render"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import sim "plugins:physics/runtime/sim"

// The tables and the storages of a World that physics steps on. The test
// world of a library that uses physics holds them after its header with
// `using physics:physics.Test_Physics` and steps with physics.test_step.
Test_Physics :: struct {
    rigids:core.Table(Rigid_Body),
    colliders:core.Table(Collider),
    characters:core.Table(Character),
    moves:core.Table(Character_Move),
    joints:core.Table(Joint),
    statics:core.Table(render.Mesh_Renderer),
    collider_fields:core.Table(Collider_Field),
    disabled:core.Table(core.Disabled),
    section_held:core.Table(scene.Section_Held),
    parents:core.Table(core.Parent),
    carried:core.Table(core.Carried),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    bodies:core.Table(core.Motion),
    replicas:core.Table(core.Pose_Target),
    character_states:core.Table(Character_State),
    joint_states:core.Table(Joint_State),
    fluids:core.Table(Fluid),
    fluid_properties:core.Table(Fluid_Properties), // what the substances of fluids are, as fluid_media writes it
    fluid_vessels:core.Table(Fluid_Vessel),
    verticals:core.Table(core.Vertical),
    volumes:core.Table(volume.Volume), // where the fluids and the gravities are
    splines:core.Table(volume.Spline),
    // The gravity of the places of the world: a step reads them when its host says fields.
    gravities:core.Table(volume.Gravity),
    worlds:core.Table(core.World_Transform), // of what has a Gravity: the bodies of a test have none
    hierarchy:core.Hierarchy,
    state:Physics_State,
    settings:Physics_Settings,
    collision:Collision_Settings,
    sync_check:core.Sync_Check,
    simulation_hash:core.Simulation_Hash,
    requests:Body_Requests,
    joint_requests:Joint_Requests,
    events:Physics_Events,
}

// What a step of physics takes that the World does not hold: what the
// application holds for it and what the test asks of the step.
// test_host_destroy frees it.
Test_Physics_Host :: struct {
    meshes:Collider_Meshes,
    app:host.App,
    problems:core.Problems,
    gravity:[3]f32, // of its world: none unless a test gives it, or fields does
    fields:bool,    // the gravity of the world is that of its Gravity rows
    whole:bool,     // physics_step gets no hierarchy: every sync goes through every body
}

// A simulation alone, with the capacities of settings: where the test of a library that makes its bodies itself
// makes them, and steps them with simulate. physics_state_free frees it.
test_state_make :: proc(state:^Physics_State,settings:=Physics_Settings{}) -> bool {
    settings:=settings
    job_system:jobs.Job_System
    problems:core.Problems
    return state_make(state,&settings,&job_system,&problems)
}

// A dynamic ball in a simulation alone, which the test of a library throws at what it made there.
test_ball :: proc(state:^Physics_State,position,velocity:[3]f32,radius:f32=0.25,gravity_scale:f32=0,bullet:=true) -> Body_Handle {
    desc:=sim.BODY_DESC_DEFAULT
    desc.position,desc.linear_velocity,desc.gravity_scale,desc.bullet=position,velocity,gravity_scale,bullet
    body:=sim.body_create(&state.world,desc)
    shape:=sim.SHAPE_DESC_DEFAULT
    shape.geometry=sim.Sphere{radius}
    sim.shape_create(&state.world,body,shape)
    return body
}

// A strain around a point that fades to nothing at the radius, on every body of a breakable; with weaken
// it breaks nothing yet.
test_strain :: proc(state:^Physics_State,h:Breakable_Handle,point:[3]f32,radius,amount:f32,impulse:[3]f32={},weaken:=false) -> (changed,strained:bool) {
    _,changed,strained=break_apply(state,{breakable=h,piece=-1,region={point=point,radius=radius,blend=radius},vector=impulse,strain=amount,kind=weaken?.Weaken:.Damage})
    return
}

// A cut of every body of a breakable by the plane through a point.
test_slice :: proc(state:^Physics_State,h:Breakable_Handle,point,normal:[3]f32) -> bool {
    _,cut,_:=break_apply(state,{breakable=h,piece=-1,region={point=point},vector=normal,kind=.Slice})
    return cut
}

// Ends a body test_ball made: its handle is then one of a body that is gone.
test_body_end :: proc(state:^Physics_State,body:Body_Handle) {sim.body_destroy(&state.world,body)}

test_host_destroy :: proc(h:^Test_Physics_Host) {
    collider_meshes_free(&h.meshes)
}

// physics_step alone, on the rows as they are and as the loop calls it.
test_step :: proc(
    p:^Test_Physics,h:^Test_Physics_Host,dt:f32,resimulating:=false,
    world:=core.World_Ref{},jumps:^core.Jumps=nil,
) {
    gravities:^core.Table(volume.Gravity,.Read);worlds:^core.Table(core.World_Transform,.Read)
    if h.fields {gravities,worlds=core.read(&p.gravities),core.read(&p.worlds)}
    if state_make(&p.state,&p.settings,&h.app.jobs,&h.problems) {
        if !h.fields {sim.world_set_gravity(&p.state.world,h.gravity)}
    }
    physics_step(
        &p.state,core.ref(&p.settings),&p.requests,&p.events,&h.meshes,&h.app,
        {dt=dt,playing=dt>0,resimulating=resimulating},
        core.read(&p.rigids),core.read(&p.colliders),core.read(&p.characters),&p.moves,
        &p.joints,core.read(&p.statics),core.read(&p.parents),core.read(&p.names),
        &p.transforms,&p.bodies,core.read(&p.replicas),&p.character_states,&p.joint_states,
        core.read(&p.fluids),&p.joint_requests,core.ref(&p.collision),core.ref(&p.sync_check),
        &p.simulation_hash,jumps,&h.problems,
        gravities,core.read(&p.volumes),worlds,{},{},h.whole?{}:core.ref(&p.hierarchy),core.read(&p.splines),{},world,{},core.read(&p.carried),core.read(&p.collider_fields),core.read(&p.fluid_properties),core.read(&p.fluid_vessels),{},
    )
}

// A fluid of the simulation of a test world made from its description, without rows: what a test of another
// plugin uses for waves no row of its world describes. False when the simulation refuses it.
test_fluid_create :: proc(p:^Test_Physics,desc:Fluid_Desc) -> bool {
    return p.state.ready && sim.fluid_create(&p.state.world,desc)!={}
}

// A fluid made from its description, as test_fluid_create, whose ripples (desc.waves.ripple_cell) are raised by
// a volume over a disc around x, z after the step of dt that places their grid. False when the simulation
// refuses either.
test_fluid_ripples :: proc(p:^Test_Physics,h:^Test_Physics_Host,desc:Fluid_Desc,x,z,radius,volume,dt:f32) -> bool {
    if !p.state.ready {return false}
    fluid:=sim.fluid_create(&p.state.world,desc)
    if fluid=={} {return false}
    test_step(p,h,dt)
    return sim.fluid_ripple_push(&p.state.world,fluid,x,z,radius,volume)
}
