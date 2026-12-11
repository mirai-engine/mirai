package base

import "core:slice"

Profile_Times :: struct {
    mean,p50,p95,p99,max,min:f64, // ms
    worst:int, // first index in the original order, -1 without samples
    over_budget:int,
}

// Consumes the scratch samples in place. Empty or invalid durations have no worst frame.
profile_times :: proc(ms:[]f64) -> (s:Profile_Times) {
    s.worst=-1
    if len(ms)==0 {return}
    total:f64
    for v,i in ms {
        total+=v
        if !(v>=0 && total<=max(f64)) {return {worst=-1}}
        if s.worst<0 || v>s.max {s.max,s.worst=v,i}
        if v>1000.0/60 {s.over_budget+=1}
    }
    s.mean=total/f64(len(ms))
    slice.sort(ms)
    s.min=ms[0]
    // Nearest rank. Count back from the end to keep the products in range.
    last:=len(ms)-1
    s.p50,s.p95,s.p99=ms[last-len(ms)/2],ms[last-len(ms)/20],ms[last-len(ms)/100]
    return
}
