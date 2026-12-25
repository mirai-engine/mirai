package jobs

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:std/base"

@(private="file")
TEST_THREADS :: 3

@(test)
a_job_served_in_another_steps_wait_keeps_its_submitters_tag :: proc(t:^testing.T) {
    when !base.PROFILE_COMPILED {return}
    p:base.Profile
    if !testing.expect(t,base.profile_init(&p,{threads=1,zones_per_thread=8})) {return}
    defer base.profile_destroy(&p)
    js:Job_System
    if !testing.expect(t,system_init(&js,{threads=0})) {return}
    defer system_destroy(&js)
    system_profile_set(&js,&p)
    counter:Counter
    a:=base.profile_begin(&p,OWNER,"submit")
    base.profile_tag_set(a,11)
    run(&js,OWNER,.Frame,proc(_:rawptr,_:int) {},nil,&counter)
    base.profile_end(a)
    b:=base.profile_begin(&p,OWNER,"other")
    base.profile_tag_set(b,22)
    wait(&js,OWNER,&counter)
    wait(&js,OWNER,&counter)
    base.profile_end(b)
    zones:[8]base.Profile_Zone
    // The owner serviced the counter itself. No time was spent waiting for another worker.
    if !testing.expect_value(t,base.profile_read(&p,OWNER,zones[:]),3) {return}
    testing.expect(t,zones[1].name=="job" && zones[1].depth==1 && zones[1].tag==11)
    testing.expect(t,zones[2].name=="other" && zones[2].depth==0 && zones[2].tag==22)
}

@(private="file")
Tally :: struct {
    js:^Job_System,
    sum:i64,
    hits:[]i32,
    busy:[8]i32,
    overlaps:i32,
    bad_worker:i32,
    depth:int,
}

@(private="file")
tally_enter :: proc(tally:^Tally,worker:int) {
    if worker<0 || worker>=worker_count(tally.js) {intrinsics.atomic_add(&tally.bad_worker,1);return}
    if intrinsics.atomic_add(&tally.busy[worker],1)!=0 {intrinsics.atomic_add(&tally.overlaps,1)}
}
@(private="file")
tally_leave :: proc(tally:^Tally,worker:int) {
    if worker>=0 && worker<worker_count(tally.js) {intrinsics.atomic_sub(&tally.busy[worker],1)}
}

@(private="file")
add_one :: proc(tally:^Tally,worker:int) {
    tally_enter(tally,worker)
    intrinsics.atomic_add(&tally.sum,1)
    tally_leave(tally,worker)
}

@(private="file")
mark_range :: proc(tally:^Tally,first,last:int,worker:int) {
    for i in first..<last {intrinsics.atomic_add(&tally.hits[i],1)}
}

@(test)
jobs_run_on_the_workers_and_the_counter_waits_for_them :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    testing.expect_value(t,worker_count(&js),TEST_THREADS+1)
    tally:=Tally{js=&js}
    counter:Counter
    for _ in 0..<5000 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
    wait(&js,OWNER,&counter)
    testing.expect_value(t,tally.sum,i64(5000))
    testing.expect_value(t,counter.pending,i32(0))
    testing.expect_value(t,tally.bad_worker,i32(0))
    testing.expect_value(t,tally.overlaps,i32(0))
    testing.expect(t,system_stats(&js).executed>=5000)
}

@(private="file")
Refusing :: struct {calls:i32}

// What a caller may leave in its context: an allocator no other thread may call.
@(private="file")
refusing_allocator :: proc(refusing:^Refusing) -> runtime.Allocator {
    return {data=refusing,procedure=proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old:rawptr,old_size:int,loc:=#caller_location) -> ([]u8,runtime.Allocator_Error) {
        intrinsics.atomic_add(&(^Refusing)(data).calls,1)
        return nil,.Out_Of_Memory
    }}
}

@(private="file")
Gathering :: struct {
    arrived,failed:i32,
    allocators:[TEST_THREADS+1]runtime.Allocator,
    hints:[TEST_THREADS+1]int,
}

