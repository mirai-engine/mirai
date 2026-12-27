package mirai_physics

import cmath "core:math"

// The waves of the surface of a plane: a sum of waves of Gerstner. The water
// at a point of the still surface goes round in the plane of each wave, up by
// its amplitude and along it by its share of the steepness, which sharpens the
// crests and widens the troughs. Every reader of the surface goes through
// wave_point and wave_surface, the shaders of the water through their Slang
// twins (plugins/water/shaders/water_waves.slang) on the terms that
// wave_terms makes: the same function on the same numbers.

FLUID_WAVES :: 8
@(private) WAVE_FOLD :: f32(0.9)    // most of the sum of k A the steepness reaches: the surface never folds over itself
@(private) WAVE_ITERATIONS :: 3     // steps of Newton from a point of the surface back to where it rests
@(private) WAVE_ORIGIN_STEP :: 256.0 // m: the queries of the solver measure the phase from a multiple of it near them

// A wave of Gerstner in the world.
Fluid_Wave :: struct {
    direction:[2]f32, // along x and z, where it travels; not zero
    length:f32,       // m, crest to crest
    amplitude:f32,    // m, from the still surface to a crest
    speed:f32,        // m/s of its crests
    phase:f32,        // radians at the origin of the world at time zero
}

Fluid_Waves :: struct {
    model:Wave_Model,
    waves:[FLUID_WAVES]Fluid_Wave, // of Gerstner
    count:u32,
    steepness:f32, // 0 to 1: of what the water of a wave of Gerstner moves sideways, the share it does; 0 rounds the crests as sines
    spectrum:Fluid_Spectrum, // of the model Fourier (fluid_spectrum.odin)
    ripple_cell:f32,    // m of the cells of the grid of the waves bodies make on a plane (fluid_ripples.odin); 0 none
    ripple_damping:f32, // a of that grid: 1/s its waves fade by
    ripple_follow:u64,  // user_data of the body it follows; 0 none: where it is, or the middle of the fluid
}
#assert(size_of(Fluid_Waves)==size_of(Wave_Model)+FLUID_WAVES*size_of(Fluid_Wave)+size_of(Fluid_Spectrum)+4*4+8) // no padding: its bytes are hashed (world_hash)

// A wave at a time, measured from an origin: what wave_point evaluates, on
// the CPU and in the shaders (water_waves.slang Water_Wave).
Wave_Term :: struct {
    k:[2]f32,     // radians a metre, along its direction
    amplitude:f32,
    across:f32,   // m the water moves along the direction
    phase:f32,    // radians at the origin, at the time
    number:f32,   // the length of k
    direction:[2]f32, // of k, of length 1
}

// The terms of the waves a run of queries asks at one time, each made once for the queries of a fluid measured
// from one origin. Of one procedure, which neither shares it with another thread nor keeps it past a change of
// a fluid or a step.
@(private) WAVE_MEMO :: 4
@(private)
Wave_Memo :: struct {
    entries:[WAVE_MEMO]Wave_Memo_Entry,
    next:u32, // the entry the next terms take
}
@(private)
Wave_Memo_Entry :: struct {
    origin:[2]f64,
    fluid:i32, // slot
    count:i32, // 0 for an entry not in use
    terms:[FLUID_WAVES]Wave_Term,
}

// The terms of a fluid with waves of Gerstner at the time of the world.
@(private)
wave_memo_terms :: proc "contextless" (memo:^Wave_Memo,w:^World,fluid:i32,origin:[2]f64) -> []Wave_Term #no_bounds_check {
    for &e in memo.entries {
        if e.count>0 && e.fluid==fluid && e.origin==origin {return e.terms[:e.count]}
    }
    e:=&memo.entries[memo.next%WAVE_MEMO]
    memo.next+=1
    count:int
    e.terms,count=wave_terms(&w.fluids[fluid].waves,w.time,origin)
    e.origin,e.fluid,e.count=origin,fluid,i32(count)
    return e.terms[:count]
}

@(private)
waves_valid :: proc "contextless" (waves:Fluid_Waves) -> bool {
    if waves.model>max(Wave_Model) || waves.count>FLUID_WAVES || !(waves.steepness>=0 && waves.steepness<=1) {return false}
    if !(waves.ripple_cell==0 || (waves.ripple_cell>=RIPPLE_FINEST && waves.ripple_cell<=RIPPLE_COARSEST)) ||
       !(waves.ripple_damping>=0 && waves.ripple_damping<=RIPPLE_DAMPEST) {return false}
    if waves.model==.Fourier {return waves.count==0 && spectrum_valid(waves.spectrum)}
    for i in 0..<waves.count {
        wave:=waves.waves[i]
        d:=wave.direction
        if !(d.x*d.x+d.y*d.y>1e-12 && d.x*d.x+d.y*d.y<=max(f32)) {return false}
        if !(wave.length>0 && wave.length<=max(f32)) || !(wave.amplitude>=0 && wave.amplitude<=max(f32)) {return false}
        if !(wave.speed>=0 && wave.speed<=max(f32)) || !(abs(wave.phase)<=max(f32)) {return false}
    }
    return true
}

