package foliage

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import render "mirai:engine/render"
import "mirai:std/base"
import "mirai:std/geom"
import pcg "plugins:pcg/runtime"

// A layer casts swaying shadows by its size, not by its wind: one standing
// lower than SHADOW_SWAY_HEIGHT casts at rest however much it sways, one
// over it follows the wind if it sways at all, as far as its farthest point
// moves in the strongest wind; one that casts no shadow, or does not sway, none.
@(test)
a_type_casts_swaying_shadows_by_its_size :: proc(t:^testing.T) {
    cases:=[?]struct{name:string,size,wind:f32,shadow,sways:bool}{
        {"grass",0.5,1,true,false},{"flowers",0.4,16,true,false},{"wheat",1.2,49,true,false},
        {"tall grass of wind 30",0.3,30,true,false},{"bush",1.5,1,true,true},{"hazel",3,1,true,true},
        {"tree",12,1,true,true},{"tree without shadow",12,1,false,false},{"tree without wind",12,0,true,false},
    }
    for c in cases {
        k:=Look{wind=c.wind,casts_shadow=c.shadow,scale={1,1},height={1,1}}
        sway:=shadow_sway(k,c.size,c.size)
        testing.expectf(t,(sway>0)==c.sways,"%s of %v m: its shadow sways %v m",c.name,c.size,sway)
        if c.sways {testing.expectf(t,abs(sway-c.size*sway_amount(k)*WIND_SPEED_MAX)<1e-4,"%s sways %v m at its tip",c.name,sway)}
    }
}

// The mesh of a layer with an impostor gives way to it at its distance, and
// is gone a blend past it; one whose impostor would come after it is gone
// has none. A dense cell gives way sooner: its row of the band of the cell.
@(test)
a_layer_with_an_impostor_draws_its_mesh_up_to_its_distance :: proc(t:^testing.T) {
    tree:=Look{scale={0.8,1.2},height={1,1},fade_distance=1500,cull_distance=2000,impostor_distance=100}
    testing.expect(t,type_far(tree))
    fade,cull:=mesh_distances(tree,true)
    testing.expect(t,fade==100 && abs(cull-100*(1+IMPOSTOR_BLEND))<1e-3)
    fade,cull=mesh_distances(tree,false)
    testing.expect(t,fade==1500 && cull==2000)
    tree.impostor_distance=2500
    testing.expect(t,!type_far(tree))
    tree.impostor_distance,tree.cull_distance=100,0
    testing.expect(t,type_far(tree),"a layer never culled keeps its impostor to any distance")
    // Its frames are as sharp as the mesh it replaces: a tree of 10 m at 100 m spans 125
    // pixels, and so does one of 20 m at 200 m; a bush of 1 m, few.
    tree.scale,tree.height={1,1},{1,1}
    testing.expect_value(t,impostor_frame(tree,10),u32(128))
    tree.impostor_distance=200
    testing.expect_value(t,impostor_frame(tree,20),u32(128))
    testing.expect_value(t,impostor_frame(tree,1),u32(IMPOSTOR_FRAME_MIN))
    testing.expect_value(t,impostor_frame(tree,1000),u32(IMPOSTOR_FRAME_MAX))
    testing.expect_value(t,impostor_frame(tree,1000,1),u32(IMPOSTOR_FRAME_MAX)/2)
    tree.impostor_distance,tree.cull_distance=100,2000
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    resident.detail={1,1}
    key:=Kind_Key{{6,6},64}
    append(&resident.kinds,kind_for_test({key=key,holds=1,made=true,color=1,normal=2,surface=3}))
    sparse,full:=impostor_row(&resident,&tree,key,0),impostor_row(&resident,&tree,key,DENSITY_BANDS-1)
    testing.expect(t,sparse.low.w==100 && abs(full.low.w-100*DENSITY_LOD_MIN)<1e-3 && full.high.w<sparse.high.w,"the full cell gives way sooner")
    testing.expect(t,full.far==sparse.far,"and is gone where the sparse one is")
    // Every look of a Foliage has a row for each band, from the base of its slot.
    owner:Resident_Owner
    append(&owner.looks,tree,Look{})
    append(&owner.kinds,key,Kind_Key{})
    owner.slot=1
    append(&resident.owners,owner)
    impostor_rows_build(&resident)
    d:=&resident.impostors
    testing.expect(t,len(d.rows)==2*DENSITY_BANDS && len(d.bases)==2 && d.bases[1]==0)
    testing.expect_value(t,d.rows[DENSITY_BANDS-1].low.w,full.low.w)
    testing.expect_value(t,d.rows[DENSITY_BANDS].frames,[4]u32{})
}