// Allocates as a job does, and holds its thread until every thread of the system has one.
@(private="file")
gather :: proc(gathering:^Gathering,worker:int) {
    gathering.allocators[worker]=context.allocator
    gathering.hints[worker]=context.user_index
    block,error:=make([]u8,64)
    if error!=nil {intrinsics.atomic_add(&gathering.failed,1)}
    delete(block)
    intrinsics.atomic_add(&gathering.arrived,1)
    start:=time.tick_now()
    for intrinsics.atomic_load(&gathering.arrived)<TEST_THREADS && time.tick_since(start)<20*time.Second {intrinsics.cpu_relax()}
}

@(test)
the_threads_of_the_system_allocate_from_its_allocator_and_never_from_the_one_of_its_maker :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    system:=context.allocator
    refusing:Refusing
    js:Job_System
    made:bool
    {
        context.allocator=refusing_allocator(&refusing)
        made=system_init(&js,{threads=TEST_THREADS,allocator=system})
    }
    if !testing.expect(t,made) {return}
    defer system_destroy(&js)
    gathering:Gathering
    counter:Counter
    for _ in 0..<TEST_THREADS {run(&js,OWNER,.Frame,gather,&gathering,&counter)}
    // The owner takes none: it waits only once each thread holds one.
    start:=time.tick_now()
    for intrinsics.atomic_load(&gathering.arrived)<TEST_THREADS && time.tick_since(start)<20*time.Second {time.sleep(time.Millisecond)}
    wait(&js,OWNER,&counter)
    testing.expect_value(t,gathering.arrived,i32(TEST_THREADS))
    testing.expect_value(t,gathering.failed,i32(0))
    testing.expect_value(t,refusing.calls,i32(0))
    for worker in 1..=TEST_THREADS {
        testing.expect(t,gathering.allocators[worker]==system,"a thread of the system has another allocator")
        when base.PROFILE_COMPILED {testing.expect_value(t,gathering.hints[worker],worker)}
    }
}

@(test)
system_without_threads_runs_everything_on_the_owner :: proc(t:^testing.T) {
    js:Job_System
    testing.expect(t,system_init(&js,{}))
    defer system_destroy(&js)
    testing.expect_value(t,worker_count(&js),1)
    tally:=Tally{js=&js}
    run(&js,OWNER,.Frame,add_one,&tally)
    testing.expect_value(t,tally.sum,i64(1))
    counter:Counter
    for i in 0..<100 {run(&js,OWNER,Class(i%2),add_one,&tally,&counter)}
    testing.expect_value(t,tally.sum,i64(1))
    wait(&js,OWNER,&counter)
    testing.expect_value(t,tally.sum,i64(101))
    stats:=system_stats(&js)
    testing.expect_value(t,stats.stolen,u64(0))
    testing.expect_value(t,stats.sleeps,u64(0))
}

@(test)
parallel_for_visits_every_index_exactly_once :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    tally:=Tally{js=&js,hits=make([]i32,100_003)}
    defer delete(tally.hits)
    for grain in ([]int{1,7,64,4096,1_000_000}) {
        mem.zero_slice(tally.hits)
        parallel_for(&js,OWNER,len(tally.hits),grain,mark_range,&tally)
        wrong:=0
        for hit in tally.hits {if hit!=1 {wrong+=1}}
        testing.expectf(t,wrong==0,"grain %d: %d indices not visited exactly once",grain,wrong)
    }
    parallel_for(&js,OWNER,0,16,mark_range,&tally)
    parallel_for(&js,OWNER,-5,16,mark_range,&tally)
    testing.expect_value(t,tally.hits[0],i32(1))
}

@(private="file")
Ranges :: struct {grain:int,firsts,lasts:[]int,values:[]u64}

@(private="file")
record_range :: proc(ranges:^Ranges,first,last:int,worker:int) {
    k:=first/ranges.grain
    ranges.firsts[k]=first;ranges.lasts[k]=last
    value:=u64(0xcbf29ce484222325)
    for i in first..<last {value=(value~u64(i))*0x100000001b3}
    ranges.values[k]=value
}

