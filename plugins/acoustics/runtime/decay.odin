package acoustics

import "core:math"

// The reverberation of an echogram per band, as ISO 3382-1 measures it from an impulse response: the decay curve is
// Schroeder's backward integration of its energy (Schroeder 1965), and each time is that of a fall of 60 dB along
// the line fitted to it by least squares: T30 from -5 to -35 dB, T20 from -5 to -25 dB and EDT from its start to
// -10 dB. A time whose range the curve does not reach is 0: unknown.
//
// The rays stop at a time, so the integral stops there too and its curve bends down before it, shortening the
// times (Schroeder's curve is sensitive to its upper limit, as Xiang 2025 recounts of Xiang 1995). What lies past
// the end is added back as one exponential decay of the time fitted would leave there, S(end) = S(start) q / (1 -
// q) with q = exp(-(end - start) / tau), tau = T / (6 ln 10), and the times fitted again, DECAY_ROUNDS times at
// most. That tail is the correction C of ISO 3382-1:2009, 5.3.3, eq. 3.
Decay :: struct {
    t30,t20,edt:[BANDS]f32, // s
}

decay_of :: proc "contextless" (echogram:^Echogram) -> (d:Decay) {
    for b in 0..<BANDS {decay_band(echogram,b,&d)}
    return
}

// The times of one band of an echogram into d, those of the other bands as they were.
decay_band :: proc "contextless" (echogram:^Echogram,b:int,d:^Decay) {
    d.t30[b],d.t20[b],d.edt[b]=0,0,0
    curve:[ECHOGRAM_BINS]f64
    sum:f64
    for k:=ECHOGRAM_BINS-1;k>=0;k-=1 {
        sum+=f64(echogram.energy[b][k])
        curve[k]=sum
    }
    if !(sum>0) {return}
    start,end:=0,ECHOGRAM_BINS-1
    for start<ECHOGRAM_BINS && echogram.energy[b][start]==0 {start+=1}
    for end>start && echogram.energy[b][end]==0 {end-=1}
    level:[ECHOGRAM_BINS]f64
    tail:f64
    before:f32 // the time the round before fitted
    for round in 0..=DECAY_ROUNDS {
        // Down to the first bin under the lowest a fit reads, -35 dB, or the end of the echogram: the fits read
        // no further, and a range the curve has not fallen through by then is not reached.
        floor:=(sum+tail)*math.pow(10,-3.5)
        count:=0
        for k in 0..=end {
            level[k]=10*math.log10((curve[k]+tail)/(sum+tail))
            count=k+1
            if curve[k]+tail<floor {break}
        }
        d.t30[b]=decay_fit(level[:count],start,-5,-35,ECHOGRAM_BIN)
        d.t20[b]=decay_fit(level[:count],start,-5,-25,ECHOGRAM_BIN)
        d.edt[b]=decay_fit(level[:count],start,0,-10,ECHOGRAM_BIN)
        time:=d.t20[b] if d.t20[b]>0 else d.edt[b]
        if round==DECAY_ROUNDS || !(time>0) || round>0 && abs(time-before)<=DECAY_SETTLED*before {break}
        before=time
        tau:=f64(time)/(6*math.ln(f64(10)))
        q:=math.exp(-f64(end+1-start)*f64(ECHOGRAM_BIN)/tau)
        tail=sum*q/(1-q) if q<0.999 else 999*sum
    }
}

// Rounds of the tail added back past the end: four read a decay of 4 s cut off at 2.048 s within 2 %. They stop
// sooner once a round moves the time by no more than DECAY_SETTLED of it: a decay the rays outlast takes no tail,
// and its second round is its last.
@(private) DECAY_ROUNDS :: 4
@(private) DECAY_SETTLED :: f32(1e-4)

// The time a decay rings for, the first of T30, T20 and EDT it knows; 0 when none.
decay_time :: proc "contextless" (d:Decay,band:int) -> f32 {
    for t in ([3]f32{d.t30[band],d.t20[band],d.edt[band]}) {
        if t>0 {return t}
    }
    return 0
}

// The 60 dB time of the line through the levels (dB of a decay curve, bins of seconds) from top down to bottom dB,
// from bin start on; 0 when the curve does not fall as low or the line does not fall.
decay_fit :: proc "contextless" (level:[]f64,start:int,top,bottom:f64,seconds:f32) -> f32 {
    n,st,sl,stt,stl:f64
    reached:=false
    for k in start..<len(level) {
        if level[k]>top {continue}
        if level[k]<bottom {reached=true;break}
        t:=(f64(k)+0.5)*f64(seconds)
        n+=1;st+=t;sl+=level[k];stt+=t*t;stl+=t*level[k]
    }
    if !reached || n<3 {return 0}
    slope:=(n*stl-st*sl)/(n*stt-st*st)
    if !(slope<0) {return 0}
    return f32(-60/slope)
}

