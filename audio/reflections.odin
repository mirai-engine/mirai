package mirai_audio

import "core:math"
import "core:sync"

// Early reflections of a spatial voice by image sources (Allen and Berkley 1979; Vorländer 2008, Auralization,
// 11.3): each is the voice heard again from where walls mirror it, later by its longer path, weaker by its
// distance as the voice is by its own, by the reflection factor of each wall of its path (R = sqrt(1 - alpha), eq.
// 11.37, angle-independent as Allen and Berkley take it) and by the medium along it. A plugin finds them for a
// room (acoustics) and gives them to the voice: voice_set_reflections. Each is a tap of a delay (eq. 11.36): the
// mid of the voice, split into the bands of the EQ by a Linkwitz-Riley crossover of the fourth order (Linkwitz
// 1976: a Butterworth low-pass and high-pass of the second order, each squared, add up to an all-pass), is added
// at its delay, its gain on each band and its pan into the ring of the bus of the voice, which plays it out. A voice
// with a directivity sends each image what it sends the way the image's path leaves it, toward its first wall
// (Vorländer 2008, 11.3: the source's directivity in the direction of each image's first leg), each band as the
// direct sound's (directivity_bands); an image that does not say which way its path leaves takes none.
//
// A stereo voice reflects its mid alone (Reflection_Width.Mid: one crossover a voice) or each of its channels
// (Stereo: two), each panned from its image as spatial_gains pans the channel of the direct sound: turned by the
// spread its attenuation.spread makes at the image's distance, atan(spread / 2d), to the left and to the right. A
// side the voice has (a wide ambience) is then heard in its echoes too; at no spread the two add up to its mid.
Reflection_Width :: enum u8 {Mid,Stereo}

// Image sources a voice holds: the 6 of the first order and the 18 of the second of a box room, one audible for
// each point of its lattice (Vorländer 2008, 11.3.3).
REFLECTIONS_MAX :: 24
// Frames of the ring each bus gathers its reflections in. One arrives at most EARLY_FRAMES - CHUNK_FRAMES after
// the direct sound (165 ms at 48 kHz: 56.7 m more of path through the air at 343 m/s); a later one is not heard.
EARLY_FRAMES :: 8192
// An image whose delay moves by no more than this many frames keeps the one it had (0.17 ms at 48 kHz, 5.7 cm of
// path): its echo fades to a new place only once it has moved further, not every chunk of a source that walks.
REFLECTION_DELAY_SLACK :: 8

// An image source of a voice.
Reflection :: struct {
    position:[3]f32,        // in the world
    reflectance:[BANDS]f32, // the part of the pressure of each band the walls of its path give back: the product of their R
    leaves:[3]f32,          // the way its path leaves the source, toward its first wall; zero: unknown, no directivity
}

// The images a voice was given, by its slot: kept apart from the voice, so those given to a voice that waits for
// a stolen slot are there when it begins.
@(private)
Voice_Images :: struct {
    generation:u32, // of the voice they were given to
    count:u8,
    changed:bool, // since the taps of the voice were worked out
    images:[REFLECTIONS_MAX]Reflection,
}

// An image as a voice plays it.
@(private)
Tap :: struct {
    delay:i32,        // frames after the direct sound
    gains:[BANDS]f32, // of each band of the voice
    pan:[2]f32,       // into the left and the right: of its mid, or of its left channel when it reflects both
    pan_right:[2]f32, // of its right channel when it reflects both
    ears:[2][BANDS]f32, // of each band at each ear: the head of the listener on headphones (head_ears); 1 on speakers
    lags:[2]i32,      // frames each ear hears it after delay: the head's on headphones; 0 on speakers
}

// The crossover of the bands: low-pass and high-pass at each edge, and the all-pass at the high edge that keeps the
// low band in phase with the two above it.
@(private) SPLIT_LOW_PASS :: 0
@(private) SPLIT_LOW_HIGH :: 1
@(private) SPLIT_HIGH_PASS :: 2
@(private) SPLIT_HIGH_HIGH :: 3
@(private) SPLIT_ALL :: 4
// Per voice: the states of the two stages of each of its four filters, and of the all-pass.
@(private) SPLIT_STATES :: 9