@(test)
parallel_for_gives_the_same_ranges_and_results_with_and_without_threads :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    COUNT :: 10_000
    GRAIN :: 37
    RANGES :: (COUNT+GRAIN-1)/GRAIN
    results:[2]Ranges
    for &ranges,pass in results {
        ranges={GRAIN,make([]int,RANGES),make([]int,RANGES),make([]u64,RANGES)}
        js:Job_System
        testing.expect(t,system_init(&js,{threads=pass==0?0:TEST_THREADS}))
        parallel_for(&js,OWNER,COUNT,GRAIN,record_range,&ranges)
        system_destroy(&js)
    }
    defer for ranges in results {delete(ranges.firsts);delete(ranges.lasts);delete(ranges.values)}
    for k in 0..<RANGES {
        testing.expect_value(t,results[0].firsts[k],k*GRAIN)
        testing.expect_value(t,results[0].lasts[k],min((k+1)*GRAIN,COUNT))
        testing.expect_value(t,results[1].firsts[k],results[0].firsts[k])
        testing.expect_value(t,results[1].lasts[k],results[0].lasts[k])
        testing.expect_value(t,results[1].values[k],results[0].values[k])
    }
}

@(private="file")
nested_outer :: proc(tally:^Tally,first,last:int,worker:int) {
    tally_enter(tally,worker)
    for _ in first..<last {
        tally_leave(tally,worker)
        if tally.depth>0 {
            inner:=Tally{js=tally.js,depth=tally.depth-1}
            parallel_for(tally.js,worker,8,1,nested_outer,&inner)
            intrinsics.atomic_add(&tally.sum,inner.sum)
        } else {
            intrinsics.atomic_add(&tally.sum,1)
        }
        tally_enter(tally,worker)
    }
    tally_leave(tally,worker)
}

@(test)
nested_parallel_for_completes_under_stress :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS,queue_capacity=64}))
    defer system_destroy(&js)
    for round in 0..<20 {
        tally:=Tally{js=&js,depth=3}
        parallel_for(&js,OWNER,8,1,nested_outer,&tally)
        testing.expectf(t,tally.sum==8*8*8*8,"round %d: %d",round,tally.sum)
        testing.expect_value(t,tally.overlaps,i32(0))
        testing.expect_value(t,tally.bad_worker,i32(0))
    }
}

@(private="file")
Tree :: struct {tally:^Tally,depth:int,class:Class}

@(private="file")
tree_job :: proc(tree:^Tree,worker:int) {
    tally:=tree.tally
    tally_enter(tally,worker)
    defer tally_leave(tally,worker)
    intrinsics.atomic_add(&tally.sum,1)
    if tree.depth==0 {return}
    children:=[3]Tree{{tally,tree.depth-1,tree.class},{tally,tree.depth-1,tree.class},{tally,tree.depth-1,tree.class}}
    counter:Counter
    for &child in children {run(tally.js,worker,tree.class,tree_job,&child,&counter)}
    tally_leave(tally,worker)
    wait(tally.js,worker,&counter)
    tally_enter(tally,worker)
}

// A job that waits for jobs of its own class runs them itself when no other
// thread may: background places are fewer than the trees that wait.
@(test)
jobs_that_queue_and_wait_for_jobs_of_their_class_complete_under_stress :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    for class in Class {
        for threads in ([]int{0,1,2,TEST_THREADS}) {
            js:Job_System
            testing.expect(t,system_init(&js,{threads=threads,queue_capacity=16}))
            for round in 0..<10 {
                tally:=Tally{js=&js}
                roots:=[4]Tree{{&tally,6,class},{&tally,6,class},{&tally,6,class},{&tally,6,class}}
                counter:Counter
                for &root in roots {run(&js,OWNER,class,tree_job,&root,&counter)}
                wait(&js,OWNER,&counter)
                testing.expectf(t,tally.sum==4*(729*3-1)/2,"%v threads %d round %d: %d",class,threads,round,tally.sum)
                testing.expect_value(t,tally.overlaps,i32(0))
            }
            system_destroy(&js)
        }
    }
}

