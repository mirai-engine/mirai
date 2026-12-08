package render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:core"
import abi "mirai:render/abi"

// A quad goes to the GPU as it is given: its place and size, its axis, its
// rect of the texture (all of it for none), and in its last word its
// texture, facing and whether it adds; a ribbon marks its last point.
@(test)
billboards_go_to_the_gpu_as_given :: proc(t:^testing.T) {
    b:Billboards
    defer core.value_free(&b,type_info_of(Billboards))
    texture:=Texture_Handle(3)
    testing.expect(t,billboard_add(&b,{center={1,2,3},size={0.5,2},color={1,0.5,0.25,0.8},facing=.Axis,axis={0,1,0},roll=0.3,texture=texture,emission=2,soft=0.1,additive=true}))
    testing.expect(t,billboard_add(&b,{center={4,5,6},size={1,1},color=1,uv={0.5,0,1,0.5}}))
    q:=b.quads[0]
    testing.expect_value(t,q.center_width,[4]f32{1,2,3,0.5})
    testing.expect_value(t,q.axis_height,[4]f32{0,1,0,2})
    testing.expect_value(t,q.uv,[4]f32{0,0,1,1})
    testing.expect(t,q.look.xyz==[3]f32{2,0.1,0.3})
    bits:=transmute(u32)q.look.w
    testing.expect_value(t,bits&(1<<abi.BILLBOARD_TEXTURE_BITS-1),texture_index(texture)+1)
    testing.expect_value(t,Billboard_Facing((bits>>abi.BILLBOARD_FACING_SHIFT)&3),Billboard_Facing.Axis)
    testing.expect(t,bits&abi.BILLBOARD_ADDITIVE!=0)
    testing.expect_value(t,b.quads[1].uv,[4]f32{0.5,0,1,0.5})
    testing.expect_value(t,transmute(u32)b.quads[1].look.w,0)

    line:=[3]Ribbon_Point{{position={0,0,0},width=0.2,color=1,u=0},{position={1,0,0},width=0.1,color=1,u=0.5},{position={2,0,0},width=0,color={1,1,1,0},u=1}}
    testing.expect(t,ribbon_add(&b,line[:],{emission=1,additive=true}))
    testing.expect(t,ribbon_add(&b,line[:2]))
    testing.expect_value(t,len(b.points),5)
    for p,i in b.points {
        last:=transmute(u32)p.look.w&abi.BILLBOARD_RIBBON_END!=0
        testing.expectf(t,last==(i==2 || i==4),"point %d ends its ribbon only as its last",i)
    }
    testing.expect_value(t,b.points[1].position_width,[4]f32{1,0,0,0.1})
    testing.expect_value(t,b.points[1].look.z,f32(0.5))
    testing.expect(t,transmute(u32)b.points[0].look.w&abi.BILLBOARD_ADDITIVE!=0 && transmute(u32)b.points[3].look.w&abi.BILLBOARD_ADDITIVE==0)
}

// What is not finite or negative where a length is meant draws nothing and
// leaves the lists as they were; so do a ribbon of one point and no storage.
@(test)
billboards_refuse_hostile_numbers :: proc(t:^testing.T) {
    b:Billboards
    defer core.value_free(&b,type_info_of(Billboards))
    nan,inf:=math.nan_f32(),math.inf_f32(1)
    good:=Billboard{center={0,1,0},size={1,1},color=1}
    quads:=[?]Billboard{
        {center={nan,0,0},size={1,1},color=1},
        {center={0,0,0},size={-1,1},color=1},
        {center={0,0,0},size={1,inf},color=1},
        {center={0,0,0},size={1,1},color={1,nan,1,1}},
        {center={0,0,0},size={1,1},color=1,axis={0,inf,0}},
        {center={0,0,0},size={1,1},color=1,roll=nan},
        {center={0,0,0},size={1,1},color=1,uv={0,0,nan,1}},
        {center={0,0,0},size={1,1},color=1,emission=-1},
        {center={0,0,0},size={1,1},color=1,soft=nan},
    }
    for q,i in quads {testing.expectf(t,!billboard_add(&b,q),"quad %d is refused",i)}
    testing.expect(t,!billboard_add(nil,good))
    testing.expect_value(t,len(b.quads),0)
    line:=[2]Ribbon_Point{{position={0,0,0},width=1,color=1},{position={1,0,0},width=1,color=1}}
    ribbons:=[?]struct{points:[2]Ribbon_Point,count:int,look:Ribbon_Look}{
        {line,1,{}},
        {{line[0],{position={nan,0,0},width=1,color=1}},2,{}},
        {{line[0],{position={1,0,0},width=-0.5,color=1}},2,{}},
        {{line[0],{position={1,0,0},width=1,color=1,u=inf}},2,{}},
        {line,2,{soft=-1}},
        {line,2,{emission=nan}},
    }
    for &r,i in ribbons {testing.expectf(t,!ribbon_add(&b,r.points[:r.count],r.look),"ribbon %d is refused",i)}
    testing.expect(t,!ribbon_add(nil,line[:]))
    testing.expect(t,len(b.points)==0 && b.dropped==0)
}