// The image sources of a spatial voice, from the next chunk on, in place of those it had; none takes them away.
// Each is heard from where it is as the voice is from where it is (its attenuation and volume, and the air or the
// medium of its listener), times its reflectance, and after the voice by its longer path over the speed of sound;
// panned, on speakers and headphones alike, without the HRTF. An image kept at the same index while its walls
// are the same moves smoothly; one whose delay changes fades from its old place to its new over a chunk. False
// for more than REFLECTIONS_MAX, a value that is not a number, a reflectance out of 0 to 1, an ended voice or a
// queue without room for them all.
voice_set_reflections :: proc(m:^Mixer,voice:Voice,images:[]Reflection) -> bool {
    if len(images)>REFLECTIONS_MAX {return false}
    for r in images {
        if !finite3(r.position) || !finite3(r.reflectance) {return false}
        for x in r.reflectance {
            if !(x>=0 && x<=1) {return false}
        }
    }
    index,shadow:=voice_shadow(m,voice)
    if shadow==nil {return false}
    q:=&m.commands
    head:=sync.atomic_load_explicit(&q.head,.Acquire)
    if q.written-head+u64(len(images))+1>u64(len(q.items)) {
        m.counters.commands_dropped+=1
        return false
    }
    mixer_batch_begin(m)
    defer mixer_batch_end(m)
    for r,k in images {
        command_push(m,{kind=.Voice_Reflection,index=index,generation=shadow.generation,frames=u32(k),vectors={0=r.position,1=r.reflectance,2=r.leaves}})
    }
    return command_push(m,{kind=.Voice_Reflections,index=index,generation=shadow.generation,frames=u32(len(images))})
}

// An image, or the count that ends a set of them, for the voice of a slot or the one that waits for it.
@(private)
reflection_command :: proc "contextless" (m:^Mixer,command:^Command) {
    v:=&m.voices[command.index]
    playing:=v.phase!=.Free && v.generation==command.generation
    waiting:=v.has_next && v.next.generation==command.generation
    if !playing && !waiting {return}
    set:=&m.images[command.index]
    if set.generation!=command.generation {set^={generation=command.generation}}
    #partial switch command.kind {
    case .Voice_Reflection:
        if command.frames<REFLECTIONS_MAX {set.images[command.frames]={command.vectors[0],command.vectors[1],command.vectors[2]}}
    case .Voice_Reflections:
        set.count=u8(min(command.frames,REFLECTIONS_MAX))
        set.changed=true
    }
}

// The coefficients of the crossover at a sample rate: each a Butterworth of the second order (Q of 1/sqrt 2).
@(private)
split_init :: proc "contextless" (m:^Mixer) {
    edges:=BAND_EDGES
    rate:=f32(m.sample_rate)
    m.split[SPLIT_LOW_PASS],_=biquad_of({kind=.Lowpass,frequency=edges[0],q=math.SQRT_TWO/2},rate)
    m.split[SPLIT_LOW_HIGH],_=biquad_of({kind=.Highpass,frequency=edges[0],q=math.SQRT_TWO/2},rate)
    m.split[SPLIT_HIGH_PASS],_=biquad_of({kind=.Lowpass,frequency=edges[1],q=math.SQRT_TWO/2},rate)
    m.split[SPLIT_HIGH_HIGH],_=biquad_of({kind=.Highpass,frequency=edges[1],q=math.SQRT_TWO/2},rate)
    // The all-pass of the same prototype (Bristow-Johnson's cookbook): what the low-pass and the high-pass of
    // the high edge add up to, each squared.
    omega:=2*math.PI*f64(edges[1])/f64(rate)
    cosine:=math.cos(omega)
    alpha:=math.sin(omega)/(2*math.SQRT_TWO/2)
    a0:=1+alpha
    m.split[SPLIT_ALL]={f32((1-alpha)/a0),f32(-2*cosine/a0),1,f32(-2*cosine/a0),f32((1-alpha)/a0)}
}

