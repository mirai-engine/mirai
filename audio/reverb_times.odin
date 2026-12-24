package mirai_audio

import "core:math"

// The times the room reverb rings for at BAND_MIDDLES, and back. REVERB_TIMES holds those of the plate (reverb.odin)
// over a grid of room_size and damping, measured by the_plate_rings_as_its_calibration_says: it rings from
// REVERB_TIMES[0][0] at the least to REVERB_TIMES[0][8] at the most. reverb_times_of reads a room_size and damping
// as times (what the network rings for an authored room); reverb_for_times goes back from times to the two (what
// the plate rings for a measured one).

REVERB_SIZES :: [9]f32{0,0.125,0.25,0.375,0.5,0.625,0.75,0.875,1}
REVERB_DAMPINGS :: [5]f32{0,0.25,0.5,0.75,1}

// [damping][room_size]: s at 400 Hz, 2.53 kHz and 16 kHz.
REVERB_TIMES :: [5][9][BANDS]f32{
    {{0.8588,0.8381,0.7885},{1.0050,1.0258,0.9530},{1.2369,1.2517,1.1438},{1.5555,1.5719,1.3762},{2.0325,2.0064,1.6771},{2.6581,2.5876,2.0996},{3.6541,3.4537,2.7176},{5.3405,4.9762,3.6672},{8.8814,8.2748,5.3718}},
    {{0.8588,0.8333,0.7323},{1.0050,1.0195,0.9006},{1.2367,1.2412,1.0662},{1.5550,1.5525,1.2589},{2.0317,1.9730,1.4964},{2.6564,2.5341,1.8099},{3.6504,3.3564,2.2583},{5.3334,4.7867,2.9500},{8.8661,7.7929,4.1981}},
    {{0.8587,0.8226,0.6522},{1.0049,1.0080,0.8351},{1.2361,1.2223,0.9919},{1.5536,1.5120,1.1490},{2.0293,1.9074,1.3370},{2.6520,2.4275,1.5800},{3.6417,3.1698,1.9048},{5.3159,4.4417,2.4121},{8.8258,6.9518,3.3326}},
    {{0.8578,0.7931,0.5270},{1.0058,0.9860,0.7028},{1.2335,1.1740,0.8731},{1.5489,1.4232,1.0261},{2.0213,1.7667,1.1758},{2.6380,2.1954,1.3497},{3.6090,2.8020,1.5778},{5.2623,3.7868,1.9118},{8.6948,5.5729,2.4852}},
    {{0.8602,0.6931,0.3637},{0.9974,0.8849,0.4523},{1.2173,1.0501,0.5910},{1.5183,1.2245,0.7546},{1.9681,1.4350,0.9081},{2.5612,1.7206,1.0506},{3.4548,2.0687,1.1921},{4.9766,2.5776,1.3574},{8.0045,3.4603,1.5794}},
}

// The times of the plate at a room_size and damping, between the points of the grid in log time; outside it, its
// edge.
reverb_times_of :: proc "contextless" (room_size,damping:f32) -> (times:[BANDS]f32) {
    sizes,dampings,table:=REVERB_SIZES,REVERB_DAMPINGS,REVERB_TIMES
    r:=locate(sizes[:],clamp(room_size,0,1) if room_size==room_size else 0,false)
    d:=locate(dampings[:],clamp(damping,0,1) if damping==damping else 0,false)
    ri,di:=min(int(r),len(sizes)-2),min(int(d),len(dampings)-2)
    rs,ds:=r-f32(ri),d-f32(di)
    for k in 0..<BANDS {
        a:=math.ln(table[di][ri][k])*(1-rs)+math.ln(table[di][ri+1][k])*rs
        b:=math.ln(table[di+1][ri][k])*(1-rs)+math.ln(table[di+1][ri+1][k])*rs
        times[k]=math.exp(a*(1-ds)+b*ds)
    }
    return
}

// The room_size and damping whose plate rings for times[0] at 400 Hz and as near times[2] at 16 kHz as the grid
// goes: along each column of damping, the room_size of the low time (in log time); then between the columns, the
// damping whose high time at its room_size is the high one. Times outside the grid take its edge; the high time
// cannot pass the low one undamped. The middle band follows.
reverb_for_times :: proc "contextless" (times:[BANDS]f32) -> (room_size,damping:f32) {
    sizes,dampings,table:=REVERB_SIZES,REVERB_DAMPINGS,REVERB_TIMES
    low,high:=times[0],times[BANDS-1]
    if !(low>0) || !(high>0) || low>max(f32) || high>max(f32) {return 0,0}
    sized:[len(dampings)]f32  // room_size of low in each column
    reach:[len(dampings)]f32  // high time there
    for d in 0..<len(dampings) {
        column:[len(sizes)]f32
        highs:[len(sizes)]f32
        for r in 0..<len(sizes) {column[r],highs[r]=table[d][r][0],table[d][r][BANDS-1]}
        at:=locate(column[:],low,true)
        sized[d]=lerp_at(sizes[:],at,false)
        reach[d]=lerp_at(highs[:],at,true)
    }
    // reach falls as damping grows.
    k:=0
    for k<len(dampings)-2 && reach[k+1]>high {k+=1}
    share:=clamp(log_share(reach[k],reach[k+1],high),0,1)
    return sized[k]+(sized[k+1]-sized[k])*share,dampings[k]+(dampings[k+1]-dampings[k])*share
}

// Where x falls along the rising values, as an index and a share of the next (in log of both when logs); clamped.
@(private)
locate :: proc "contextless" (values:[]f32,x:f32,logs:bool) -> (at:f32) {
    if x<=values[0] {return 0}
    for i in 0..<len(values)-1 {
        if x<=values[i+1] {
            share:=log_share(values[i],values[i+1],x) if logs else (x-values[i])/(values[i+1]-values[i])
            return f32(i)+clamp(share,0,1)
        }
    }
    return f32(len(values)-1)
}

@(private)
log_share :: proc "contextless" (a,b,x:f32) -> f32 {
    la,lb:=math.ln(a),math.ln(b)
    return (math.ln(x)-la)/(lb-la) if lb!=la else 0
}

@(private)
lerp_at :: proc "contextless" (values:[]f32,at:f32,logs:bool) -> f32 {
    i:=min(int(at),len(values)-2)
    s:=at-f32(i)
    if logs {return math.exp(math.ln(values[i])+(math.ln(values[i+1])-math.ln(values[i]))*s)}
    return values[i]+(values[i+1]-values[i])*s
}