// The energy of the tail of a room over the direct sound of a source 1 m away, at each band, from an echogram of
// rays of weight (their number, faded as the window passes) and a detector of radius r, counting its bins from
// `from` seconds on, past the reflections the image sources give. A ray carries 1 / N of the energy of the source
// and a sphere of radius r at d meets a share pi r^2 / (4 pi d^2) of them straight from it: the direct sound at 1 m
// is N r^2 / 4 of what the detector would count, and the tail 4 E / (N r^2). In a diffuse room that is
// 16 pi / R, R = S a / (1 - a) the room constant of Hopkins and Stryker 1948 as Beranek uses it (Vorländer 2008,
// eq. 11.19, p. 192), within 5 % of it in a cube that absorbs 0.05 and 0.1 (rays_test.odin). Kuttruff's (2000,
// Room Acoustics, eq. 5.37) w_r = 4 P / (c A) has no (1 - a): the rays count the energy after the first
// reflection, hence the (1 - a). What the rays did not reach in their time is added as the
// decay of times would go on from the last DECAY_TAIL seconds of the echogram, its energy over 6 ln 10 / T a second.
tail_level :: proc "contextless" (echogram:^Echogram,weight,detector,from:f32,times:[BANDS]f32,seconds:f32) -> (levels:[BANDS]f32) {
    if !(weight>0) || !(detector>0) {return}
    first:=clamp(int(from/ECHOGRAM_BIN),0,ECHOGRAM_BINS)
    end:=clamp(int(seconds/ECHOGRAM_BIN),0,ECHOGRAM_BINS)
    last:=max(end-int(DECAY_TAIL/ECHOGRAM_BIN),first)
    for b in 0..<BANDS {
        sum,late:f64
        for k in first..<end {sum+=f64(echogram.energy[b][k])}
        for k in last..<end {late+=f64(echogram.energy[b][k])}
        if times[b]>0 && end>last {
            rate:=late/(f64(end-last)*f64(ECHOGRAM_BIN)) // a second, at the end
            sum+=rate*f64(times[b])/(6*math.ln(f64(10)))
        }
        levels[b]=f32(4*sum/(f64(weight)*f64(detector)*f64(detector)))
    }
    return
}

// Seconds at the end of an echogram that the decay past it is read on.
DECAY_TAIL :: f32(0.05)

// Adds to an echogram of rays of weight (their number) the direct sound of their origin at a receiver distance
// meters from it, whose detector of radius r meets the share (1 - sqrt(1 - r^2 / d^2)) / 2 of them straight from the
// origin: the cone of directions whose lines pass within r of it. The tracer leaves it out, a ray being detected
// once it reflected; a random share of rays would be a direct sound as noisy as their count. Nothing is added for a
// receiver within its detector of the origin.
direct_add :: proc "contextless" (echogram:^Echogram,weight,detector,distance,speed:f32,medium:[BANDS]f32) {
    if !(weight>0) || !(speed>0) || !(distance>detector) || !(detector>0) {return}
    ratio:=f64(detector)/f64(distance)
    share:=(1-math.sqrt(1-ratio*ratio))/2
    bin:=int(distance/speed/ECHOGRAM_BIN)
    if bin<0 || bin>=ECHOGRAM_BINS {return}
    for b in 0..<BANDS {echogram.energy[b][bin]+=f32(f64(weight)*share*math.exp(-2*f64(medium[b])*f64(distance)))}
}

// The clarity of a band of an echogram, dB: the energy of its first early seconds over that of the rest, both from
// the first bin that holds any, the direct sound when it is there (ISO 3382-1:2009, A.2.3, eq. A.10; C80 with
// early 0.08). A bin across the line is split by the share of it on each side. 0 when there is no late energy.
clarity :: proc "contextless" (echogram:^Echogram,b:int,early:f32) -> f32 {
    start:=0
    for start<ECHOGRAM_BINS && echogram.energy[b][start]==0 {start+=1}
    if start==ECHOGRAM_BINS {return 0}
    line:=f64(start)+f64(early)/f64(ECHOGRAM_BIN)
    first,late:f64
    for k in start..<ECHOGRAM_BINS {
        e:=f64(echogram.energy[b][k])
        share:=clamp(line-f64(k),0,1)
        first+=e*share
        late+=e*(1-share)
    }
    if !(late>0) || !(first>0) {return 0}
    return f32(10*math.log10(first/late))
}