// Where each image of a voice is heard from by its listener, and how loud, as spatial_gains places the voice.
@(private)
reflection_taps :: proc "contextless" (m:^Mixer,v:^Mix_Voice,set:^Voice_Images,taps:^[REFLECTIONS_MAX]Tap) -> int {
    l:=listener_of(m,v.listener)
    _,direct:=listener_direction(l.position,l.rotation,v.position)
    frames_per_meter:=f32(m.sample_rate)/l.speed_of_sound
    directed:=directivity_on(v.directivity)
    for image,k in set.images[:set.count] {
        direction,distance:=listener_direction(l.position,l.rotation,image.position)
        delay:=max(distance-direct,0)*frames_per_meter
        tap:=&taps[k]
        tap^={}
        // Later than the ring holds: not heard, its index kept.
        if !(delay<f32(EARLY_FRAMES-CHUNK_FRAMES)) {continue}
        tap.delay=i32(delay+0.5)
        if old:=v.taps[k];k<int(v.tap_count) && old.gains!={} && abs(old.delay-tap.delay)<=REFLECTION_DELAY_SLACK {tap.delay=old.delay}
        gain:=v.volume*attenuation_gain(v.attenuation,distance)
        air:=air_absorption(distance,l.absorption)
        sent:=[BANDS]f32{1,1,1}
        if directed && image.leaves!={} {sent=directivity_bands(v.directivity,v.position,v.rotation,v.position+image.leaves)}
        for b in 0..<BANDS {tap.gains[b]=gain*sent[b]*image.reflectance[b]*air[b]*l.medium[b]}
        tap.pan={math.SQRT_TWO/2,math.SQRT_TWO/2}
        tap.pan_right=tap.pan
        tap.ears={{1,1,1},{1,1,1}}
        if m.output_now==.Headphones && m.channels==2 {
            // The head places it: each ear by its shade and its time, the pan in the middle.
            lags:[2]f32
            tap.ears,lags=head_ears(direction,l.speed_of_sound,m.reflection_head_now)
            for lag,side in lags {tap.lags[side]=i32(lag*f32(m.sample_rate)+0.5)}
            if !(tap.delay+max(tap.lags[0],tap.lags[1])<i32(EARLY_FRAMES-CHUNK_FRAMES)) {tap^={}}
            continue
        }
        if horizontal:=math.sqrt(direction.x*direction.x+direction.z*direction.z);m.channels==2 && horizontal>1e-6 {
            x,z:=direction.x/horizontal,direction.z/horizontal
            if reflects_both(m,v) {
                spread:=math.atan(0.5*max(v.attenuation.spread,0)/max(distance,1e-4))
                c,s:=math.cos(spread),math.sin(spread)
                tap.pan,tap.pan_right=pan_gains(x*c+z*s),pan_gains(x*c-z*s)
            } else {
                tap.pan=pan_gains(x)
                tap.pan_right=tap.pan
            }
        }
    }
    return int(set.count)
}

// Whether a voice reflects each of its channels, not its mid.
@(private)
reflects_both :: #force_inline proc "contextless" (m:^Mixer,v:^Mix_Voice) -> bool {
    return v.source.channels==2 && m.reflection_width_now==.Stereo
}

// The reflections of frames [from,to) of a voice whose sound, at unity gain, is in dry: its mid split into the
// bands, each tap adding them at its delay into the ring of the bus of the voice. They go from the taps of the
// last chunk to those of its images now, at level0 to level1 of them: 0 as the voice pauses or stops. moved: the
// voice or its listener moved, or the voice went to another listener, since its last chunk. fresh: the first chunk
// of the voice, whose reflections start where they are, as its direct sound does: a click keeps its echoes.
@(private)
voice_reflect :: proc "contextless" (m:^Mixer,index:u32,dry:[^]f32,from,to:int,moved,fresh:bool,level0,level1:f32) #no_bounds_check {
    v:=&m.voices[index]
    set:=&m.images[index]
    own:=set.generation==v.generation
    count:=int(v.tap_count)
    target:=v.taps
    if moved || own && set.changed || v.taps_volume!=v.volume || !own && count>0 {
        target={}
        count=reflection_taps(m,v,set,&target) if own else 0
        if own {set.changed=false}
        v.taps_volume=v.volume
    }
    if fresh {v.taps,v.tap_count=target,u8(count)}
    if count==0 && v.tap_count==0 || to<=from {
        v.taps,v.tap_count=target,u8(count)
        return
    }
    both:=reflects_both(m,v)
    level0,level1:=level0,level1
    bands:=raw_data(m.reflect_bands)
    right:=bands[BANDS*CHUNK_FRAMES:]
    if both {
        split_run(&m.split,&v.split,dry,.Left,bands,from,to)
        split_run(&m.split,&v.split_right,dry,.Right,right,from,to)
        level0,level1=0.5*level0,0.5*level1 // each channel carries half the mid, as spatial_gains pans them
    } else {
        split_run(&m.split,&v.split,dry,.Mid if v.source.channels==2 else .Left,bands,from,to)
    }
    ring:=m.early_rings[int(v.bus)*EARLY_FRAMES*2:][:EARLY_FRAMES*2]
    latest:=i32(0)
    for k in 0..<max(count,int(v.tap_count)) {
        was,is:=k<int(v.tap_count),k<count
        old,new:=v.taps[k],target[k]
        if was && is && old.delay==new.delay && old.lags==new.lags {
            tap_scatter(ring,bands,new.delay,new.lags,m.early_read,from,to,tap_sides(old.gains*level0,old.pan,old.ears),tap_sides(new.gains*level1,new.pan,new.ears))
            if both {tap_scatter(ring,right,new.delay,new.lags,m.early_read,from,to,tap_sides(old.gains*level0,old.pan_right,old.ears),tap_sides(new.gains*level1,new.pan_right,new.ears))}
            latest=max(latest,new.delay+max(new.lags[0],new.lags[1]))
            continue
        }
        if was {
            tap_scatter(ring,bands,old.delay,old.lags,m.early_read,from,to,tap_sides(old.gains*level0,old.pan,old.ears),{})
            if both {tap_scatter(ring,right,old.delay,old.lags,m.early_read,from,to,tap_sides(old.gains*level0,old.pan_right,old.ears),{})}
            latest=max(latest,old.delay+max(old.lags[0],old.lags[1]))
        }
        if is {
            tap_scatter(ring,bands,new.delay,new.lags,m.early_read,from,to,{},tap_sides(new.gains*level1,new.pan,new.ears))
            if both {tap_scatter(ring,right,new.delay,new.lags,m.early_read,from,to,{},tap_sides(new.gains*level1,new.pan_right,new.ears))}
            latest=max(latest,new.delay+max(new.lags[0],new.lags[1]))
        }
    }
    v.taps,v.tap_count=target,u8(count)
    left:=&m.early_left[v.bus]
    left^=max(left^,latest+i32(to))
}

