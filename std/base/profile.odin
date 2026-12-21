package base

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:time"

// Timed zones recorded into one ring per thread. A zone costs two clock reads
// and a synchronized write to its ring when the Profile is enabled, two
// branches when it is disabled, and nothing when the build sets
// -define:MIRAI_PROFILE=false. On x86-64 the clock is the cycle counter of
// the processor when it runs at a constant rate, and the system's monotonic
// clock otherwise and on other architectures.
PROFILE_COMPILED :: #config(MIRAI_PROFILE,true)

// A finished zone. Times are nanoseconds since profile_init.
Profile_Zone :: struct {
    name:string, // not copied: it must outlive the Profile, as a literal does
    start:i64,
    duration:i64,
    frame:u32,   // profile_frame calls before the zone ended
    depth:u16,   // zones open on its thread when it began
    thread:u16,
    using own:Profile_Work,
}

// Exclusive of child zones. tag is the caller's context, inherited until overridden.
Profile_Work :: struct {
    allocations,allocated_bytes:u64,
    tag:u64,
}

Profile_Thread :: struct #align(64) {
    zones:[]Profile_Zone, // zone number n is at n&mask; the newest overwrite the oldest. Times are in clock units until profile_read converts them
    written:u64,          // zones finished since init or the last clear
    depth:u16,
    ring:sync.Atomic_Mutex, // prevents overwrite while another thread copies finished zones
    own:Profile_Work,
}

Profile_Desc :: struct {
    threads:int,          // rings: each thread that records zones needs its own index
    zones_per_thread:int, // rounded up to a power of two
    allocator:runtime.Allocator,
}

Profile :: struct {
    enabled:bool,
    cycles:bool,       // the clock is the cycle counter, whose rate is measured against epoch_tick
    frame:u32,
    epoch:i64,         // clock reading at init
    epoch_tick:time.Tick,
    threads:[]Profile_Thread,
    thread_ids:[]int, // OS ids, zero if unbound. Lookups never read other rings.
    zones:[]Profile_Zone,
    mask:u64,
    allocator:runtime.Allocator,
}

// An open zone: what profile_begin hands to profile_end.
Profile_Scope :: struct {
    profile:^Profile,
    name:string,
    start:i64, // clock units
    thread:u16,
    depth:u16,
    outer:Profile_Work,
}

profile_init :: proc(p:^Profile,desc:Profile_Desc) -> bool {
    p^={}
    if desc.threads<=0 || desc.threads>int(max(u16)) || desc.zones_per_thread<=0 || desc.zones_per_thread>max(int)/2 {return false}
    allocator:=desc.allocator if desc.allocator.procedure!=nil else context.allocator
    ring:=1
    for ring<desc.zones_per_thread {ring<<=1}
    if ring>max(int)/desc.threads {return false}
    threads,first:=slice_make([]Profile_Thread,desc.threads,allocator)
    zones,second:=slice_make([]Profile_Zone,desc.threads*ring,allocator)
    ids,third:=slice_make([]int,desc.threads,allocator)
    if !first || !second || !third {
        delete(threads,allocator);delete(zones,allocator);delete(ids,allocator)
        return false
    }
    p.thread_ids=ids
    for &thread,i in threads {thread.zones=zones[i*ring:][:ring]}
    p.threads=threads;p.zones=zones;p.mask=u64(ring-1);p.allocator=allocator
    when ODIN_ARCH==.amd64 {p.cycles=time.has_invariant_tsc()}
    p.epoch_tick=time.tick_now()
    p.epoch=profile_clock(p)
    p.enabled=true
    return true
}
profile_destroy :: proc(p:^Profile) {
    if p.allocator.procedure!=nil {delete(p.threads,p.allocator);delete(p.zones,p.allocator);delete(p.thread_ids,p.allocator)}
    p^={}
}
profile_set_enabled :: proc "contextless" (p:^Profile,enabled:bool) {
    intrinsics.atomic_store_explicit(&p.enabled,enabled,.Relaxed)
}
// Marks the start of a new frame: zones that end from now on carry its number.
profile_frame :: proc "contextless" (p:^Profile) {
    intrinsics.atomic_add_explicit(&p.frame,1,.Relaxed)
}
// Forgets the recorded zones. No zone may be open. A reader copying a ring
// holds its lock, so it sees the ring before or after, never half of it.
profile_clear :: proc "contextless" (p:^Profile) {
    for &thread in p.threads {
        sync.atomic_mutex_lock(&thread.ring)
        thread.written=0;thread.depth=0;thread.own={}
        sync.atomic_mutex_unlock(&thread.ring)
    }
}

// Called by a measured allocator. A foreign thread has no ring, even when it
// uses the same allocator as a thread with an open zone.
// A borrowed allocator or a changed context may carry another worker index.
profile_allocation :: proc "contextless" (p:^Profile,size:u64,hint:=0) {
    when PROFILE_COMPILED {
        if p==nil || !intrinsics.atomic_load_explicit(&p.enabled,.Relaxed) {return}
        id:=sync.current_thread_id()
        i:=hint
        if i<0 || i>=len(p.thread_ids) || p.thread_ids[i]!=id {
            i=-1
            for bound,k in p.thread_ids {
                if bound==id {i=k;break}
            }
            if i<0 {return}
        }
        state:=&p.threads[i]
        if state.depth!=0 {
            state.own.allocations+=1
            state.own.allocated_bytes+=size
        }
    }
}