@(private="file")
Blocker :: struct {owner:int,release,started,on_owner:i32}

// Holds its thread until released, as a navmesh build or a disk write would.
@(private="file")
blocker :: proc(b:^Blocker,worker:int) {
    if sync.current_thread_id()==b.owner {intrinsics.atomic_add(&b.on_owner,1)}
    intrinsics.atomic_add(&b.started,1)
    start:=time.tick_now()
    for intrinsics.atomic_load(&b.release)==0 && time.tick_since(start)<30*time.Second {intrinsics.cpu_relax()}
}

// The owner waits for frame work again and again while background jobs that
// do not end fill every place: it never takes one, one thread stays free for
// frames, and the jobs left queued start only when a place frees.
@(test)
waiting_for_frame_work_never_runs_a_background_job :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    b:=Blocker{owner=sync.current_thread_id()}
    background:Counter
    for _ in 0..<2*TEST_THREADS {run(&js,OWNER,.Background,blocker,&b,&background)}
    tally:=Tally{js=&js,hits=make([]i32,256)}
    defer delete(tally.hits)
    for _ in 0..<2000 {
        parallel_for(&js,OWNER,len(tally.hits),1,mark_range,&tally)
        counter:Counter
        for _ in 0..<8 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
        wait(&js,OWNER,&counter)
    }
    testing.expect_value(t,intrinsics.atomic_load(&b.on_owner),i32(0))
    // A worker kept busy with frame work until the last round takes its place only now.
    for start:=time.tick_now();intrinsics.atomic_load(&b.started)<i32(TEST_THREADS-1) && time.tick_since(start)<10*time.Second; {intrinsics.cpu_relax()}
    testing.expect_value(t,intrinsics.atomic_load(&b.started),i32(TEST_THREADS-1))
    for hit in tally.hits {testing.expect_value(t,hit,i32(2000))}
    testing.expect_value(t,tally.sum,i64(2000*8))
    intrinsics.atomic_store(&b.release,1)
    wait(&js,OWNER,&background)
    testing.expect_value(t,intrinsics.atomic_load(&b.started),i32(2*TEST_THREADS))
}

@(private="file")
Bake :: struct {done:i32}

@(private="file")
bake_step :: proc(bake:^Bake,worker:int) {
    start:=time.tick_now()
    for time.tick_since(start)<time.Millisecond {intrinsics.cpu_relax()}
    intrinsics.atomic_add(&bake.done,1)
}

// Frames that follow each other with no gap do not starve background work.
@(test)
background_jobs_finish_while_frames_run_back_to_back :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    bake:Bake
    background:Counter
    for _ in 0..<64 {run(&js,OWNER,.Background,bake_step,&bake,&background)}
    tally:=Tally{js=&js,hits=make([]i32,4096)}
    defer delete(tally.hits)
    start:=time.tick_now()
    for pending(&background) && time.tick_since(start)<30*time.Second {
        parallel_for(&js,OWNER,len(tally.hits),1,mark_range,&tally)
    }
    testing.expect(t,!pending(&background),"the background jobs finished while the frames ran")
    testing.expect_value(t,intrinsics.atomic_load(&bake.done),i32(64))
}

@(test)
job_whose_queue_is_full_runs_in_its_caller :: proc(t:^testing.T) {
    js:Job_System
    testing.expect(t,system_init(&js,{queue_capacity=4}))
    defer system_destroy(&js)
    tally:=Tally{js=&js}
    counter:Counter
    for _ in 0..<10 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
    testing.expect_value(t,tally.sum,i64(6))
    testing.expect_value(t,system_stats(&js).queue_full,u64(6))
    wait(&js,OWNER,&counter)
    testing.expect_value(t,tally.sum,i64(10))
}

@(private="file")
Temp_Probe :: struct {failed,succeeded:i32}