// What of stereo frames split_run splits: their mid, or one channel (the left: the only one of a mono voice).
@(private)
Split_Channel :: enum u8 {Mid,Left,Right}

// Splits frames [from,to) of dry, stereo, into the bands (low, middle and high, CHUNK_FRAMES apart in bands) by the
// crossover, its states held in registers across the frames.
@(private)
split_run :: proc "contextless" (c:^[5]Biquad,states:^[SPLIT_STATES]Biquad_State,dry:[^]f32,channel:Split_Channel,#no_alias bands:[^]f32,from,to:int) #no_bounds_check {
    tick :: #force_inline proc "contextless" (f:Biquad,s:^[2]f32,x:f32) -> f32 {
        y:=f.b0*x+s[0]
        s[0]=f.b1*x-f.a1*y+s[1]
        s[1]=f.b2*x-f.a2*y
        return y
    }
    lp0,hp0,lp1,hp1,all:=c[SPLIT_LOW_PASS],c[SPLIT_LOW_HIGH],c[SPLIT_HIGH_PASS],c[SPLIT_HIGH_HIGH],c[SPLIT_ALL]
    z:[SPLIT_STATES][2]f32
    for st,k in states {z[k]={st.z1,st.z2}}
    z0,z1,z2,z3,z4,z5,z6,z7,z8:=z[0],z[1],z[2],z[3],z[4],z[5],z[6],z[7],z[8]
    for i in from..<to {
        x:=dry[i*2]
        switch channel {
        case .Mid:x=0.5*(dry[i*2]+dry[i*2+1])
        case .Left:
        case .Right:x=dry[i*2+1]
        }
        lows:=tick(lp0,&z1,tick(lp0,&z0,x))
        rest:=tick(hp0,&z3,tick(hp0,&z2,x))
        bands[CHUNK_FRAMES+i]=tick(lp1,&z5,tick(lp1,&z4,rest))
        bands[2*CHUNK_FRAMES+i]=tick(hp1,&z7,tick(hp1,&z6,rest))
        bands[i]=tick(all,&z8,lows)
    }
    z={z0,z1,z2,z3,z4,z5,z6,z7,z8}
    for &st,k in states {st={z[k][0],z[k][1]}}
}

// The gain of each band into each side, left then right, of a tap of gains g panned by pan and heard by ears.
@(private)
tap_sides :: #force_inline proc "contextless" (g:[BANDS]f32,pan:[2]f32,ears:[2][BANDS]f32) -> [6]f32 {
    return {pan[0]*g[0]*ears[0][0],pan[0]*g[1]*ears[0][1],pan[0]*g[2]*ears[0][2],pan[1]*g[0]*ears[1][0],pan[1]*g[1]*ears[1][1],pan[1]*g[2]*ears[1][2]}
}

