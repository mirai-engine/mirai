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

// The builds of the slots, each let go as a call takes it: a slot builds again
// in the room it had, whatever the size, once what it makes for the renderer
// found its own, and a build takes the slot with the most room. Past
// WORK_ROOM together, one leaves nothing behind.
@(test)
the_slots_build_again_in_the_room_they_had_within_one_budget :: proc(t:^testing.T) {
    s:Source;defer source_destroy(&s)
    testing.expect(t,source_make(&s,.Volume,{129,65,129},1,32))
    testing.expect(t,grid_prepare(&s.field,{},{128,64,128},s.allocator))
    for z in 0..<129 {for y in 0..<65 {for x in 0..<129 {
        value:=f32(y)-30+4*math.sin(f32(x)*0.9)*math.cos(f32(z)*0.8)
        block_set(&s.field,{x,y,z},clamp(value,-4,4))
    }}}
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    q:=quad_of(&s)
    testing.expect(t,source_coarse_build(&s))
    slots:=new([3]Work_Slot)
    defer free(slots)
    work:[3]^Work_Slot
    for &slot,i in slots {
        chunk_mesh_init(&slot.mesh,mem.tracking_allocator(&track))
        slot.scratch.backing_allocator,slot.limits.renderer=mem.tracking_allocator(&track),true
        work[i]=&slot
    }
    defer for &slot in slots {chunk_mesh_destroy(&slot.mesh);runtime.arena_destroy(&slot.scratch)}
    data:=Terrain_Data{work=work[:]}
    build :: proc(t:^testing.T,s:^Source,q:^Quad,slot:^Work_Slot,index:int) {
        testing.expect(t,index<q.first[1]?chunk_build(s,chunk_coord(s,index),&slot.mesh):node_build(s,q,index,{},nil,&slot.mesh))
        work_render(slot,false)
        testing.expect(t,slot.mesh.render_ready && slot.scratch.total_used==0)
    }
    root:=q.first[q.depth]
    for index in ([2]int{0,root}) {
        for round in 0..<8 {
            asked:=track.total_allocation_count
            build(t,&s,&q,&slots[0],index)
            work_release(&data,&slots[0])
            testing.expectf(t,round<5 || track.total_allocation_count==asked,"build %d of piece %d asks %d times",round,index,track.total_allocation_count-asked)
            testing.expect(t,!slots[0].mesh.render_ready)
        }
    }
    held:=chunk_mesh_bytes(&slots[0].mesh)+int(slots[0].scratch.total_capacity)
    testing.expectf(t,held>2<<20 && data.room==held && int(track.current_memory_allocated)<=held+(64<<10),"a root leaves %d bytes, %d counted, %d asked for",held,data.room,track.current_memory_allocated)
    testing.expect(t,work_slot(&data,true,false,build=true)==&slots[0] && work_slot(&data,true,false)==&slots[1],"a build takes the room, a page leaves it")
    // The rest of the budget is taken by others: what no longer fits goes.
    data.room+=WORK_ROOM-held
    before:=track.current_memory_allocated
    build(t,&s,&q,&slots[1],root)
    testing.expect(t,track.current_memory_allocated>before)
    work_release(&data,&slots[1])
    testing.expectf(t,track.current_memory_allocated<=before+(64<<10) && slots[1].room==0 && data.room==WORK_ROOM,"%d bytes past the budget stay",track.current_memory_allocated-before)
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
