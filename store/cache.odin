package store

import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// A namespace whose name starts with CACHE_PREFIX holds refs to what can be
// built again: the results of a cook on a machine, of a team's server or of a
// peer. The time of such a ref says when it was set or last read, since a read
// sets it again once it is older than CACHE_TOUCH (cache_get). What goes first
// is what was read longest ago (cache_expiring).

CACHE_PREFIX :: "cache-"
CACHE_TTL :: 14*24*time.Hour // a ref neither set nor read this long goes
CACHE_LOW :: 85              // percentage of the budget left once the budget evicts
CACHE_TOUCH :: time.Hour     // how often a read sets its ref again, at most

// What a cache keeps.
Cache_Policy :: struct {
    ttl:time.Duration, // 0: nothing goes by age
    budget:u64,        // bytes the store may use before the oldest go; 0: none
}

// A ref of a cache and its namespace.
Cache_Ref :: struct {
    namespace:string,
    using ref:Ref,
}

// The refs of namespaces, oldest first, in allocator.
cache_refs :: proc(s:^Store,namespaces:[]string,allocator:=context.temp_allocator) -> (refs:[]Cache_Ref,error:Error) {
    all:=make([dynamic]Cache_Ref,allocator)
    for namespace in namespaces {
        list:=ref_list(s,namespace,allocator) or_return
        for x in list {
            if _,e:=append(&all,Cache_Ref{namespace,x});e!=nil {return nil,.Out_Of_Memory}
        }
    }
    slice.sort_by(all[:],proc(a,b:Cache_Ref) -> bool {
        if a.time!=b.time {return a.time<b.time}
        if a.namespace!=b.namespace {return a.namespace<b.namespace}
        return a.name<b.name
    })
    return all[:],.None
}

// How many of refs, oldest first (cache_refs), go at now under policy: those
// older than its ttl and, while the packs of s use its budget or more and the
// objects of refs read as that much or more, the oldest until the rest read as
// CACHE_LOW percent of it.
cache_expiring :: proc(s:^Store,refs:[]Cache_Ref,now:time.Time,policy:Cache_Policy) -> (going:int) {
    cut:=policy.ttl>0?now._nsec-i64(policy.ttl):min(i64)
    keep:=max(u64)
    sizes:[]u64
    if policy.budget>0 {
        // The packs keep what was forgotten until a sweep rewrites them: what
        // the objects read as says what stays.
        if used,e:=usage(s);e==.None && u64(max(used.bytes,0))>=policy.budget {
            sizes=make([]u64,len(refs),context.temp_allocator)
            total:u64
            for x,i in refs {
                if o,oe:=object_open(s,x.hash);oe==.None {
                    sizes[i]=object_size(&o)
                    object_close(&o)
                }
                total+=sizes[i]
            }
            budget:=policy.budget
            if total>=budget {keep=budget/100*CACHE_LOW+budget%100*CACHE_LOW/100}
        }
    }
    left:u64
    for size in sizes {left+=size}
    for x,i in refs {
        if x.time>=cut && left<=keep {break}
        if sizes!=nil {left-=sizes[i]}
        going+=1
    }
    return
}

// Removes, in one commit, those of refs that still name what they named when
// listed: how many went.
cache_forget :: proc(s:^Store,refs:[]Cache_Ref,now:Maybe(time.Time)=nil) -> (removed:int,error:Error) {
    if s==nil || s.state==nil {return 0,.Invalid_Argument}
    if len(refs)==0 {return 0,.None}
    sets:=make([dynamic]Ref_Set,0,len(refs),context.temp_allocator)
    {
        sync.mutex_lock(&s.state.lock)
        defer sync.mutex_unlock(&s.state.lock)
        refresh_locked(s) or_return
        for x in refs {
            if !name_valid(x.namespace) || !name_valid(x.name) {continue}
            if v,found:=ref_resolve_locked(s,x.namespace,x.name);found && v.address==x.hash {
                if _,e:=append(&sets,Ref_Set{x.namespace,x.name,{}});e!=nil {return 0,.Out_Of_Memory}
            }
        }
    }
    if len(sets)==0 {return 0,.None}
    ref_frames_commit(s,sets[:],now) or_return
    return len(sets),.None
}

// Free bytes of the volume under which cache_maintain acts.
CACHE_LOW_DISK :: 2<<30
// How often cache_maintain acts at most, by the last sweep of the root: for
// what expired, and on a volume that is low.
CACHE_MAINTAIN_EVERY :: 24*time.Hour
CACHE_MAINTAIN_LOW_EVERY :: 10*time.Minute

