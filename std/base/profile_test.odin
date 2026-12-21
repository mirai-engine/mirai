package base

import "core:sync"
import "core:testing"
import "core:thread"

@(test)
a_concurrent_drain_keeps_whole_zones_and_only_the_bound_threads_allocations :: proc(t:^testing.T) {
    when !PROFILE_COMPILED {return}
    p:Profile
    if !testing.expect(t,profile_init(&p,{threads=2,zones_per_thread=8})) {return}
    defer profile_destroy(&p)
    N :: 10_000
    producer :: proc(th:^thread.Thread) {
        p:=cast(^Profile)th.data
        // Before binding this thread no allocation may reach the open main zone.
        profile_allocation(p,99)
        p.thread_ids[1]=sync.current_thread_id()
        for i in 1..=N {
            scope:=profile_begin(p,1,"work")
            profile_tag_set(scope,u64(i))
            profile_allocation(p,u64(i)*3)
            profile_end(scope)
        }
    }
    p.thread_ids[0]=sync.current_thread_id()
    root:=profile_begin(&p,0,"main")
    th:=thread.create(producer)
    if !testing.expect(t,th!=nil) {return}
    th.data=&p
    thread.start(th)
    cursor:u64
    out:[4]Profile_Zone
    for {
        done:=thread.is_done(th)
        n,next,lost:=profile_read_since(&p,1,cursor,out[:])
        testing.expect_value(t,cursor+lost+u64(n),next)
        for z,i in out[:n] {
            expected:=next-u64(n-i-1)
            testing.expect(t,z.tag==expected && z.allocations==1 && z.allocated_bytes==expected*3)
        }
        cursor=next
        if done {break}
        thread.yield()
    }
    thread.destroy(th)
    profile_end(root)
    testing.expect_value(t,cursor,u64(N))
    testing.expect(t,profile_read(&p,0,out[:])==1 && out[0].allocations==0)
}

@(test)
profile_read_since_drains_each_zone_once_and_counts_what_was_lost :: proc(t:^testing.T) {
    p:Profile
    testing.expect(t,profile_init(&p,{threads=2,zones_per_thread=4}))
    defer profile_destroy(&p)
    out:[8]Profile_Zone

    for _ in 0..<3 {profile_end(profile_begin(&p,1,"a"))}
    count,next,lost:=profile_read_since(&p,1,0,out[:])
    when !PROFILE_COMPILED {
        testing.expect(t,count==0 && next==0 && lost==0,"disabled zones leave the ring empty")
        return
    }
    testing.expect_value(t,count,3)
    testing.expect_value(t,next,u64(3))
    testing.expect_value(t,lost,u64(0))
    testing.expect_value(t,out[0].name,"a")
    testing.expect_value(t,out[2].thread,u16(1))

    count,next,lost=profile_read_since(&p,1,next,out[:])
    testing.expect_value(t,count,0)
    testing.expect_value(t,next,u64(3))

    // The ring holds four: of six new zones the first two are gone.
    for _ in 0..<6 {profile_end(profile_begin(&p,1,"b"))}
    count,next,lost=profile_read_since(&p,1,3,out[:])
    testing.expect_value(t,count,4)
    testing.expect_value(t,next,u64(9))
    testing.expect_value(t,lost,u64(2))
    testing.expect_value(t,out[0].name,"b")

    // An out that is too short keeps the newest.
    for _ in 0..<3 {profile_end(profile_begin(&p,1,"c"))}
    count,next,lost=profile_read_since(&p,1,9,out[:2])
    testing.expect_value(t,count,2)
    testing.expect_value(t,next,u64(12))
    testing.expect_value(t,lost,u64(1))

    // Nested zones end inner first, one level deeper.
    outer:=profile_begin(&p,0,"outer")
    profile_end(profile_begin(&p,0,"inner"))
    profile_end(outer)
    count,next,lost=profile_read_since(&p,0,0,out[:])
    testing.expect_value(t,count,2)
    testing.expect_value(t,out[0].name,"inner")
    testing.expect_value(t,out[0].depth,u16(1))
    testing.expect_value(t,out[1].depth,u16(0))
    testing.expect(t,out[1].duration>=out[0].duration)

    count,next,lost=profile_read_since(&p,5,7,out[:])
    testing.expect_value(t,count,0)
    testing.expect_value(t,next,u64(7))
}

@(test)
an_allocation_finds_the_ring_of_its_thread_in_each_profile :: proc(t:^testing.T) {
    when !PROFILE_COMPILED {return}
    a,b:Profile
    if !testing.expect(t,profile_init(&a,{threads=3,zones_per_thread=8}) && profile_init(&b,{threads=2,zones_per_thread=8})) {return}
    defer {profile_destroy(&a);profile_destroy(&b)}
    id:=sync.current_thread_id()
    a.thread_ids[2],b.thread_ids[0]=id,id
    in_a,in_b:=profile_begin(&a,2,"a"),profile_begin(&b,0,"b")
    for _ in 0..<3 {profile_allocation(&a,5,2);profile_allocation(&b,7,2)}
    testing.expect(t,a.threads[2].own.allocated_bytes==15 && b.threads[0].own.allocated_bytes==21)
    // The original hint is stale after rebinding.
    a.thread_ids[2],a.thread_ids[1]=0,id
    moved:=profile_begin(&a,1,"moved")
    profile_allocation(&a,11,2)
    testing.expect(t,a.threads[1].own.allocated_bytes==11 && a.threads[2].own.allocated_bytes==15)
    // Unbound, nothing is counted.
    a.thread_ids[1]=0
    profile_allocation(&a,13,-1)
    testing.expect(t,a.threads[1].own.allocated_bytes==11)
    profile_end(moved);profile_end(in_b);profile_end(in_a)
}
