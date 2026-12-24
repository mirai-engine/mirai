package portals

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"
import mm "mirai:std/math"

@(private)
@(test_world)
Double_World :: struct {
    using world:Test_World,
    worlds:core.Table(core.World_Transform),
    portals:core.Table(Portal),
    travelers:core.Table(Traveler),
    meshes:core.Table(erender.Mesh_Renderer),
    generated:core.Table(erender.Generated_Mesh),
    slots:core.Table(erender.Material_Slots),
    elsewhere:core.Table(erender.Drawn_Elsewhere),
    sections:core.Table(scene.Scene_Reference),
    values:core.Table(erender.Material_Values),
    lives:core.Table(erender.Material_Live),
    hidden:core.Table(erender.Hidden),
    layers:core.Table(erender.Layers),
    carried:core.Table(core.Carried),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
}

// A world drawn by a renderer without a device.
@(private="file")
Double_Fixture :: struct {
    using w:Double_World,
    renderer:gpu.Renderer,
    assets:host.Assets,
    extras:host.Frame_Extras,
    posed:erender.Posed_Meshes,
}

@(private="file")
fixture_init :: proc(t:^testing.T,f:^Double_Fixture) -> bool {
    f.renderer.allocator=context.allocator
    folder:=base.test_folder(t,"portals-doubles")
    if folder=="" || !testing.expect(t,gpu.scene_init(&f.renderer) && host.assets_init(&f.assets,{root=folder,capacity=8,renderer=&f.renderer})) {return false}
    corners:=[3]gpu.Mesh_Vertex{{position={-0.5,-0.5,-0.5},normal={0,1,0}},{position={0.5,0.5,-0.5},normal={0,1,0}},{position={0,0,0.5},normal={0,1,0}}}
    handle,added:=gpu.mesh_add(&f.renderer,corners[:],{0,1,2})
    if !testing.expect(t,added) {return false}
    f.assets.shapes[.Cube]={handle=handle,vertex_count=3,index_count=3,bounds_min={-0.5,-0.5,-0.5},bounds_max={0.5,0.5,0.5}}
    f.assets.shapes_ready[.Cube]=true
    return test_world_init(t,&f.w)
}

@(private="file")
fixture_destroy :: proc(f:^Double_Fixture) {
    erender.posed_meshes_free(&f.posed)
    test_world_destroy(&f.w)
    host.extras_free(&f.extras)
    host.assets_destroy(&f.assets)
    gpu.scene_destroy(&f.renderer)
}

@(private="file")
fixture_part :: proc(f:^Double_Fixture,at:[3]f32,parent:=core.NONE) -> core.Entity {
    e:=core.create(&f.entities)
    place:=mm.Transform{at,1,{1,1,1}}
    core.add(&f.worlds,e,core.World_Transform{transform=place,previous=place})
    core.add(&f.meshes,e,erender.Mesh_Renderer{shape=.Cube,shadows=true})
    if parent!=core.NONE {core.add(&f.parents,e,core.Parent{entity=parent})}
    return e
}

@(private="file")
fixture_doubles :: proc(f:^Double_Fixture) -> []erender.Instance_Desc {
    test_world_settle(&f.w)
    core.hierarchy_settle(&f.hierarchy,core.read(&f.parents),&f.entities)
    clear(&f.extras.instances)
    portals_doubles(core.read(&f.portals),core.read(&f.travelers),core.read(&f.sections),{
        worlds=core.read(&f.worlds),meshes=core.read(&f.meshes),generated=core.read(&f.generated),slots=core.read(&f.slots),elsewhere=core.read(&f.elsewhere),
        values=core.read(&f.values),lives=core.read(&f.lives),hidden=core.read(&f.hidden),
        layers=core.read(&f.layers),carried=core.read(&f.carried),parents=core.read(&f.parents),posed=core.ref(&f.posed),hierarchy=core.ref(&f.hierarchy),
    },&f.assets,&f.renderer,&f.extras,{alpha=1})
    return host.extras_instances(&f.extras)
}