// A job grows past the first block when it needs to, and the guard of Odin
// gives back what was asked inside it.
@(private="file")
temp_job :: proc(probe:^Temp_Probe,first,last:int,worker:int) {
    small,small_error:=make([]u8,600,context.temp_allocator)
    big,big_error:=make([]u8,4096,context.temp_allocator)
    arena:=&runtime.global_default_temp_allocator_data.arena
    block,used:=arena.curr_block,arena.curr_block.used
    {
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        _,_=make([]u8,8192,context.temp_allocator)
    }
    scoped:=arena.curr_block==block && block.used==used
    if small_error!=nil || big_error!=nil || len(small)!=600 || len(big)!=4096 || !scoped {intrinsics.atomic_add(&probe.failed,1)} else {
        small[599],big[4095]=1,1
        intrinsics.atomic_add(&probe.succeeded,1)
    }
}

@(test)
temporary_memory_of_a_job_grows_when_needed_and_is_released_after_it :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS,temp_bytes=1024}))
    defer system_destroy(&js)
    probe:Temp_Probe
    parallel_for(&js,OWNER,500,1,temp_job,&probe)
    testing.expect_value(t,probe.succeeded,i32(500))
    testing.expect_value(t,probe.failed,i32(0))
    stats:=system_stats(&js)
    testing.expect(t,stats.temp_peak>=600+4096)
}

// A job past the first block of its thread takes more from the allocator and
// gives all of it back as it ends; one within it asks for nothing.
@(test)
temporary_memory_past_the_first_block_returns_to_the_allocator :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,runtime.heap_allocator())
    defer mem.tracking_allocator_destroy(&track)
    js:Job_System
    if !testing.expect(t,system_init(&js,{threads=2,temp_bytes=64<<10,allocator=mem.tracking_allocator(&track)})) {return}
    defer system_destroy(&js)
    Case :: struct {bytes,count:int,grows:bool}
    for c in ([]Case{{1<<10,16,false},{4<<20,4,true},{100<<10,40,true},{1<<10,16,false}}) {
        c:=c
        held,asked:=track.current_memory_allocated,track.total_allocation_count
        counters:[8]Counter
        // The owner does not help: its temporary memory is of its own thread.
        for &counter in counters {
            run(&js,OWNER,.Background,proc(c:^Case,worker:int) {
                for _ in 0..<c.count {_,_=make([]u8,c.bytes,context.temp_allocator)}
            },&c,&counter)
        }
        for &counter in counters {for pending(&counter) {thread.yield()}}
        testing.expectf(t,track.current_memory_allocated==held,"%v leaves %d bytes",c,track.current_memory_allocated-held)
        testing.expectf(t,(track.total_allocation_count>asked)==c.grows,"%v asked the allocator %d times",c,track.total_allocation_count-asked)
    }
}

@(test)
destroying_the_system_runs_what_is_still_queued :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    tally:=Tally{js=&js}
    for _ in 0..<1000 {run(&js,OWNER,.Frame,add_one,&tally)}
    system_destroy(&js)
    testing.expect_value(t,tally.sum,i64(1000))
}

@(private="file")
Meeting :: struct {arrived,met:i32}

// Finishes only when two threads are inside it at the same time.
@(private="file")
meet :: proc(meeting:^Meeting,worker:int) {
    intrinsics.atomic_add(&meeting.arrived,1)
    start:=time.tick_now()
    for intrinsics.atomic_load(&meeting.arrived)<2 {
        if time.tick_since(start)>20*time.Second {return}
        intrinsics.cpu_relax()
    }
    intrinsics.atomic_add(&meeting.met,1)
}

@(test)
sleeping_workers_wake_for_new_jobs :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    for round in 0..<8 {
        start:=time.tick_now()
        for intrinsics.atomic_load(&js.sleepers)<TEST_THREADS && time.tick_since(start)<20*time.Second {time.sleep(time.Millisecond)}
        testing.expectf(t,intrinsics.atomic_load(&js.sleepers)==TEST_THREADS,"round %d: the workers did not go to sleep",round)
        // The owner runs one of the two jobs; the other needs a worker that was asleep.
        meeting:Meeting
        counter:Counter
        run(&js,OWNER,.Frame,meet,&meeting,&counter)
        run(&js,OWNER,.Frame,meet,&meeting,&counter)
        wait(&js,OWNER,&counter)
        testing.expectf(t,meeting.met==2,"round %d: no worker woke up",round)
    }
    testing.expect(t,system_stats(&js).sleeps>=TEST_THREADS)
}