// Only the owner of a ring reads or changes the tag of the open zone.
profile_tag :: #force_inline proc "contextless" (p:^Profile,thread:int) -> u64 {
    when PROFILE_COMPILED {
        if p!=nil && thread>=0 && thread<len(p.threads) {return p.threads[thread].own.tag}
    }
    return 0
}

profile_tag_set :: #force_inline proc "contextless" (scope:Profile_Scope,tag:u64) {
    when PROFILE_COMPILED {
        if p:=scope.profile;p!=nil && int(scope.thread)<len(p.threads) {
            p.threads[scope.thread].own.tag=tag
        }
    }
}

@(private)
profile_clock :: #force_inline proc "contextless" (p:^Profile) -> i64 {
    when ODIN_ARCH==.amd64 {
        if p.cycles {return intrinsics.read_cycle_counter()}
    }
    return i64(time.tick_diff({},time.tick_now()))
}
// The clock of the zones now, for what joins them later (profile_clock_ns).
profile_now :: proc "contextless" (p:^Profile) -> i64 {return profile_clock(p)}

// A reading of profile_clock in nanoseconds since profile_init, as zones are read.
profile_clock_ns :: proc "contextless" (p:^Profile,clock:i64) -> i64 {return i64(f64(clock-p.epoch)*profile_scale(p))}

// Nanoseconds per clock unit. The rate of the cycle counter is what it has
// advanced since init over the time that passed: the longer ago, the more exact.
@(private)
profile_scale :: proc "contextless" (p:^Profile) -> f64 {
    if !p.cycles {return 1}
    elapsed:=profile_clock(p)-p.epoch
    if elapsed<=0 {return 0}
    return f64(time.tick_diff(p.epoch_tick,time.tick_now()))/f64(elapsed)
}

// Opens a zone on the ring of `thread`, which only that thread may use.
profile_begin :: #force_inline proc "contextless" (p:^Profile,thread:int,name:string) -> Profile_Scope {
    when PROFILE_COMPILED {
        if p==nil || !intrinsics.atomic_load_explicit(&p.enabled,.Relaxed) || thread<0 || thread>=len(p.threads) {return {}}
        state:=&p.threads[thread]
        scope:=Profile_Scope{p,name,profile_clock(p),u16(thread),state.depth,state.own}
        state.own={tag=scope.outer.tag}
        state.depth+=1
        return scope
    } else {
        return {}
    }
}
profile_end :: #force_inline proc "contextless" (scope:Profile_Scope) {
    when PROFILE_COMPILED {
        p:=scope.profile
        if p==nil || int(scope.thread)>=len(p.threads) {return}
        state:=&p.threads[scope.thread]
        state.depth=scope.depth
        frame:=intrinsics.atomic_load_explicit(&p.frame,.Relaxed)
        duration:=profile_clock(p)-scope.start
        sync.atomic_mutex_lock(&state.ring)
        state.zones[state.written&p.mask]={
            scope.name,scope.start,duration,frame,scope.depth,scope.thread,state.own,
        }
        state.written+=1
        sync.atomic_mutex_unlock(&state.ring)
        state.own=scope.outer
    }
}
// A zone that lasts until the end of the enclosing block:
//     profile_zone(&profile,worker,"physics.step")
@(deferred_out=profile_end)
profile_zone :: #force_inline proc "contextless" (p:^Profile,thread:int,name:string) -> Profile_Scope {
    return profile_begin(p,thread,name)
}

// Copies the newest zones of a thread in the order they ended.
profile_read :: proc "contextless" (p:^Profile,thread:int,out:[]Profile_Zone) -> int {
    count,_,_:=profile_read_since(p,thread,0,out)
    return count
}

// Returns the newest finished zones since the cursor, oldest first, the next
// cursor, and how many were overwritten or did not fit. The writer can wrap
// the ring as soon as the raw copy finishes.
profile_read_since :: proc "contextless" (
    p:^Profile,thread:int,since:u64,out:[]Profile_Zone,
) -> (count:int,next:u64,lost:u64) {
    if thread<0 || thread>=len(p.threads) {return 0,since,0}
    state:=&p.threads[thread]
    {
        sync.atomic_mutex_lock(&state.ring)
        defer sync.atomic_mutex_unlock(&state.ring)
        next=state.written
        if next<=since {return}
        count=int(min(next-since,u64(len(state.zones)),u64(len(out))))
        lost=next-since-u64(count)
        if count==0 {return}
        at:=(next-u64(count))&p.mask
        copied:=copy(out[:count],state.zones[at:])
        copy(out[copied:count],state.zones)
    }
    scale:=profile_scale(p)
    for &zone in out[:count] {
        zone.start=i64(f64(zone.start-p.epoch)*scale)
        zone.duration=i64(f64(zone.duration)*scale)
    }
    return
}

// Zones a thread finished that are no longer in its ring.
profile_lost :: proc "contextless" (p:^Profile,thread:int) -> u64 {
    if thread<0 || thread>=len(p.threads) {return 0}
    state:=&p.threads[thread]
    sync.atomic_mutex_lock(&state.ring)
    defer sync.atomic_mutex_unlock(&state.ring)
    return state.written-min(state.written,u64(len(state.zones)))
}
