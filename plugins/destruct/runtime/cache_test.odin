package destruct

import "core:testing"
import "mirai:core"
import "mirai:host"
import phys "plugins:physics/runtime"
import "mirai:std/base"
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

// A slot another piece takes releases the mesh made for the piece it held: the assets no longer know it. The
// piece it was made for keeps it.
@(test)
a_visual_another_piece_takes_releases_the_mesh_of_the_piece_before :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"destruct-visual-take")
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    cache:Destruct_Cache
    if !testing.expect(t,cache_make(&cache,{pieces=8,bodies=4})) {return}
    defer cache_free(&cache)
    entry:Entry
    entry.slots=1
    defer entry_free(&entry)
    at:=visual_add(&entry)
    if !testing.expect(t,at>=0 && geom.cube_build(&entry.visuals[at].geometry)) {return}
    first:=phys.Piece_Info{id=1,source=-1,parent=-1,volume=1}
    visual_take(&cache,&assets,&entry,at,first)
    made:=visual_mesh_of(&assets,&entry,&entry.visuals[at])
    if !testing.expect(t,made!={} && host.assets_mesh_generated(&assets,made)) {return}
    visual_take(&cache,&assets,&entry,at,first)
    testing.expect(t,entry.visuals[at].mesh==made && host.assets_mesh_generated(&assets,made),"the piece it was made for keeps it")
    visual_take(&cache,&assets,&entry,at,{id=2,source=-1,parent=-1,volume=0.5,center={0.25,0,0}})
    testing.expect(t,entry.visuals[at].mesh=={} && !host.assets_mesh_generated(&assets,made),"the mesh of the piece before is released")
    testing.expect_value(t,assets.stats.generated,0)
}

// A rollback that cuts a piece by another plane changes the geometry of its halves: a half cut before by
// a plane is sliced again by that plane from its new geometry, not taken from the cut of the old one.
@(test)
a_half_of_a_piece_cut_again_otherwise_is_sliced_from_its_new_geometry :: proc(t:^testing.T) {
    cache:Destruct_Cache
    if !testing.expect(t,cache_make(&cache,{pieces=8,bodies=4})) {return}
    defer cache_free(&cache)
    entry:Entry
    entry.slots=2
    defer entry_free(&entry)
    problems:core.Problems
    visuals_source(&cache,nil,&problems,core.NONE,&entry,{{id=1,source=0,parent=-1,volume=1}})
    whole,_:=visual_find(&cache,&entry,1)
    if !testing.expect(t,whole!=nil && geom.cube_build(&whole.geometry)) {return}
    // The cube cut at x=offset, then its front half cut at y=0: the front of both is what the second takes.
    Cut :: struct {offset:f32,low:[3]f32}
    for cut in ([2]Cut{{0,{0,0,-.5}},{.2,{.2,0,-.5}}}) {
        half:=phys.Piece_Info{id=2,source=-1,parent=1,volume=0.5-cut.offset,center={0.25+cut.offset/2,0,0},cut_normal={1,0,0},cut_offset=cut.offset,front=true}
        if !testing.expectf(t,visual_cut(&cache,nil,&entry,half),"cut at %v",cut.offset) {return}
        quarter:=phys.Piece_Info{id=4,source=-1,parent=2,volume=half.volume/2,center={half.center.x,0.25,0},cut_normal={0,1,0},front=true}
        if !testing.expectf(t,visual_cut(&cache,nil,&entry,quarter),"cut at %v",cut.offset) {return}
        made,_:=visual_find(&cache,&entry,4)
        lo,hi:=geom.mesh_bounds(made.geometry.positions[:])
        testing.expectf(t,abs(lo.x-cut.low.x)<1e-5 && abs(lo.y-cut.low.y)<1e-5 && abs(hi.x-.5)<1e-5 && abs(hi.y-.5)<1e-5,"cut at %v: the quarter spans %v to %v",cut.offset,lo,hi)
    }
    testing.expect_value(t,problems.count,0)
}
