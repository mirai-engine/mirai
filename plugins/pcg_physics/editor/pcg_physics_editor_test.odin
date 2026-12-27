package pcg_physics_editor

import "core:math"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import "mirai:host"
import pcg_physics "plugins:pcg_physics/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Companion_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    transforms:core.Table(core.Transform),
    keep_outs:core.Table(pcg_physics.Pcg_Physics_Keep_Out),
    colliders:core.Table(phys.Collider),
}

// A keep-out given to an entity without a Collider brings a Box that keeps
// points out; a Collider the entity has stays as it is, of any kind.
@(test)
a_keep_out_brings_a_collider_that_keeps_points_out :: proc(t:^testing.T) {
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
    info:=editor.component_table(&s,"Pcg_Physics_Keep_Out")
    if !testing.expect(t,info!=nil) {return}
    bare,solid,shown:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    ball,auto:=phys.COLLIDER_DEFAULT,phys.collider_auto()
    ball.kind,ball.size=.Sphere,{2,0,0}
    core.add(&w.colliders,solid,ball)
    core.add(&w.colliders,shown,auto)
    test_world_settle(&w)
    for e in ([]core.Entity{bare,solid,shown}) {keep_out_companion(&s,e,info)}
    test_world_settle(&w)
    made,has:=core.get(&w.colliders,bare)
    _,count,error:=pcg_physics.pcg_physics_keep_out_pieces(made,0.5)
    testing.expect(t,has && made.kind==.Box && count==1 && error==.None)
    kept,_:=core.get(&w.colliders,solid)
    held,_:=core.get(&w.colliders,shown)
    testing.expect(t,kept==ball && held==auto,"what it has is never changed")
}

// The box holds what the entity shows, a flat mesh included; bounds that are
// not numbers leave the size it had.
@(test)
the_box_of_a_keep_out_holds_the_mesh :: proc(t:^testing.T) {
    c:=box_around(phys.COLLIDER_DEFAULT,{-1,0,2},{3,0,4})
    testing.expect(t,c.center=={1,0,3} && c.size=={2,SIZE_LEAST,1})
    nan:=math.nan_f32()
    testing.expect_value(t,box_around(phys.COLLIDER_DEFAULT,{nan,0,0},{1,1,1}).size,phys.COLLIDER_DEFAULT.size)
}