@(test)
jobs_and_ranges_allocate_nothing_once_the_system_exists :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    context.allocator=mem.tracking_allocator(&track)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    tally:=Tally{js=&js,hits=make([]i32,10_000)}
    allocations:=track.total_allocation_count
    for _ in 0..<50 {
        counter:Counter
        for _ in 0..<200 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
        wait(&js,OWNER,&counter)
        parallel_for(&js,OWNER,len(tally.hits),64,mark_range,&tally)
    }
    testing.expect_value(t,track.total_allocation_count,allocations)
    testing.expect_value(t,tally.sum,i64(10_000))
    delete(tally.hits)
    system_destroy(&js)
    testing.expect_value(t,len(track.allocation_map),0)
}

@(test)
only_time_without_runnable_work_counts_as_waiting_for_a_counter :: proc(t:^testing.T) {
    when !base.PROFILE_COMPILED {return}
    testing.set_fail_timeout(t,30*time.Second)
    js:Job_System
    if !testing.expect(t,system_init(&js,{threads=1})) {return}
    defer system_destroy(&js)
    p:base.Profile
    if !testing.expect(t,base.profile_init(&p,{threads=2,zones_per_thread=32})) {return}
    defer base.profile_destroy(&p)
    system_profile_set(&js,&p)
    defer system_profile_set(&js,nil)
    Gate :: struct {js:^Job_System,started:i32}
    gate:=Gate{js=&js}
    counter:Counter
    run(&js,OWNER,.Frame,proc(g:^Gate,worker:int) {
        intrinsics.atomic_store(&g.started,1)
        for intrinsics.atomic_load(&g.js.waiters)==0 {intrinsics.cpu_relax()}
    },&gate,&counter)
    for intrinsics.atomic_load(&gate.started)==0 {intrinsics.cpu_relax()}
    wait(&js,OWNER,&counter)
    wait(&js,OWNER,&counter)
    out:[32]base.Profile_Zone
    count,_,lost:=base.profile_read_since(&p,OWNER,0,out[:])
    testing.expect_value(t,lost,u64(0))
    if testing.expect_value(t,count,1) {
        testing.expect_value(t,out[0].name,WAIT_ZONE)
        testing.expect(t,out[0].duration>0)
    }
}

@(test)
jobs_and_ranges_record_a_zone_on_the_ring_of_their_worker_while_a_profile_is_set :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,60*time.Second)
    js:Job_System
    testing.expect(t,system_init(&js,{threads=TEST_THREADS}))
    defer system_destroy(&js)
    p:base.Profile
    testing.expect(t,base.profile_init(&p,{threads=worker_count(&js),zones_per_thread=4096}))
    defer base.profile_destroy(&p)
    hits:=make([]i32,1000)
    defer delete(hits)
    tally:=Tally{js=&js,hits=hits}
    counter:Counter

    system_profile_set(&js,&p)
    for _ in 0..<200 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
    wait(&js,OWNER,&counter)
    parallel_for(&js,OWNER,1000,10,mark_range,&tally)
    system_profile_set(&js,nil)
    for _ in 0..<50 {run(&js,OWNER,.Frame,add_one,&tally,&counter)}
    wait(&js,OWNER,&counter)

    out:=make([]base.Profile_Zone,4096)
    defer delete(out)
    jobs,ranges:=0,0
    for thread in 0..<worker_count(&js) {
        count,_,lost:=base.profile_read_since(&p,thread,0,out)
        testing.expect_value(t,lost,u64(0))
        for zone in out[:count] {
            testing.expect_value(t,int(zone.thread),thread)
            switch zone.name {
            case "job": jobs+=1
            case "range": ranges+=1
            }
        }
    }
    // The helpers of parallel_for are jobs too; the 50 after the profile was taken away are not recorded.
    testing.expect(t,jobs>=200 && jobs<=200+TEST_THREADS,"every job of the profile, and only those")
    testing.expect_value(t,ranges,100)
    testing.expect_value(t,tally.sum,i64(250))
}

