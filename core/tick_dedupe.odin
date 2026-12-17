package core

import "base:intrinsics"
import "mirai:std/base"

// Keep outside rollback snapshots. A corrected tick can append after a newer one,
// so a search must cover the entire retained window, even across ring wrap.
Tick_Dedupe :: struct($N:u64) where N>0 {
    keys:[N]uintptr,
    ticks:[N]u64,
    count:u64,
    latest:u64,
    accepted:int, // reset when the frame takes the queue
}

@(private)
tick_once :: proc "contextless" (d:^Tick_Dedupe($N),tick:u64,key:uintptr) -> bool {
    for i in 0..<min(d.count,N) {
        if d.ticks[i]==tick && d.keys[i]==key {return false}
    }
    slot:=d.count%N
    d.keys[slot],d.ticks[slot]=key,tick
    d.count+=1
    return true
}

// A frame consumes a transient queue after zero or more ticks. Keep its accepted
// prefix until then, checking only the new suffix at each fixed step's end.
tick_filter :: proc(q:^Queue($T),d:^Tick_Dedupe($N),time:Time,
                    include:proc "contextless" (^T)->bool=nil) {
    // A clock going back outside replay starts a new run.
    if !time.resimulating && time.tick<d.latest {d.count=0}
    d.latest=time.tick
    start:=clamp(d.accepted,0,len(q.items))
    kept:=start
    for &item,i in q.items[kept:] {
        if include==nil || include(&item) {
            key:=intrinsics.type_hasher_proc(T)(&item,0)
            if !tick_once(d,time.tick,key) {continue}
        }
        if kept!=start+i {q.items[kept]=item}
        kept+=1
    }
    if kept<len(q.items) {base.truncate(&q.items,kept);q.changes+=1}
    d.accepted=kept
}
