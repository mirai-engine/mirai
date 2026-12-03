package destruct

import "core:testing"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:std/geom"

// A piece cut in two is sliced once: both halves keep their geometry, so the second half, whichever comes
// first, finds its own made and takes it as it is. A piece finds its visual through its id alone
// (visual_of): a visual the map does not name for it is not found by looking through the others.
@(test)
a_cut_slices_its_piece_once_and_keeps_both_halves :: proc(t:^testing.T) {
    front:=phys.Piece_Info{id=2,source=-1,parent=1,volume=0.5,center={0,0.25,0},cut_normal={0,1,0},front=true}
    back:=phys.Piece_Info{id=3,source=-1,parent=1,volume=0.5,center={0,-0.25,0},cut_normal={0,1,0},front=false}
    for order in ([2][2]phys.Piece_Info{{front,back},{back,front}}) {
        cache:Destruct_Cache
        if !testing.expect(t,cache_make(&cache,{pieces=8,bodies=4})) {return}
        defer cache_free(&cache)
        entry:Entry
        entry.slots=2
        defer {
            for &visual in entry.visuals {geom.mesh_buffer_destroy(&visual.geometry)}
            delete(entry.visuals)
        }
        problems:core.Problems
        visuals_source(&cache,nil,&problems,core.NONE,&entry,{{id=1,source=0,parent=-1,volume=1}})
        whole,_:=visual_find(&cache,&entry,1)
        if !testing.expect(t,whole!=nil && geom.cube_build(&whole.geometry)) {return}
        if !testing.expect(t,visual_cut(&cache,nil,&entry,order[0])) {return}
        parent,_:=visual_find(&cache,&entry,1)
        halves:=parent.halves
        if !testing.expect(t,halves.x>=0 && halves.y>=0 && len(entry.visuals)==3,"the cut made both halves") {return}
        for half,side in halves {
            lo,hi:=geom.mesh_bounds(entry.visuals[half].geometry.positions[:])
            testing.expectf(t,len(entry.visuals[half].geometry.indices)>0 && (side==0?lo.y>-1e-5:hi.y<1e-5),"half %v is on its side of the plane: %v to %v",side,lo,hi)
        }
        // A mark in the half no piece took yet: a second slice would write it over.
        other:=halves[order[0].front?1:0]
        entry.visuals[other].geometry.positions[0].x=1e6
        if !testing.expect(t,visual_cut(&cache,nil,&entry,order[1])) {return}
        second,at:=visual_find(&cache,&entry,order[1].id)
        testing.expect(t,second!=nil && at==other && second.geometry.positions[0].x==1e6,"the second half takes the geometry the first cut made")
        testing.expect(t,len(entry.visuals)==3 && entry.visuals[cache.visual_of[1]].halves==halves)
        for piece in order {
            found,found_at:=visual_find(&cache,&entry,piece.id)
            testing.expect(t,found!=nil && cache.visual_of[piece.id]==found_at && found.piece==piece.id)
        }
        // Found through the map alone.
        held:=cache.visual_of[order[1].id]
        cache.visual_of[order[1].id]=-1
        missing,_:=visual_find(&cache,&entry,order[1].id)
        testing.expect(t,missing==nil && entry.visuals[held].piece==order[1].id,"a visual the map does not name is not looked for")
        cache.visual_of[order[1].id]=cache.visual_of[order[0].id]
        wrong,_:=visual_find(&cache,&entry,order[1].id)
        testing.expect(t,wrong==nil,"a visual that holds another piece is not that of the piece")
        testing.expect_value(t,problems.count,0)
    }
}