@(private="file")
double_of :: proc(instances:[]erender.Instance_Desc,e:core.Entity) -> (instance:erender.Instance_Desc,ok:bool) {
    for one in instances {if one.object_id==u64(e) {return one,true}}
    return
}

// All that hangs from a traveler halfway through is seen on both sides, at any
// depth: a vehicle, its seat, who sits in it and what they hold, each with the
// pose, the live values and the layers its own mesh is drawn with.
@(test)
what_hangs_from_a_traveler_is_doubled_whole_with_its_pose_and_its_look :: proc(t:^testing.T) {
    f:=new(Double_Fixture)
    defer free(f)
    if !fixture_init(t,f) {return}
    defer fixture_destroy(f)
    exit,door:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.worlds,exit,core.World_Transform{transform={{50,0,0},1,{1,1,1}}})
    core.add(&f.worlds,door,core.World_Transform{transform={{0,0,0},1,{6,6,1}}})
    core.add(&f.portals,door,Portal{exit=exit})
    vehicle:=fixture_part(f,{0,0,0})
    core.add(&f.travelers,vehicle,Traveler{})
    seat:=fixture_part(f,{0,0.5,0.1},vehicle)
    rider:=fixture_part(f,{0,1,0.2},seat)
    hand:=fixture_part(f,{0.5,1,0.1},rider)
    tool:=fixture_part(f,{0.6,1,-0.1},hand)
    trailer:=fixture_part(f,{0,0,4},vehicle) // not at the opening yet
    core.add(&f.layers,tool,erender.Layers{mask=4})
    live:erender.Material_Live
    testing.expect(t,erender.material_value_hashed(&live,base.name_hash("roughness"),{0.125,0,0,0}))
    core.add(&f.lives,rider,live)
    own:erender.Material_Live
    testing.expect(t,erender.material_value_hashed(&own,base.name_hash("roughness"),{0.75,0,0,0}))
    core.add(&f.lives,tool,own)
    pose,made:=gpu.deformable_create(&f.renderer,f.assets.shapes[.Cube].handle)
    testing.expect(t,made && erender.posed_set(&f.posed,rider,{pose=pose,source=f.assets.shapes[.Cube].handle,deform=1}))
    // A pose of another mesh than the one it shows is not its own.
    testing.expect(t,erender.posed_set(&f.posed,seat,{pose=pose,source=f.assets.shapes[.Cube].handle+1,deform=1}))

    instances:=fixture_doubles(f)
    testing.expect_value(t,len(instances),5)
    through:=through_of({{0,0,0},1,{6,6,1}},{{50,0,0},1,{1,1,1}})
    for e in ([]core.Entity{vehicle,seat,rider,hand,tool}) {
        copied,found:=double_of(instances,e)
        if !testing.expectf(t,found,"%v is doubled",e) {continue}
        world,_:=core.get(&f.worlds,e)
        testing.expect(t,linalg.length(copied.transform[3].xyz-mm.transform_point(through,world.position))<1e-4)
        testing.expect(t,copied.copy_owner==u64(door) && copied.copy_variant==1)
        testing.expect_value(t,copied.pose,pose if e==rider else 0)
        // The live value of the rider is that of what it holds, and the tool has its own over it.
        want:=f32(0.125) if e==rider || e==hand else 0.75
        shown:=copied.material_values.count>0 && copied.material_values.entries[0].words[0]==transmute(u32)want
        testing.expectf(t,e==rider || e==hand || e==tool?shown:copied.material_values.count==0,"%v: %v",e,copied.material_values.entries[0])
        testing.expect_value(t,copied.layers,u32(4) if e==tool else 0)
    }
    _,far:=double_of(instances,trailer)
    testing.expect(t,!far)

    // A rider that travels by itself is doubled once, and one its mount hides, not at all with what it holds.
    core.add(&f.travelers,rider,Traveler{})
    testing.expect_value(t,len(fixture_doubles(f)),5)
    core.add(&f.carried,rider,core.Carried{hidden=true})
    testing.expect_value(t,len(fixture_doubles(f)),2)
    core.remove(&f.carried,rider)
    core.add(&f.hidden,seat,erender.Hidden{})
    testing.expect_value(t,len(fixture_doubles(f)),1)
}