// A frame takes at most its capacities: what does not fit is counted and
// reported, a ribbon goes whole or not at all, and after the first frame
// that gives them nothing allocates, giving or taking them.
@(test)
billboards_keep_their_room_and_report_what_did_not_fit :: proc(t:^testing.T) {
    b:Billboards
    drawn:Billboards_Drawn
    defer core.value_free(&b,type_info_of(Billboards))
    defer billboards_drawn_free(&drawn)
    problems:core.Problems
    defer core.value_free(&problems,type_info_of(core.Problems))
    quad:=Billboard{size={1,1},color=1}
    many:[64]Ribbon_Point
    for &p,i in many {p={position={f32(i),0,0},width=1,color=1}}
    give :: proc(b:^Billboards,quad:Billboard,many:[]Ribbon_Point) -> (quads,ribbons:int) {
        for _ in 0..<BILLBOARD_CAPACITY+3 {if billboard_add(b,quad) {quads+=1}}
        for _ in 0..<RIBBON_POINT_CAPACITY/len(many)+1 {if ribbon_add(b,many) {ribbons+=1}}
        return
    }
    quads,ribbons:=give(&b,quad,many[:])
    testing.expect(t,quads==BILLBOARD_CAPACITY && ribbons==RIBBON_POINT_CAPACITY/len(many))
    testing.expect_value(t,b.dropped,3+len(many))
    billboards_submit(&b,&drawn,{},nil,&problems)
    testing.expect(t,core.problem_find(&problems,core.NONE,"render.billboards_capacity")!=nil,"what did not fit is reported")
    testing.expect(t,drawn.quad_count==BILLBOARD_CAPACITY && drawn.point_count==RIBBON_POINT_CAPACITY,"the views draw what fit")
    testing.expect(t,len(b.quads)==0 && len(b.points)==0 && b.dropped==0,"the next frame starts empty")
    testing.expect(t,transmute(u32)drawn.points[len(many)-1].look.w&abi.BILLBOARD_RIBBON_END!=0)

    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    give(&b,quad,many[:])
    billboards_submit(&b,&drawn,{},nil,nil)
    billboards_submit(&b,&drawn,{},nil,nil)
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
    testing.expect(t,drawn.quad_count==0 && drawn.point_count==0,"a frame that gives none draws none")
}

// The cell of an atlas is the rect of Billboard.uv it covers, by column and
// row or by an index that wraps around the cells; an atlas of no cells, or a
// cell outside it, shows all of the texture.
@(test)
the_cells_of_an_atlas_are_rects_of_its_texture :: proc(t:^testing.T) {
    all:=[4]f32{0,0,1,1}
    cells:=[]struct{cells:[2]int,col,row:int,uv:[4]f32}{
        {{1,1},0,0,all},
        {{4,2},0,0,{0,0,0.25,0.5}},
        {{4,2},3,1,{0.75,0.5,1,1}},
        {{4,2},1,0,{0.25,0,0.5,0.5}},
        {{4,2},4,0,all},
        {{4,2},0,2,all},
        {{4,2},-1,0,all},
        {{4,2},0,-1,all},
        {{0,2},0,0,all},
        {{4,-2},0,0,all},
        {{max(int),1},0,0,all},
        {{ATLAS_CELLS_MAX+1,1},0,0,all},
        {{min(int),min(int)},0,0,all},
    }
    for c in cells {
        uv:=atlas_uv(c.cells,c.col,c.row)
        testing.expectf(t,uv==c.uv,"%v at %d,%d: %v, not %v",c.cells,c.col,c.row,uv,c.uv)
    }
    indices:=[]struct{cells:[2]int,index:int,uv:[4]f32}{
        {{4,2},0,{0,0,0.25,0.5}},
        {{4,2},5,{0.25,0.5,0.5,1}},
        {{4,2},7,{0.75,0.5,1,1}},
        {{4,2},8,{0,0,0.25,0.5}},
        {{4,2},-1,{0.75,0.5,1,1}},
        {{4,2},-9,{0.75,0.5,1,1}},
        {{4,2},max(int),{0.75,0.5,1,1}},
        {{4,2},min(int),{0,0,0.25,0.5}},
        {{0,0},3,all},
        {{-4,-2},3,all},
        {{max(int),max(int)},3,all},
    }
    for c in indices {
        uv:=atlas_cell_uv(c.cells,c.index)
        testing.expectf(t,uv==c.uv,"%v at %d: %v, not %v",c.cells,c.index,uv,c.uv)
    }
}
