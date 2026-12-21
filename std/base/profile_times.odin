package base

import "core:slice"

PROFILE_BUDGET_MS :: 1000.0/60

Profile_Over :: struct {
    budget_ms:f64,
    frames:int,
    block_first,block_frames:int, // first index and length of the longest block by time
    block_ms:f64,
}

Profile_Block :: struct {frames:int,ms:f64}

profile_over_add :: proc "contextless" (o:^Profile_Over,block:^Profile_Block,index:int,ms:f64) {
    if !(ms>o.budget_ms) {block^={};return}
    o.frames+=1
    block.frames+=1
    block.ms+=ms
    if block.ms>o.block_ms {
        o.block_first,o.block_frames,o.block_ms=index+1-block.frames,block.frames,block.ms
    }
}

Profile_Times :: struct {
    mean,p50,p95,p99,max,min:f64, // ms
    worst:int, // first index in the original order, -1 without samples
    over:Profile_Over,
}

// Consumes the scratch samples in place. Empty or invalid durations have no worst frame.
// over counts the samples above budget_ms.
profile_times :: proc(ms:[]f64,budget_ms:=PROFILE_BUDGET_MS) -> (s:Profile_Times) {
    s.worst=-1
    s.over={budget_ms=budget_ms,block_first=-1}
    block:Profile_Block
    if len(ms)==0 {return}
    total:f64
    for v,i in ms {
        total+=v
        if !(v>=0 && total<=max(f64)) {return {worst=-1}}
        if s.worst<0 || v>s.max {s.max,s.worst=v,i}
        profile_over_add(&s.over,&block,i,v)
    }
    s.mean=total/f64(len(ms))
    slice.sort(ms)
    s.min=ms[0]
    // Nearest rank. Count back from the end to keep the products in range.
    last:=len(ms)-1
    s.p50,s.p95,s.p99=ms[last-len(ms)/2],ms[last-len(ms)/20],ms[last-len(ms)/100]
    return
}
