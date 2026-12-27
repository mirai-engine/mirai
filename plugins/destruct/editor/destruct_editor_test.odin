package destruct_editor

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import erender "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import destruct "plugins:destruct/runtime"

@(private)
@(test_world,editor="Destruct_Test_Editor")
Destruct_Test_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    renderers:core.Table(erender.Mesh_Renderer),
    fields:core.Table(destruct.Strain_Field),
    volumes:core.Table(volume.Volume),
}
@(private) Destruct_Test_Editor :: struct {components:Destruct_Components}

// A Strain_Field the editor adds comes with the box of what its entity and its children show, in one
// step of undo, and leaves a Volume that is there as it is.
@(test)
a_strain_field_comes_with_the_box_of_what_its_entity_shows :: proc(t:^testing.T) {
    root:=base.test_folder(t,"strain-companion")
    if root=="" {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root})) {return}
    defer host.assets_destroy(&assets)
    cases:=[?]struct {
        name:string,
        own,child:host.Shape,
        scale:[3]f32,
        had:Maybe(volume.Volume),
        expected:volume.Volume,
    }{
        {"its mesh",.Cube,.None,{2,4,6},nil,volume.box({0.5,0.5,0.5})},
        {"what hangs from it, two metres to its side",.None,.Cube,{1,1,1},nil,volume.box({2.5,0.5,0.5})},
        {"both, in its own scale",.Cube,.Cube,{2,2,2},nil,volume.box({2.5,0.5,0.5})},
        {"a flat one, with a depth",.Plane,.None,{1,1,1},nil,volume.box({0.5,STRAIN_HALF_MIN,0.5})},
        {"nothing",.None,.None,{1,1,1},nil,volume.VOLUME_DEFAULT},
        {"one that has a Volume",.Cube,.None,{1,1,1},volume.sphere(3),volume.sphere(3)},
    }
    for c in cases {
        w:Destruct_Test_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        ref:=test_world_ref(&w)
        tools:=Destruct_Test_Editor{DESTRUCT_COMPONENTS_DEFAULT}
        selection:history.Selection
        defer delete(selection.entities)
        edits:history.Edits
        defer history.edits_free(&edits)
        app:=host.App{allocator=context.allocator,assets=&assets,info=ref.info}
        document:editor.Document
        s:=editor.Session{app=&app,info=ref.info,edit_world=&w,editor_world=&tools,headless=true,selection=&selection,edits=&edits,document=&document}
        e,child:=core.create(&w.entities),core.create(&w.entities)
        core.add(&w.ids,e,core.Id{1});core.add(&w.ids,child,core.Id{2})
        core.add(&w.transforms,e,core.Transform{{3,1,-2},mm.quat_axis_angle({0,1,0},0.7),c.scale})
        core.add(&w.transforms,child,core.Transform{{2,0,0},1,1})
        core.add(&w.parents,child,core.Parent{entity=e})
        if c.own!=.None {core.add(&w.renderers,e,erender.Mesh_Renderer{shape=c.own})}
        if c.child!=.None {core.add(&w.renderers,child,erender.Mesh_Renderer{shape=c.child})}
        if had,has:=c.had.?;has {core.add(&w.volumes,e,had)}
        test_world_settle(&w)
        core.hierarchy_settle(&w.hierarchy,&w.parents,&w.entities)
        history.edits_rebase(&edits,ref)
        editor.component_add(&s,e,editor.component_table(&s,"Strain_Field"))
        test_world_settle(&w)
        testing.expectf(t,core.has(&w.fields,e),"%s: its Strain_Field",c.name)
        got,has:=core.get(&w.volumes,e)
        testing.expectf(t,has && got.shape==c.expected.shape && linalg.length(got.extents-c.expected.extents)<1e-3,"%s: %v, not %v",c.name,got,c.expected)
        history.edits_commit(&edits,ref,&selection)
        history.undo(&edits,ref,&selection)
        test_world_settle(&w)
        testing.expectf(t,!core.has(&w.fields,e) && core.has(&w.volumes,e)==(c.had!=nil),"%s: one step of undo takes both",c.name)
    }
}
