package vehicles_editor

import "core:math"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import vehicles "plugins:vehicles/runtime"

@(private)
@(test_world,editor="Vehicles_Test_Editor")
Vehicles_Test_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    renderers:core.Table(erender.Mesh_Renderer),
    wheels:core.Table(vehicles.Wheel),
}
@(private) Vehicles_Test_Editor :: struct {components:Vehicles_Components}

// A Wheel the editor adds takes its size from the cylinder around its axle that it and its children
// show, in the metres of the world; what is not one without a doubt leaves the default, and a value
// given stays as it is given.
@(test)
a_wheel_starts_as_large_as_the_cylinder_it_shows :: proc(t:^testing.T) {
    root:=base.test_folder(t,"wheel-start")
    if root=="" {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root})) {return}
    defer host.assets_destroy(&assets)
    ACROSS :: mm.Quat(quaternion(x=0,y=0,z=-0.70710678,w=0.70710678)) // the +Y of a primitive, along the axle
    cases:=[?]struct {
        name:string,
        shape:host.Shape,
        child:bool,               // a child shows it
        position:[3]f32,          // of the child in the wheel
        rotation:mm.Quat,
        scale:[3]f32,             // of what shows it: a primitive is 1 m wide and tall
        wheel_scale:f32,
        radius,half_width:f32,    // 0: those of WHEEL_DEFAULT
    }{
        {"a child",.Cylinder,true,{},ACROSS,{0.8,0.3,0.8},1,0.4,0.15},
        {"itself, turned with its axle",.Cylinder,false,{},1,{0.8,0.3,0.8},1,0,0},
        {"a wheel at twice its size",.Cylinder,true,{},ACROSS,{0.8,0.3,0.8},2,0.8,0.3},
        {"beside its axle's middle",.Cylinder,true,{0.2,0,0},ACROSS,{0.8,0.3,0.8},1,0.4,0.15},
        {"off its axle",.Cylinder,true,{0,0.1,0},ACROSS,{0.8,0.3,0.8},1,0,0},
        {"standing",.Cylinder,true,{},1,{0.8,0.3,0.8},1,0,0},
        {"an ellipse",.Cylinder,true,{},ACROSS,{0.8,0.3,0.6},1,0,0},
        {"a box",.Cube,true,{},ACROSS,{0.8,0.3,0.8},1,0,0},
        {"a ball",.Sphere,true,{},1,{0.8,0.8,0.8},1,0,0},
        {"a roller",.Cylinder,true,{},ACROSS,{0.3,2,0.3},1,0,0},
        {"nothing",.None,true,{},1,{1,1,1},1,0,0},
    }
    for c in cases {
        w:Vehicles_Test_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        ref:=test_world_ref(&w)
        tools:=Vehicles_Test_Editor{VEHICLES_COMPONENTS_DEFAULT}
        selection:history.Selection
        defer delete(selection.entities)
        edits:history.Edits
        defer history.edits_free(&edits)
        app:=host.App{allocator=context.allocator,assets=&assets,info=ref.info}
        document:editor.Document
        s:=editor.Session{app=&app,info=ref.info,edit_world=&w,editor_world=&tools,headless=true,selection=&selection,edits=&edits,document=&document}
        wheel:=core.create(&w.entities)
        shown:=core.create(&w.entities) if c.child else wheel
        core.add(&w.transforms,wheel,core.Transform{{3,1,-2},mm.quat_axis_angle({0,1,0},0.7),c.wheel_scale})
        if c.child {
            core.add(&w.parents,shown,core.Parent{entity=wheel})
            core.add(&w.transforms,shown,core.Transform{c.position,c.rotation,c.scale})
        } else {
            core.add(&w.transforms,shown,core.Transform{{},c.rotation,c.scale})
        }
        if c.shape!=.None {core.add(&w.renderers,shown,erender.Mesh_Renderer{shape=c.shape})}
        test_world_settle(&w)
        core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
        history.edits_rebase(&edits,ref)
        editor.component_add(&s,wheel,editor.component_table(&s,"Wheel"))
        test_world_settle(&w)
        expected:=vehicles.WHEEL_DEFAULT
        if c.radius>0 {expected.radius,expected.half_width=c.radius,c.half_width}
        got,added:=core.get(&w.wheels,wheel)
        testing.expectf(t,added && math.abs(got.radius-expected.radius)<0.002 && math.abs(got.half_width-expected.half_width)<0.002,"%s: %v by %v, not %v by %v",c.name,got.radius,got.half_width,expected.radius,expected.half_width)
        got.radius,got.half_width=expected.radius,expected.half_width
        testing.expectf(t,got==expected,"%s: the rest is that of the default",c.name)
        given:=vehicles.WHEEL_DEFAULT
        given.radius=0.5
        editor.component_add(&s,wheel,editor.component_table(&s,"Wheel"),&given)
        test_world_settle(&w)
        got,_=core.get(&w.wheels,wheel)
        testing.expectf(t,got==given,"%s: a value given stays",c.name)
    }
}
