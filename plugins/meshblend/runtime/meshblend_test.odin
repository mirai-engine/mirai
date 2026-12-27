package meshblend

import "core:math"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"

@(test)
mesh_blend_width_keeps_the_group_even_when_inactive :: proc(t:^testing.T) {
    group:=core.entity_make(0x12345,3)
    cases:=[]struct{marker:Mesh_Blend,width:f32}{
        {MESH_BLEND_DEFAULT,0.15},
        {{width=0.2,enabled=false},0},
        {{width=0,enabled=true},0},
        {{width=-1,enabled=true},0},
        {{width=math.nan_f32(),enabled=true},0},
        {{width=math.inf_f32(1),enabled=true},0},
    }
    for c in cases {
        testing.expect_value(t,value_of(c.marker,group),Blend_Value{c.width,0x12345})
    }
}

@(test)
mesh_blend_pieces_inherit_by_author_and_nearest_marker :: proc(t:^testing.T) {
    entities:core.Entities
    core.entities_init(&entities)
    defer core.entities_destroy(&entities)
    blends:core.Table(Mesh_Blend)
    core.table_init(&blends,"Mesh_Blend")
    defer core.table_destroy(&blends)
    parents:core.Table(core.Parent)
    core.table_init(&parents,"Parent")
    defer core.table_destroy(&parents)
    ids:core.Table(core.Id)
    core.table_init(&ids,"Id")
    defer core.table_destroy(&ids)
    island:=core.create(&entities)
    meadow:=core.create(&entities)
    piece:=core.create(&entities)
    chunks:=core.create(&entities)
    lone:=core.create(&entities)
    core.add(&ids,island,core.Id{value=1})
    core.add(&ids,meadow,core.Id{value=2})
    core.add(&parents,meadow,core.Parent{entity=island})
    core.add(&parents,piece,core.Parent{entity=meadow})
    core.add(&parents,chunks,core.Parent{entity=meadow})
    core.add(&blends,island,Mesh_Blend{width=0.3,enabled=true})
    core.table_settle(&ids,&entities)
    core.table_settle(&parents,&entities)
    core.table_settle(&blends,&entities)
    _,under:=entity_value(&blends,&parents,&ids,lone)
    testing.expect(t,!under)

    r:=new(render.Renderer)
    defer free(r)
    state:=Mesh_Blend_Runtime{world={index=1}}
    defer mesh_blend_runtime_free(&state)
    append(&r.scene.instance_keys,{object=u64(piece)})
    defer delete(r.scene.instance_keys)
    append(&r.scene.batch.records,{used=true,world=1,desc={object_id=u64(chunks)},count=2},
                                  {used=true,world=2,desc={object_id=u64(island)},count=2})
    defer delete(r.scene.batch.records)
    for marker,i in ([]Mesh_Blend{{width=0.3,enabled=true},{width=0.1,enabled=true},
                                {width=0.1,enabled=false}}) {
        if i!=0 {
            core.add(&blends,meadow,marker)
            core.table_settle(&blends,&entities)
        }
        if !testing.expect(t,values_give(&state,r,&blends,&parents,&ids)) {return}
        want:=value_of(marker,meadow)
        testing.expect_value(t,state.widest,want.width)
        testing.expect_value(t,state.values[core.entity_index(piece)],want)
        testing.expect_value(t,state.values[core.entity_index(chunks)],want)
        testing.expect_value(t,state.values[core.entity_index(island)],Blend_Value{})
    }
    core.remove(&blends,meadow)
    core.remove(&blends,island)
    core.table_settle(&blends,&entities)
    mesh_blend_render(&state,state.world,r,context.allocator,core.read(&blends),
                      core.read(&parents),core.read(&ids),MESH_BLEND_SETTINGS_DEFAULT,nil)
    testing.expect(t,r.node_count==0 && cap(state.values)==0)
}

@(test)
mesh_blend_settings_are_finite_and_bounded :: proc(t:^testing.T) {
    d:=MESH_BLEND_SETTINGS_DEFAULT
    defaults:=Gpu_Params{noise=0.25,noise_scale=1,min_pixels=4,max_widen=3}
    nan:=math.nan_f32()
    testing.expect_value(t,params_of(d),defaults)
    testing.expect_value(t,params_of({nan,nan,nan,nan}),defaults)
    testing.expect_value(t,params_of({2,0,-1,0}),Gpu_Params{noise=1,noise_scale=0.1,max_widen=1})
    testing.expect_value(t,params_of({0.5,40,100,20}),
                         Gpu_Params{noise=0.5,noise_scale=16,min_pixels=64,max_widen=8})
}