// Each wave with a unit direction.
@(private)
waves_of :: proc "contextless" (waves:Fluid_Waves) -> Fluid_Waves {
    out:=waves
    for &wave in out.waves[:out.count] {wave.direction/=cmath.sqrt(wave.direction.x*wave.direction.x+wave.direction.y*wave.direction.y)}
    for &wave in out.waves[out.count:] {wave={}}
    return out
}

// How far above the still surface the crests can reach, and below it the troughs.
waves_reach :: proc "contextless" (waves:^Fluid_Waves) -> (reach:f32) {
    if waves.ripple_cell>0 {reach=RIPPLE_RISE}
    if waves.model==.Fourier {return reach+spectrum_reach(&waves.spectrum)}
    for wave in waves.waves[:waves.count] {reach+=wave.amplitude}
    return
}

// The waves at `time` seconds, measured from `origin` (x and z of the world):
// a point at p relative to it is at origin + p. The phase is reduced in f64,
// so far from the centre of the world and long after it started, every wave
// keeps its precision.
wave_terms :: proc "contextless" (waves:^Fluid_Waves,time:f64,origin:[2]f64) -> (terms:[FLUID_WAVES]Wave_Term,count:int) {
    count=int(waves.count)
    folded:f32
    for wave in waves.waves[:count] {folded+=2*cmath.PI/wave.length*wave.amplitude}
    share:=waves.steepness*min(1,WAVE_FOLD/max(folded,1e-30))
    for wave,i in waves.waves[:count] {
        number:=2*cmath.PI/f64(wave.length)
        k:=[2]f64{f64(wave.direction.x),f64(wave.direction.y)}*number
        turned:=f64(wave.phase)-number*f64(wave.speed)*time+k.x*origin.x+k.y*origin.y
        turned-=cmath.floor(turned/(2*cmath.PI)+0.5)*2*cmath.PI
        term:=Wave_Term{k={f32(k.x),f32(k.y)},amplitude=wave.amplitude,across=wave.amplitude*share,phase=f32(turned)}
        term.number=cmath.sqrt(term.k.x*term.k.x+term.k.y*term.k.y)
        term.direction=term.k/term.number
        terms[i]=term
    }
    return
}

// Where the water that rests at p (x and z from the origin of the terms) is,
// as an offset from that point of the still surface, and the normal of the
// surface there. j: how the place it reaches changes with p, x and z by x and z.
wave_point :: proc "contextless" (terms:[]Wave_Term,p:[2]f32) -> (offset:Vec3,normal:Vec3,j:matrix[2,2]f32) {
    j=1
    slope:[2]f32
    for term in terms {
        s,c:=cmath.sincos(term.k.x*p.x+term.k.y*p.y+term.phase)
        d:=term.direction
        offset.x-=term.across*d.x*s
        offset.z-=term.across*d.y*s
        offset.y+=term.amplitude*c
        slope-=term.amplitude*s*term.k
        bend:=term.across*term.number*c
        j[0,0]-=bend*d.x*d.x
        j[0,1]-=bend*d.x*d.y
        j[1,0]-=bend*d.y*d.x
        j[1,1]-=bend*d.y*d.y
    }
    along_x:=Vec3{j[0,0],slope.x,j[1,0]}
    along_z:=Vec3{j[0,1],slope.y,j[1,1]}
    n:=Vec3{along_z.y*along_x.z-along_z.z*along_x.y,along_z.z*along_x.x-along_z.x*along_x.z,along_z.x*along_x.y-along_z.y*along_x.x}
    length:=cmath.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
    normal=length>1e-20?n/length:UP
    return
}

// The height of the surface over x and z (from the origin of the terms) above
// the still surface, and its normal: the place where the water that reaches
// there rests, found by Newton from that point; of its iterates, the one that
// misses least. A place it cannot measure (not finite) gives the still surface.
wave_surface :: proc "contextless" (terms:[]Wave_Term,x,z:f32) -> (height:f32,normal:Vec3) {
    normal=UP
    if len(terms)==0 {return}
    p:=[2]f32{x,z}
    best:=max(f32)
    for i in 0..=WAVE_ITERATIONS {
        offset,n,j:=wave_point(terms,p)
        miss:=p+{offset.x,offset.z}-{x,z}
        far:=miss.x*miss.x+miss.y*miss.y
        if far<best {best,height,normal=far,offset.y,n}
        det:=j[0,0]*j[1,1]-j[0,1]*j[1,0]
        if i==WAVE_ITERATIONS || !(abs(det)>1e-6) {break}
        p-={j[1,1]*miss.x-j[0,1]*miss.y,j[0,0]*miss.y-j[1,0]*miss.x}/det
    }
    return
}

// The origin a query near x and z measures the waves from (the phases stay small in f32).
wave_origin :: #force_inline proc "contextless" (x,z:f32) -> [2]f64 {
    return {cmath.round(f64(x)/WAVE_ORIGIN_STEP)*WAVE_ORIGIN_STEP,cmath.round(f64(z)/WAVE_ORIGIN_STEP)*WAVE_ORIGIN_STEP}
}

// Seconds the world has stepped: the time of its waves.
world_time :: proc(w:^World) -> f64 {return w.time}
