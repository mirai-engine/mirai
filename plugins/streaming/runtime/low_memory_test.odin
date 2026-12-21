package streaming

import "base:runtime"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"

// An allocator that serves `remaining` requests of its owner and refuses the rest.
@(private)
Memory_Limit :: struct {owner:runtime.Allocator,remaining:int}

@(private)
memory_limit_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    limit:=(^Memory_Limit)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if limit.remaining<=0 {return nil,.Out_Of_Memory}
        limit.remaining-=1
    }
    return limit.owner.procedure(limit.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// What moves is followed by its entity index, one near the start and one far
// in the table, with the memory ending at each request in turn: the entity is
// left where it hangs with a problem, and with memory enough it is followed.
@(test)
what_moves_without_memory_to_follow_it_stays_where_it_hangs_with_a_problem :: proc(t:^testing.T) {
    w:Streaming_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    // A section without a box isolates the allocation for tracking the movers.
    section:=core.create(&w.entities)
    core.add(&w.references,section,scene.Scene_Reference{scene={1,1},loaded={1,1}})
    core.add(&w.worlds,section,core.World_Transform{transform={rotation=1,scale=1}})
    movers:[2]core.Entity
    for &mover,at in movers {
        // The second has a far index: other entities come before it.
        if at==1 {for _ in 0..<40 {core.create(&w.entities)}}
        mover=core.create(&w.entities)
        core.add(&w.parents,mover,core.Parent{section,i32(at)})
        core.add(&w.motions,mover,core.Motion{awake=true})
        core.add(&w.transforms,mover,core.Transform{{f32(at),0,0},1,{1,1,1}})
        core.add(&w.worlds,mover,core.World_Transform{transform={position={f32(at),0,0},rotation=1,scale=1}})
    }
    test_world_settle(&w)
    owner:=context.allocator
    limit:=Memory_Limit{owner=owner}
    for mover,at in movers {
        crossings:Streaming_Crossings
        // Only this one moves.
        for other in movers {core.free(&w.motions,other).awake=other==mover}
        test_world_settle(&w)
        index:=int(core.entity_index(mover))
        followed,refused:=false,false
        for served in 0..<4 {
            problems:core.Problems
            crossings.worlds={}
            limit.remaining=served
            context.allocator={memory_limit_proc,&limit}
            streaming_crossings(core.read(&w.motions),core.read(&w.references),core.read(&w.worlds),core.read(&w.roaming),core.read(&w.carried),core.ref(&w.hierarchy),&w.parents,&w.transforms,&w.places,&w.members,&crossings,&problems)
            context.allocator=owner
            limit.remaining=max(int)
            test_world_settle(&w)
            parent,_:=core.get(&w.parents,mover)
            testing.expect_value(t,parent.entity,section)
            if followed=index<len(crossings.homes) && crossings.homes[index].entity==mover;followed {
                testing.expectf(t,problems.count==0,"mover %d with %d requests served is followed with a problem",at,served)
                testing.expect_value(t,crossings.homes[index].section,section)
                break
            }
            refused=true
            testing.expect(t,core.problem_find(&problems,mover,"streaming.memory")!=nil)
            testing.expectf(t,problems.count==1 && len(crossings.homes)==0,"mover %d with %d requests served: %d problems, %d followed",at,served,problems.count,len(crossings.homes))
        }
        testing.expectf(t,followed && refused,"mover %d: left with a problem without memory, and followed with it",at)
        delete(crossings.homes)
    }
}