// A cell that changes writes only its block of the impostors: in its room
// while they fit, else in a free block or at the end, and the room of the
// blocks freed at the end goes.
@(test)
a_cell_writes_only_its_block_of_impostors :: proc(t:^testing.T) {
    d:Impostor_Draw
    defer impostor_draw_destroy(&d)
    some :: proc(n:int,x:f32) -> []Impostor_Instance {
        out:=make([]Impostor_Instance,n,context.temp_allocator)
        for &i,k in out {i={position={3000+x,10,f32(k)},row=1<<16 | u32(k)}}
        return out
    }
    a,b,c:u32
    testing.expect(t,impostors_set(&d,&a,some(3,0)) && impostors_set(&d,&b,some(5,1)))
    testing.expect(t,d.count==8 && len(d.instances)==8)
    testing.expect_value(t,d.instances[3].position+d.anchor,[3]f32{3001,10,0})
    clear(&d.writes)
    // Fewer: in its room, the rest of which draws nothing.
    testing.expect(t,impostors_set(&d,&b,some(2,1)))
    testing.expect_value(t,len(d.writes),1)
    testing.expect_value(t,d.writes[0],[2]u32{3,5})
    testing.expect(t,d.instances[5].row==IMPOSTOR_NONE && d.instances[7].row==IMPOSTOR_NONE && d.count==5)
    clear(&d.writes)
    // More than its room: at the end, and the room it leaves draws nothing until another cell takes it.
    testing.expect(t,impostors_set(&d,&a,some(4,2)))
    testing.expect(t,d.blocks[a-1].first==8 && d.instances[0].row==IMPOSTOR_NONE && d.count==6)
    testing.expect(t,impostors_set(&d,&c,some(2,3)))
    testing.expect(t,d.blocks[c-1].first==0 && len(d.instances)==12 && d.count==8)
    // The blocks freed at the end give their room back.
    impostors_free(&d,&a)
    testing.expect(t,a==0 && len(d.instances)==8 && d.count==4)
}

// When the renderer forgets its batches and meshes, the cells and the far forms
// are made again.
@(test)
what_the_renderer_forgets_takes_the_far_forms_with_it :: proc(t:^testing.T) {
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    owner:Resident_Owner
    for coord in ([2][2]i32{{0,0},{1,0}}) {append(&owner.cells,Resident_Cell{coord=coord,built=true})}
    append(&owner.kinds,Kind_Key{{6,6},64})
    append(&resident.owners,owner)
    append(&resident.kinds,kind_for_test({key={{6,6},64},holds=1,made=true}))
    resident_forget(&resident)
    testing.expect_value(t,len(resident.kinds),0)
    testing.expect(t,len(resident.owners[0].cells)==0 && !resident.owners[0].built && len(resident.owners[0].kinds)==0)
}

@(private="file")
kind_for_test :: proc(kind:Resident_Kind) -> ^Resident_Kind {
    made:=new(Resident_Kind,runtime.heap_allocator())
    made^=kind
    return made
}

// A far form is made once for the worlds that show it: the second takes that
// of the first, one that changed is not taken, and the last to let go frees it.
@(test)
worlds_share_the_far_forms_of_an_asset :: proc(t:^testing.T) {
    store:Foliage_Kinds
    defer foliage_kinds_free(&store)
    a,b:=Foliage_Resident{store=&store},Foliage_Resident{store=&store}
    key:=Kind_Key{{6,6},64}
    a.kinds_left,b.kinds_left=1,1
    testing.expect_value(t,kind_ensure(&a,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect(t,len(store.kinds)==1 && a.kinds[0]==b.kinds[0] && b.kinds_left==1)
    a.kinds[0].stale=true
    testing.expect_value(t,kind_ensure(&b,nil,nil,nil,context.allocator,key,nil,true,nil,{}),1)
    testing.expect_value(t,len(store.kinds),2)
    foliage_resident_free(&a)
    testing.expect_value(t,len(store.kinds),2)
    foliage_resident_free(&b)
    testing.expect_value(t,len(store.kinds),0)
}

// The far form of a layer is not made, nor the budget of the frame spent on
// it, while what its parts show is not settled: its frames are drawn once,
// as they will stay.
@(test)
a_far_form_waits_until_what_its_parts_show_is_settled :: proc(t:^testing.T) {
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    key:=Kind_Key{{6,6},64}
    resident.kinds_left=1
    testing.expect_value(t,kind_ensure(&resident,nil,nil,nil,context.allocator,key,nil,false,nil,{}),-1)
    testing.expect(t,len(resident.kinds)==0 && resident.kinds_left==1,"nothing is made and the budget stays")
    testing.expect_value(t,kind_ensure(&resident,nil,nil,nil,context.allocator,key,nil,true,nil,{}),0)
    testing.expect(t,len(resident.kinds)==1 && resident.kinds[0].made)
}
