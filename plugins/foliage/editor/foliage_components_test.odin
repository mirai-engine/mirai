package foliage_editor

import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:host"
import foliage "plugins:foliage/runtime"
import pcg "plugins:pcg/runtime"

@(private)
@(test_world)
Companion_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    transforms:core.Table(core.Transform),
    foliages:core.Table(foliage.Foliage),
    graphs:core.Table(pcg.Pcg_Graph),
}

// A Foliage given to an entity brings the Pcg_Graph it draws, in one step;
// a graph the entity has stays.
@(test)
a_foliage_brings_the_graph_it_draws :: proc(t:^testing.T) {
    w:Companion_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    ref:=test_world_ref(&w)
    selection:history.Selection
    edits:history.Edits
    defer history.edits_free(&edits)
    defer delete(selection.entities)
    history.edits_rebase(&edits,ref)
    document:editor.Document
    app:=host.App{allocator=context.allocator,info=ref.info}
    s:=editor.Session{app=&app,info=ref.info,edit_world=&w,headless=true,selection=&selection,edits=&edits,document=&document}
    bare,planted:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.graphs,planted,pcg.Pcg_Graph{source={1,2}})
    for e in ([]core.Entity{bare,planted}) {core.add(&w.foliages,e,foliage.FOLIAGE_DEFAULT)}
    test_world_settle(&w)
    info:=editor.component_table(&s,"Foliage")
    if !testing.expect(t,info!=nil) {return}
    for e in ([]core.Entity{bare,planted}) {foliage_companion(&s,e,info)}
    test_world_settle(&w)
    made,has:=core.get(&w.graphs,bare)
    kept,_:=core.get(&w.graphs,planted)
    testing.expect(t,has && made.source=={} && kept.source=={1,2})
}
