package render

import "core:testing"
import "mirai:core"
import gpu "mirai:render"

@(test)
a_simulated_mesh_moves_once_per_draw_even_between_ticks :: proc(t:^testing.T) {
    sync:Render_Sync
    defer render_sync_free(&sync)
    worlds:core.Table(core.World_Transform)
    defer core.table_destroy(&worlds)
    draws:Draw_Transforms
    defer draw_transforms_free(&draws)
    e:=core.entity_make(1,1)
    core.entity_map_put(&sync.drawn,e,{})
    core.table_append(&worlds,e,{previous={rotation=1,scale=1},transform={position={8,0,0},rotation=1,scale=1}})
    seen:core.Seen
    tables:=Sync_Tables{worlds=core.read(&worlds),draws=core.ref(&draws)}
    for want,i in ([5]f32{2,4,20,8,8}) {
        if i==2 {core.entity_map_put(&draws.roots,e,{transform={position={20,0,0},rotation=1,scale=1}})}
        if i==3 {core.entity_map_remove(&draws.roots,e)}
        if i==4 {
            world:=core.edit(&worlds,e)
            world.previous=world.transform
        }
        instances_moved(&sync,tables,core.changes(&worlds,&seen),{alpha=min(f32(i+1)/4,1)})
        if testing.expect_value(t,len(sync.moved),1) {
            testing.expect_value(t,sync.moved_transforms[0][0,3],want)
        }
    }
    instances_moved(&sync,tables,core.changes(&worlds,&seen),core.FRAME_TIME_DEFAULT)
    testing.expect(t,len(sync.moved)==0 && len(sync.lerping)==0)
}

// The editor's Highlight outlines an entity in place of the Outline the game gives it.
@(test)
the_editor_outlines_an_entity_in_place_of_the_game :: proc(t:^testing.T) {
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    plain,outlined,both:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    child,grandchild,override_child:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.outlines,outlined,Outline{style=2});core.add(&w.outlines,both,Outline{style=2})
    core.add(&w.highlights,both,Highlight{level=1})
    core.add(&w.parents,child,core.Parent{entity=outlined})
    core.add(&w.parents,grandchild,core.Parent{entity=child})
    core.add(&w.parents,override_child,core.Parent{entity=outlined})
    core.add(&w.outlines,override_child,Outline{style=1})
    test_world_settle(&w)
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),plain),u8(0))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),outlined),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),both),u8(1))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),child),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),grandchild),u8(HIGHLIGHT_LEVELS+2))
    testing.expect_value(t,instance_outline(core.read(&w.highlights),core.read(&w.outlines),core.read(&w.parents),override_child),u8(HIGHLIGHT_LEVELS+1))
    styles:=OUTLINE_STYLES_DEFAULT
    styles.styles[1]={color={2,0,0,1},fill=-1,behind=0.5}
    style:=outline_style_of(styles)
    testing.expect_value(t,style.colors[1],[4]f32{1,0,0,1})
    testing.expect_value(t,style.fill[1],0)
    testing.expect_value(t,style.behind[1],0.5)
}

@(test)
the_meshes_of_a_body_are_marked_with_the_local_player_whose_view_hides_it :: proc(t:^testing.T) {
    w:Render_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    body,arm,hand,other:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,arm,core.Parent{entity=body})
    core.add(&w.parents,hand,core.Parent{entity=arm})
    test_world_settle(&w)
    tables:Sync_Tables
    tables.parents=core.read(&w.parents)
    testing.expect(t,body_owner(tables,hand)==0,"without bodies, no mesh is marked")
    tables.owned[2]=body
    testing.expect(t,body_owner(tables,body)==3 && body_owner(tables,hand)==3,"the body and what hangs from it are of slot 2")
    testing.expect(t,body_owner(tables,other)==0)
    core.add(&w.layers,hand,Layers{mask=1<<15})
    test_world_settle(&w)
    tables.layers=core.read(&w.layers)
    extras:=[3]gpu.Instance_Desc{{object_id=u64(hand),replace_source=true},{object_id=u64(hand)},{object_id=u64(hand),replace_source=true,layers=2}}
    extras_inherit(tables,extras[:])
    testing.expect(t,extras[0].layers==1<<15 && extras[0].owner==3,"what replaces a mesh is in its layers and of its body")
    testing.expect(t,extras[1].layers==0 && extras[1].owner==0,"a copy that does not replace it keeps its own")
    testing.expect(t,extras[2].layers==2 && extras[2].owner==3,"layers a replacement gives stay")
}

@(test)
the_ev100_that_shows_a_luminance_white_exposes_it_to_one :: proc(t:^testing.T) {
    for luminance in ([]f32{0.05,1,250,40000}) {
        unit:=luminance*gpu.exposure_of_ev100(ev100_white(luminance),0)
        testing.expectf(t,abs(unit-1)<1e-4,"%v nits at their ev100_white are %v, not 1",luminance,unit)
    }
}

@(test)
manual_ev100_matches_the_requested_gain :: proc(t:^testing.T) {
    for gain in ([]f32{0.05,1,16}) {
        actual:=gpu.exposure_of_ev100(ev100_for_gain(gain))
        testing.expectf(t,abs(actual/gain-1)<1e-5,"gain %v gives %v",gain,actual)
    }
}