@(private="file")
Held :: struct {
    js:^Job_System,
    lock:sync.Mutex,
    gate:Counter, // what the first job waits for, holding lock
    queued:i32,
    first_worker:int,
    waiting:i32,     // 1 while the first job waits, holding lock; 2 after
    taken_again:i32, // the second job ran inside the wait of the first, on its thread
}

// Holds lock across a wait, as a reader that builds textures holding its library does.
@(private="file")
held_first :: proc(h:^Held,worker:int) {
    for intrinsics.atomic_load(&h.queued)==0 {intrinsics.cpu_relax()}
    sync.mutex_lock(&h.lock)
    h.first_worker=worker
    intrinsics.atomic_store(&h.waiting,1)
    wait(h.js,worker,&h.gate)
    intrinsics.atomic_store(&h.waiting,2)
    sync.mutex_unlock(&h.lock)
}

// Takes lock, as the next read of the same library does: inside the wait of
// held_first on its thread it would wait for itself.
@(private="file")
held_second :: proc(h:^Held,worker:int) {
    if intrinsics.atomic_load(&h.waiting)==1 && worker==h.first_worker {
        intrinsics.atomic_store(&h.taken_again,1)
        return
    }
    sync.mutex_lock(&h.lock)
    sync.mutex_unlock(&h.lock)
}

@(private="file")
held_gate :: proc(h:^Held,worker:int) {}

// First holds the mutex and sleeps waiting for Gate behind Second. The other
// worker steals Second and blocks on that mutex. Only First can now run Gate.
@(test)
stealing_a_background_job_wakes_the_waiter_for_the_job_behind_it :: proc(t:^testing.T) {
    js:Job_System
    if !testing.expect(t,system_init(&js,{threads=2})) {return}
    defer system_destroy(&js)
    h:=Held{js=&js}
    b:Blocker
    first,second:Counter
    run(&js,OWNER,.Frame,blocker,&b,&first)
    run(&js,OWNER,.Background,held_first,&h,&first)
    run(&js,OWNER,.Background,held_second,&h,&second)
    run(&js,OWNER,.Background,held_gate,&h,&h.gate)
    for intrinsics.atomic_load(&b.started)==0 {intrinsics.cpu_relax()}
    intrinsics.atomic_store(&h.queued,1)
    for intrinsics.atomic_load(&js.waiters)==0 {intrinsics.cpu_relax()}
    intrinsics.atomic_store(&b.release,1)
    start:=time.tick_now()
    for pending(&first) && time.tick_since(start)<2*time.Second {time.sleep(time.Millisecond)}
    testing.expect(t,!pending(&first),"the new head must run before the owner helps")
    wait(&js,OWNER,&h.gate)
    wait(&js,OWNER,&first)
    wait(&js,OWNER,&second)
}

