package water_editor

import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import volume "mirai:engine/volume"
import "mirai:host"
import phys "plugins:physics/runtime"
import water "plugins:water/runtime"

@(private)
@(test_world)
Water_Editor_World :: struct {
    using world:Test_World,
    waters:core.Table(water.Water),
    fluids:core.Table(phys.Fluid),
    splines:core.Table(volume.Spline),
    volumes:core.Table(volume.Volume),
}

// A Water given to an entity that is no fluid brings the box its zone fills; a fluid, a river to be and what
// has a Volume take none.
@(test)
a_water_zone_brings_the_volume_it_fills :: proc(t:^testing.T) {
    w:Water_Editor_World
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
    zone,fluid,river,held:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.fluids,fluid,phys.FLUID_DEFAULT)
    core.add(&w.splines,river,volume.SPLINE_DEFAULT)
    core.add(&w.volumes,held,volume.capsule(3,8))
    test_world_settle(&w)
    table:=editor.component_table(&s,"Water")
    for e in ([]core.Entity{zone,fluid,river,held}) {
        editor.component_add(&s,e,table)
        water_companion(&s,e,table)
    }
    test_world_settle(&w)
    made,has:=core.get(&w.volumes,zone)
    testing.expect(t,has && made==volume.VOLUME_DEFAULT)
    testing.expect(t,core.count(&w.waters)==4 && !core.has(&w.volumes,fluid) && !core.has(&w.volumes,river))
    kept,_:=core.get(&w.volumes,held)
    testing.expect_value(t,kept,volume.capsule(3,8))
}
