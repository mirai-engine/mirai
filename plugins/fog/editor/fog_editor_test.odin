package fog_editor

import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import volume "mirai:engine/volume"
import "mirai:host"
import fog "plugins:fog/runtime"

@(private)
@(test_world)
Fog_Editor_World :: struct {
    using world:Test_World,
    fogs:core.Table(fog.Fog_Volume),
    volumes:core.Table(volume.Volume),
}

// A fog given to an entity without a Volume brings a box it fills; one there, or given in the
// same edit, stays as it is.
@(test)
a_fog_brings_the_volume_it_fills :: proc(t:^testing.T) {
    w:Fog_Editor_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    ref:=test_world_ref(&w)
    app:=host.App{allocator=context.allocator}
    edits:history.Edits
    defer history.edits_free(&edits)
    history.edits_rebase(&edits,ref)
    selection:history.Selection
    defer delete(selection.entities)
    document:editor.Document
    s:=editor.Session{app=&app,info=ref.info,edit_world=&w,headless=true,selection=&selection,edits=&edits,document=&document}
    bare,held,pasted:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.volumes,held,volume.sphere(3))
    test_world_settle(&w)
    table:=editor.component_table(&s,"Fog_Volume")
    core.add(&w.volumes,pasted,volume.sphere(5))
    for e in ([]core.Entity{bare,held,pasted}) {
        editor.component_add(&s,e,table)
        fog_companion(&s,e,table)
    }
    test_world_settle(&w)
    made,has:=core.get(&w.volumes,bare)
    testing.expect(t,has && made==volume.VOLUME_DEFAULT && core.has(&w.fogs,bare))
    kept,_:=core.get(&w.volumes,held)
    testing.expect_value(t,kept,volume.sphere(3))
    kept,_=core.get(&w.volumes,pasted)
    testing.expect_value(t,kept,volume.sphere(5))
}