// Adds the bands of frames [from,to) into the ring, each side delay plus its lag after the chunk, the gain of each
// band into each side (tap_sides) going from a0 to a1 across them.
@(private)
tap_scatter :: proc "contextless" (ring:[]f32,bands:[^]f32,delay:i32,lags:[2]i32,read,from,to:int,a0,a1:[6]f32) #no_bounds_check {
    if a0=={} && a1=={} {return}
    da:=(a1-a0)/f32(to-from)
    left,right:=raw_data(ring),raw_data(ring[EARLY_FRAMES:])
    if lags[0]==lags[1] {
        at:=(read+int(delay+lags[0])+from)&(EARLY_FRAMES-1)
        i:=from
        for i<to {
            run:=min(to-i,EARLY_FRAMES-at)
            a:=a0+da*f32(i-from)
            if da=={} {
                scatter_steady(left[at:],right[at:],bands[i:],bands[CHUNK_FRAMES+i:],bands[2*CHUNK_FRAMES+i:],run,a)
            } else {
                scatter_ramp(left[at:],right[at:],bands[i:],bands[CHUNK_FRAMES+i:],bands[2*CHUNK_FRAMES+i:],run,a,da)
            }
            i+=run
            at=0
        }
        return
    }
    // Each ear at its own time.
    for side in 0..<2 {
        out:=left if side==0 else right
        at:=(read+int(delay+lags[side])+from)&(EARLY_FRAMES-1)
        i:=from
        for i<to {
            run:=min(to-i,EARLY_FRAMES-at)
            a:=a0+da*f32(i-from)
            low,middle,high:=bands[i:],bands[CHUNK_FRAMES+i:],bands[2*CHUNK_FRAMES+i:]
            for k in 0..<run {
                r:=f32(k)
                out[at+k]+=(a[side*3]+da[side*3]*r)*low[k]+(a[side*3+1]+da[side*3+1]*r)*middle[k]+(a[side*3+2]+da[side*3+2]*r)*high[k]
            }
            i+=run
            at=0
        }
    }
}

@(private)
scatter_steady :: proc "contextless" (#no_alias left,right:[^]f32,low,middle,high:[^]f32,count:int,a:[6]f32) #no_bounds_check {
    for k in 0..<count {
        left[k]+=a[0]*low[k]+a[1]*middle[k]+a[2]*high[k]
        right[k]+=a[3]*low[k]+a[4]*middle[k]+a[5]*high[k]
    }
}

@(private)
scatter_ramp :: proc "contextless" (#no_alias left,right:[^]f32,low,middle,high:[^]f32,count:int,a,da:[6]f32) #no_bounds_check {
    for k in 0..<count {
        r:=f32(k)
        left[k]+=(a[0]+da[0]*r)*low[k]+(a[1]+da[1]*r)*middle[k]+(a[2]+da[2]*r)*high[k]
        right[k]+=(a[3]+da[3]*r)*low[k]+(a[4]+da[4]*r)*middle[k]+(a[5]+da[5]*r)*high[k]
    }
}

// Adds what the rings of the buses hold for the next n frames to their buffers, and clears it.
@(private)
early_flush :: proc "contextless" (m:^Mixer,n:int) #no_bounds_check {
    for &left,bus in m.early_left {
        if left<=0 {continue}
        ring:=raw_data(m.early_rings[bus*EARLY_FRAMES*2:])
        out:=raw_data(m.bus_buffers[bus*CHUNK_FRAMES*2:])
        at:=m.early_read
        i:=0
        for i<n {
            run:=min(n-i,EARLY_FRAMES-at)
            for k in 0..<run {
                out[(i+k)*2]+=ring[at+k]
                out[(i+k)*2+1]+=ring[EARLY_FRAMES+at+k]
                ring[at+k],ring[EARLY_FRAMES+at+k]=0,0
            }
            i+=run
            at=0
        }
        left-=i32(n)
    }
    m.early_read=(m.early_read+n)&(EARLY_FRAMES-1)
}

// Applies gains of each source channel to each output, ramped from g0 to g1, to stereo frames [from,to) of out in
// place: what segments_mix would have mixed them at.
@(private)
gains_ramp :: proc "contextless" (out:[^]f32,from,to:int,g0,g1:[4]f32) #no_bounds_check {
    if to<=from {return}
    dg:=(g1-g0)/f32(to-from)
    for k in from..<to {
        g:=g0+dg*f32(k-from)
        left,right:=out[k*2],out[k*2+1]
        out[k*2]=left*g[0]+right*g[2]
        out[k*2+1]=left*g[1]+right*g[3]
    }
}