// Two jobs given to run that take the same lock never nest: the thread of the
// first, waiting while it holds the lock, does not take the second, which
// would wait for that lock forever on the same thread. In whatever order they
// are queued and waited for, the job the first one waits for runs.
@(test)
a_wait_never_runs_another_job_given_to_run :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,120*time.Second)
    Order :: enum {First,Second,Gate}
    Case :: struct {queue,waits:[3]Order}
    cases:=[]Case{
        {{.First,.Second,.Gate},{.Gate,.First,.Second}},
        {{.First,.Second,.Gate},{.First,.Gate,.Second}},
        {{.First,.Gate,.Second},{.First,.Gate,.Second}},
        {{.First,.Gate,.Second},{.Second,.First,.Gate}},
    }
    for threads in ([]int{1,2,TEST_THREADS}) {
        js:Job_System
        testing.expect(t,system_init(&js,{threads=threads}))
        for c,at in cases {
            for round in 0..<20 {
                h:=Held{js=&js}
                first,second:Counter
                counters:=[Order]^Counter{.First=&first,.Second=&second,.Gate=&h.gate}
                for order in c.queue {
                    switch order {
                    case .First:run(&js,OWNER,.Background,held_first,&h,&first)
                    case .Second:run(&js,OWNER,.Background,held_second,&h,&second)
                    case .Gate:run(&js,OWNER,.Background,held_gate,&h,&h.gate)
                    }
                }
                intrinsics.atomic_store(&h.queued,1)
                if round==0 {
                    // The thread of the first job looks for work all along.
                    start:=time.tick_now()
                    for intrinsics.atomic_load(&h.waiting)==0 && time.tick_since(start)<10*time.Second {intrinsics.cpu_relax()}
                    time.sleep(20*time.Millisecond)
                }
                for order in c.waits {wait(&js,OWNER,counters[order])}
                testing.expectf(t,intrinsics.atomic_load(&h.taken_again)==0,"threads %d case %d round %d",threads,at,round)
            }
        }
        system_destroy(&js)
    }
}

@(private="file")
Parents :: struct {
    js:^Job_System,
    order:int, // 0: waits for its children first to last; 1: last to first; 2: the middle one first
    sum:i64,
    inside:[TEST_THREADS+1]i32, // a parent runs on the worker
    nested:i32,                 // a parent started inside another on its thread
}

@(private="file")
Parent :: struct {
    all:^Parents,
    lock:sync.Mutex,
    children:[8]Counter,
    values:[64]i64,
}

@(private="file")
parent_child :: proc(p:^Parent,worker:int) {intrinsics.atomic_add(&p.all.sum,1)}

@(private="file")
parent_range :: proc(p:^Parent,first,last:int,worker:int) {
    for i in first..<last {p.values[i]=i64(i)}
}

// Holds its lock while it queues a background child per counter and waits
// for them one by one, then over a parallel_for, as a model of an import does.
@(private="file")
parent_job :: proc(p:^Parent,worker:int) {
    all:=p.all
    if intrinsics.atomic_add(&all.inside[worker],1)>0 {intrinsics.atomic_add(&all.nested,1)}
    sync.mutex_lock(&p.lock)
    for &c in p.children {run(all.js,worker,.Background,parent_child,p,&c)}
    n:=len(p.children)
    for k in 0..<n {
        i:=k
        switch all.order {
        case 1:i=n-1-k
        case 2:i=(n/2+k)%n
        }
        wait(all.js,worker,&p.children[i])
    }
    parallel_for(all.js,worker,len(p.values),4,parent_range,p)
    sync.mutex_unlock(&p.lock)
    intrinsics.atomic_sub(&all.inside[worker],1)
}

// More background jobs than places, each holding a lock while it waits for
// children of its own on separate counters in any order, and for a
// parallel_for: all complete, and none starts inside another on its thread.
@(test)
background_jobs_that_wait_for_their_children_complete_with_every_place_taken :: proc(t:^testing.T) {
    testing.set_fail_timeout(t,180*time.Second)
    for threads in ([]int{1,2,TEST_THREADS}) {
        js:Job_System
        testing.expect(t,system_init(&js,{threads=threads}))
        for order in 0..<3 {
            for round in 0..<100 {
                all:=Parents{js=&js,order=order}
                parents:[4]Parent
                counter:Counter
                for &p in parents {p.all=&all;run(&js,OWNER,.Background,parent_job,&p,&counter)}
                wait(&js,OWNER,&counter)
                testing.expectf(t,all.sum==i64(len(parents)*8),"threads %d order %d round %d: %d",threads,order,round,all.sum)
                testing.expectf(t,all.nested==0,"threads %d order %d round %d: %d nested",threads,order,round,all.nested)
                for &p in parents {testing.expect_value(t,p.values[63],i64(63))}
            }
        }
        system_destroy(&js)
    }
}
