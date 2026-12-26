package terrain

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:core"

// The copy of the border a node of a Heightfield is built with, with the
// memory ending at each request in turn: the build does not start, and its
// slot stays free for the frame that tries it again. With memory enough the
// build runs: the tests of the nodes cover it.
@(test)
a_build_without_memory_for_its_border_does_not_start_and_leaves_its_slot_free :: proc(t:^testing.T) {
    owner:=context.allocator
    failure:=Failing_Allocator{owner=owner}
    border:Piece_Border
    defer piece_border_destroy(&border)
    for i in 0..<4 {
        append(&border.sides[i],1,2,3)
        append(&border.corners[i],4)
    }
    data:Terrain_Data
    entry:Data_Source
    slot:Work_Slot
    for served in 0..<8 {
        failure.remaining=served
        context.allocator={failing_allocator,&failure}
        started:=work_build(&data,&slot,&entry,core.NONE,0,{},false,false,core.Phase(0),{},&border)
        context.allocator=owner
        piece_border_destroy(&slot.border)
        slot.border={}
        if !testing.expectf(t,!started && slot.kind==.None,"with %d requests served the build starts, or its slot is taken",served) {break}
    }
}

// The source a head starts where none is loaded, with the memory ending at
// each request in turn: Out_Of_Memory with nothing loaded, and with memory
// enough the source is among the loaded.
@(test)
a_head_without_memory_loads_no_source :: proc(t:^testing.T) {
    failure:=Failing_Allocator{owner=context.allocator,remaining=-1}
    limited:=runtime.Allocator{failing_allocator,&failure}
    shape:Source
    if !testing.expect(t,source_make(&shape,.Heightfield,{9,1,9},1,4)) {return}
    head:=Head{origin=shape.origin,info=shape.info}
    source_destroy(&shape)
    bytes:[HEAD_BYTES]u8
    mem.copy_non_overlapping(&bytes,&head,HEAD_BYTES)
    data:Terrain_Data
    data.settings.sources=4
    data.entries=make([dynamic]Data_Source,limited)
    defer terrain_data_free(&data)
    loaded,refused:=false,false
    for served:=0;!loaded && served<256;served+=1 {
        failure.remaining=served
        entry,error:=replay_head(&data,nil,{kind=.Head,source={7,7},whole=true,values=bytes[:]},limited)
        failure.remaining=-1
        loaded=error==.None
        if loaded {
            testing.expect(t,entry!=nil && len(data.entries)==1 && data.samples>0,"the source is among the loaded")
            break
        }
        refused=true
        testing.expectf(t,error==.Out_Of_Memory && len(data.entries)==0 && data.samples==0,"with %d requests served: %v, %d sources loaded",served,error,len(data.entries))
    }
    testing.expect(t,loaded && refused,"refused without memory, and loaded with it")
}

// The builds of a slot, each let go as a call takes it: once one of common
// size ran, the next of its size asks its buffers for nothing, and one far
// larger leaves the slot with no more than CHUNK_MESH_KEEP.
@(test)
a_slot_keeps_the_room_of_a_common_build_and_gives_back_a_large_one :: proc(t:^testing.T) {
    s:Source;defer source_destroy(&s)
    testing.expect(t,source_make(&s,.Volume,{129,65,129},1,16))
    testing.expect(t,grid_prepare(&s.field,{},{128,64,128},s.allocator))
    for z in 0..<129 {for y in 0..<65 {for x in 0..<129 {
        value:=f32(y)-30+4*math.sin(f32(x)*0.9)*math.cos(f32(z)*0.8)
        block_set(&s.field,{x,y,z},clamp(value,-4,4))
    }}}
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    slot:Work_Slot
    chunk_mesh_init(&slot.mesh,mem.tracking_allocator(&track))
    defer chunk_mesh_destroy(&slot.mesh)
    Case :: struct {cells:int,large,warm:bool}
    for c in ([]Case{{16,false,false},{16,false,true},{128,true,false},{16,false,false},{16,false,true}}) {
        chunk_mesh_clear(&slot.mesh)
        asked:=track.total_allocation_count
        low:=[3]int{0,16,0}
        testing.expect(t,chunk_volume_surface(&s,low,low+{c.cells,min(c.cells,32),c.cells},&slot.mesh,false,{}))
        testing.expectf(t,!c.warm || track.total_allocation_count==asked,"%v asks %d times",c,track.total_allocation_count-asked)
        testing.expect(t,chunk_render_prepare(&slot.mesh,{renderer=true}))
        testing.expectf(t,(chunk_mesh_bytes(&slot.mesh)>CHUNK_MESH_KEEP)==c.large,"%v holds %d bytes",c,chunk_mesh_bytes(&slot.mesh))
        work_release(&slot)
        testing.expectf(t,track.current_memory_allocated<=CHUNK_MESH_KEEP,"%v leaves %d bytes",c,track.current_memory_allocated)
        testing.expect(t,!slot.mesh.render_ready)
    }
}

// The tangents of a piece are unit and across their normals whichever way
// its surface faces, the walls of a Volume among them.
@(test)
the_tangents_of_a_piece_lie_across_its_normals :: proc(t:^testing.T) {
    normals:=[?][3]f32{{0,1,0},{0,-1,0},{1,0,0},{-1,0,0},{0,0,1},{0,0,-1},linalg.normalize([3]f32{1,1e-4,0}),linalg.normalize([3]f32{1,2,-3})}
    tangents:[len(normals)][4]f32
    piece_tangents(normals[:],tangents[:])
    for n,i in normals {
        tangent:=tangents[i].xyz
        testing.expectf(t,abs(linalg.length(tangent)-1)<1e-4 && abs(linalg.dot(tangent,n))<1e-3 && tangents[i].w==1,"%v: %v",n,tangents[i])
    }
}