// Adds to live what a sweep of s must keep that no ref names directly.
Cache_Roots :: #type proc(user:rawptr,s:^Store,live:^[dynamic]Hash) -> Error

Cache_Maintain :: struct {
    policy:Cache_Policy,
    low:i64,           // free bytes under which it acts; 0: CACHE_LOW_DISK
    roots:Cache_Roots, // asked only before a sweep; nil: none known
    user:rawptr,
    reserve:i64,       // Sweep_Options.reserve
    now:Maybe(time.Time),
}

Cache_Maintained :: struct {
    low:bool,      // the volume has less room than asked
    forgotten:int, // refs of caches that went
    swept:bool,    // a sweep ran, as sweep says
    sweep:Sweep_Result,
}

// What the opener of a cache, or who is about to put into it, calls: when the
// volume is low, or refs of caches expired, it forgets those options.policy
// says and sweeps. With nothing to do it asks the volume and the last
// generation alone. It never waits, nor touches a ref out of the namespaces of
// CACHE_PREFIX: a root that holds others is swept only with options.roots, since
// the store cannot tell what they reach beyond the object each names.
cache_maintain :: proc(s:^Store,options:Cache_Maintain) -> (result:Cache_Maintained,error:Error) {
    if s==nil || s.state==nil {return {},.Invalid_Argument}
    now:=options.now.? or_else time.now()
    result.low=io_room(s)<(options.low if options.low>0 else CACHE_LOW_DISK)
    last:=generation_time(s) or_return
    if last!=0 && now._nsec-last<i64(CACHE_MAINTAIN_LOW_EVERY if result.low else CACHE_MAINTAIN_EVERY) {return}
    namespaces:=ref_namespaces(s,context.temp_allocator) or_return
    caches:=0
    others:=false
    for namespace in namespaces {
        if strings.has_prefix(namespace,CACHE_PREFIX) {
            namespaces[caches]=namespace
            caches+=1
        } else {
            others=true
        }
    }
    refs:=cache_refs(s,namespaces[:caches]) or_return
    going:=refs[:cache_expiring(s,refs,now,options.policy)]
    if len(going)==0 && !result.low {return}
    // Roots that are not known leave everything as it is.
    live:=make([dynamic]Hash,context.temp_allocator)
    defer delete(live)
    if options.roots!=nil {options.roots(options.user,s,&live) or_return}
    result.forgotten=cache_forget(s,going,now) or_return
    if others && options.roots==nil {return}
    result.sweep=sweep(s,live[:],{now=now,reserve=options.reserve}) or_return
    result.swept=!result.sweep.busy
    return
}

// When the newest generation of the root was written, which is when it was last swept (ns); 0: never.
@(private)
generation_time :: proc(s:^Store) -> (at:i64,error:Error) {
    newest:=generation_newest(s) or_return
    if newest==0 {return 0,.None}
    buffer:[PATH_BYTES]u8
    name:[GENERATION_NAME]u8
    at,error=io_time(s,join(&buffer,s.root,"index",generation_name(newest,&name)) or_return)
    return at,.None if error==.Missing else error
}

// The address the ref names and when it was last set (ns).
ref_get_time :: proc(s:^Store,namespace,name:string) -> (hash:Hash,set:i64,error:Error) {
    if s==nil || s.state==nil || !name_valid(namespace) || !name_valid(name) {return {},0,.Invalid_Argument}
    sync.mutex_lock(&s.state.lock)
    defer sync.mutex_unlock(&s.state.lock)
    read_index_locked(s) or_return
    v,found:=ref_resolve_locked(s,namespace,name)
    if !found {return {},0,.Missing}
    return v.address,v.time,.None
}

// Whether a ref of a cache set at set (ns) is old enough at now for a read to set
// it again.
cache_stale :: proc "contextless" (set:i64,now:time.Time) -> bool {
    return now._nsec-set>=i64(CACHE_TOUCH)
}

// The address a ref of a cache names, set again when it is stale
// (cache_stale), so that what is read stays (cache_expiring).
cache_get :: proc(s:^Store,namespace,name:string,now:Maybe(time.Time)=nil) -> (hash:Hash,error:Error) {
    at:i64
    hash,at=ref_get_time(s,namespace,name) or_return
    if at_now:=now.? or_else time.now();cache_stale(at,at_now) {_=ref_set(s,namespace,name,hash,at_now)}
    return hash,.None
}
