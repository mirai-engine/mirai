package vfx

import "core:math"
import "core:math/linalg"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "plugins:vfx/runtime/effect"

PARTICLE_BIRTHS :: SPAWNS // groups of births a clock keeps

// Particles an emitter started: count of them, per at each instant, the first
// instant at time (seconds of the clock) and the next ones spacing seconds
// apart. first: the index of the first among every birth of the emitter.
// segment: the stretch of emission they are of (Emitter_Clock.segment).
Particle_Birth :: struct {
    first:u64,
    time:f64,
    count,per:u32,
    spacing:f32,
    segment:u32,
}

// What of its effect the clock of an emitter follows.
Emission :: struct {
    duration,rate,rate_over_distance:f32,
    bursts:[effect.PARTICLE_BURSTS]effect.Particle_Burst,
    prewarm,program_births:bool,
    longest:f32, // lifetime of its particles at most
    tail:f32,    // seconds its last particles last, with those they start
    cull_distance:f32, // of the primary layer: m from the nearest simulation source past which the emitter waits; 0: what its span gives (cull_distance_of), negative: none
    span:f32,          // of every layer, on the primary one: m its particles take across at most; INF: not known, or what it gives reaches farther
    max_instances:u16, // of the primary layer: emitters of its effect that run at once; 0: all
}

// Where an emitter is in the cycle of its effect, and what it started.
Emitter_Clock :: struct {
    layer_group:int, // secondary clocks of the primary emitter
    time:f64,             // seconds of this generation; a paused clock stays
    burst_seq:u16, // of the primary clock: the last trigger it took, its own or of another end
    active:bool, // previous active flag, including after a non-looping cycle ends
    followed:bool, // burst_seq and active are of its emitter
    generation:u32,       // a restart starts another: the renderer drops the particles of the one before
    paused:bool,          // nothing moves: neither the clock nor its particles
    culled:bool,          // of the primary clock: too far from every simulation source, or past the max_instances of its effect: as paused, and not drawn
    done:bool,            // its cycle ended and its last particles died
    placed:bool,
    windows_full:bool,    // live windows needed merging in this generation
    program_until:f64,   // end of the latest active interval for GPU births
    pending:f64,          // fraction of a particle of the rate
    travelled:f64,        // of the distance
    position:[3]f32,      // where it was the step before
    emitted:u64,          // births since it began, of every generation
    first:u64,            // emitted when this generation began
    last:f64,             // time of its last birth; -max for none
    births:[PARTICLE_BIRTHS]Particle_Birth, // the latest, in the order of their indices
    birth_count:u32,
    emitting:bool,        // it emitted in its last step
    begun:bool,           // its cycle emitted: false while time only passes over an inactive emitter
    segment:u32,          // stretches of emission it began: one each time it starts to emit again or its entity jumps (core.Jump); the ribbon of its births
    layers:u8, // additional clocks of the primary emitter
    resolved:u64 `mirai:"transient"`, // what emission was resolved from, with handles of loaded assets
    emission:Emission,
}

// What a clock follows of an effect: its emission, and how long its last
// particles and those their sub effect starts live.
emission_of :: proc(a:^host.Assets,info:^effect.Particle_Info) -> (e:Emission) {
    e={duration=max(info.duration,0.001),rate=info.rate,rate_over_distance=info.rate_over_distance,bursts=info.bursts,prewarm=info.prewarm}
    e.cull_distance,e.max_instances=info.cull_distance,info.max_instances
    e.span=emission_span(info)
    e.longest=max(info.lifetime[0],info.lifetime[1],0.001)
    e.tail=e.longest
    if a!=nil && a.renderer!=nil {
        if program:=erender.program_find(a,base.text_get(info.program[:]),.Vfx);program!=nil {
            e.program_births=program.births
        }
    }
    if info.trigger!=.None && info.sub_particle!={} {
        sub:=particle_resolve(a,info.sub_particle,nil)
        e.tail+=max(sub.lifetime[0],sub.lifetime[1],0)
    }
    return
}

// What a layer takes across, from its values alone, so that every machine finds
// the same. INF for one whose particles go where a program, a mesh, another
// particle or a body takes them, or that lights what is around it.
@(private)
emission_span :: proc(info:^effect.Particle_Info) -> f32 {
    if info.program[0]!=0 || info.render==.Mesh || info.render==.Light || info.light.intensity>0 ||
        info.shape==.Surface || info.trigger!=.None && info.sub_particle!={} {return math.INF_F32}
    return emitter_reach(info,1,0,linalg.length(GRAVITY),0,0)
}

// Metres past which an emitter waits; 0: none. By itself, one that loops
// waits where all of it is about CULL_PIXELS of a view of 1080 lines and 60
// degrees: a burst that waited would come late.
CULL_PIXELS :: 4
CULL_LEAST :: f32(50) // the camera is not where the source is
@(private)
cull_distance_of :: proc "contextless" (e:^Emission,scale:[3]f32,loops:bool) -> f32 {
    if e.cull_distance!=0 {return max(e.cull_distance,0)}
    if !loops || !(e.span<math.INF_F32) {return 0}
    wide:=max(abs(scale.x),abs(scale.y),abs(scale.z),1)
    return max(e.span*wide*(935.0/CULL_PIXELS),CULL_LEAST)
}

// Piecewise linear between keys at ascending times; past the ends, the end
// keys. As particle_curve and particle_gradient of particles.slang, edges
// included: keys closer than 1e-5 ramp over 1e-5.
keys_at :: proc "contextless" (times:[]f32,values:[]$T,x:f32) -> T {
    count:=min(len(times),len(values))
    if count==0 {
        zero:T
        return zero
    }
    previous_time,previous:=times[0],values[0]
    if x<=previous_time {return previous}
    for i in 1..<effect.particle_key_count(times[:count]) {
        if x<=times[i] {return previous+(values[i]-previous)*math.saturate((x-previous_time)/max(times[i]-previous_time,1e-5))}
        previous_time,previous=times[i],values[i]
    }
    return previous
}

// Another cycle of the generation the clock is in.
@(private)
clock_begin :: proc(c:^Emitter_Clock) {
    // Keep any finishing tail at its actual age across a cycle reset.
    for &b in c.births[:c.birth_count] {b.time-=c.time}
    c.last-=c.time
    c.time,c.pending,c.done,c.program_until,c.emitting,c.begun=0,0,false,0,false,false
}

// Starts the clock again: another generation, which the renderer starts empty.
clock_restart :: proc(clock:^Emitter_Clock) {
    clock.generation+=1
    clock.time,clock.pending,clock.travelled,clock.done,clock.program_until=0,0,0,false,0
    clock.windows_full,clock.emitting,clock.begun=false,false,false
    clock.first,clock.last=clock.emitted,-max(f64)
    clock.births={}
    clock.birth_count=0
}

// Adds births to the clock: they take the next indices. A clock full of
// births joins its two oldest groups of one segment (the two oldest when all
// differ), spread between their first and last instants.
births_add :: proc(clock:^Emitter_Clock,time:f64,count,per:u32,spacing:f32) {
    if count==0 {return}
    birth:=Particle_Birth{first=clock.emitted,time=time,count=count,per=max(per,1),
        spacing=spacing,segment=clock.segment}
    clock.emitted+=u64(count)
    clock.last=max(clock.last,birth_end(birth))
    if clock.birth_count>0 && per==1 && spacing>0 {
        last:=&clock.births[clock.birth_count-1]
        next:=last.time+f64(last.count)*f64(last.spacing)
        if last.segment==clock.segment && last.per==1 && last.spacing>0 &&
            abs(last.spacing-spacing)<=1e-5 && abs(next-time)<=max(1e-4,0.25*f64(spacing)) &&
            last.count<=max(u32)-count {
            // Anchor at the newest exact instant. Rounded spacing must not drift over hours.
            last.time=time-f64(last.count)*f64(spacing)
            last.spacing=spacing
            last.count+=count
            return
        }
    }
    if clock.birth_count==PARTICLE_BIRTHS && clock.emission.longest>0 {
        low:=clock.time-f64(clock.emission.longest)
        n:=0
        for old in clock.births {
            if birth_end(old)<=low {continue}
            clock.births[n]=old
            n+=1
        }
        clock.birth_count=u32(n)
        if birth_end(birth)<=low {return}
    }
    if clock.birth_count==PARTICLE_BIRTHS {
        clock.windows_full=true
        at:=0
        for i in 0..<PARTICLE_BIRTHS-1 {
            if clock.births[i].segment==clock.births[i+1].segment {at=i;break}
        }
        a,b:=clock.births[at],clock.births[at+1]
        end:=max(birth_end(a),birth_end(b))
        start:=min(a.time,b.time)
        total:=min(a.count,max(u32)-b.count)+b.count
        clock.births[at+1]={first=a.first,time=start,count=total,per=1,spacing=total>1?f32((end-start)/f64(total-1)):0,segment=a.segment}
        copy(clock.births[at:PARTICLE_BIRTHS-1],clock.births[at+1:])
        clock.birth_count-=1
    }
    clock.births[clock.birth_count]=birth
    clock.birth_count+=1
}

birth_instants :: proc "contextless" (b:Particle_Birth) -> u32 {
    return (b.count-1)/max(b.per,1)+1
}

birth_end :: proc "contextless" (b:Particle_Birth) -> f64 {
    return b.time+f64(birth_instants(b)-1)*f64(b.spacing)
}

// Advances the clock of an emitter dt seconds, with the births of that time:
// its rate, the bursts the cycle reaches, the distance the
// emitter moved and, at the start of a looping generation that asks it, a
// whole life of births before it (a prewarm).
emission_step :: proc(clock:^Emitter_Clock,e:^Emission,emitting,looping:bool,position:[3]f32,dt:f32) {
    if !clock.placed {
        clock.position,clock.placed=position,true
        if clock.birth_count==0 {clock.last=-max(f64)}
    }
    if clock.paused || !(dt>=0) {return}
    duration:=f64(e.duration)
    before:=clock.time
    after:=before+f64(dt)
    clock.time=after
    over:=!looping && before>=duration
    // Emission that starts again begins another segment: its ribbon does not join the last one.
    starting:=emitting && !over && !clock.emitting
    if starting {clock.segment+=1}
    clock.emitting=emitting && !over
    if emitting && !over {
        clock.begun=true
        warm:=starting && before==0 && e.prewarm && looping && e.longest>0
        if warm && e.rate>0 {
            count:=u32(min(f64(e.rate)*f64(e.longest),f64(1<<20)))
            if count>0 {births_add(clock,-f64(e.longest),count,1,e.longest/f32(count))}
        }
        end:=looping?after:min(after,duration)
        if e.program_births && end>before {
            clock.program_until=end
            clock.last=max(clock.last,end)
        }
        if active:=end-before;active>0 && e.rate>0 {
            rate:=f64(e.rate)
            total:=clock.pending+rate*active
            whole:=math.floor(total)
            if whole>0 {births_add(clock,before+(1-clock.pending)/rate,u32(min(whole,f64(max(u32)))),1,f32(1/rate))}
            clock.pending=total-whole
        }
        for burst in e.bursts {
            if burst.count==0 || f64(burst.time)>duration {continue}
            left:= -f64(e.longest) if warm else before
            burst_births(clock,burst,duration,looping,left,after,starting && before==0 && !warm)
        }
        if e.rate_over_distance>0 {
            moved:=linalg.length(position-clock.position)
            clock.travelled+=f64(moved*e.rate_over_distance)
            whole:=math.floor(clock.travelled)
            if whole>0 {
                spacing:=f64(dt)/whole
                births_add(clock,before+spacing,u32(min(whole,f64(max(u32)))),1,f32(spacing))
            }
            clock.travelled-=whole
        }
    }
    clock.position=position
    emission_done(clock,e,emitting,looping)
}

@(private)
emission_done :: proc(clock:^Emitter_Clock,e:^Emission,emitting,looping:bool) {
    finished:=!looping && clock.time>=f64(e.duration) || !emitting && clock.last>-max(f64)
    clock.done=finished && clock.time-clock.last>=f64(e.tail)
}

// Occurrence indices in (low, high], optionally including the left endpoint.
@(private)
burst_window :: proc(b:effect.Particle_Burst,start,duration,low,high:f64,inclusive:bool) -> (first,last:f64) {
    at:=start+f64(b.time)
    if at>high || start+duration<low {return 0,-1}
    if b.interval<=0 || b.cycles<=1 {
        if at>low || inclusive && at==low {return 0,0}
        return 0,-1
    }
    dt:=f64(b.interval)
    first=max(0,math.ceil((low-at)/dt))
    if !inclusive && at+first*dt<=low {first+=1}
    last=min(f64(b.cycles-1),math.floor((duration-f64(b.time))/dt),math.floor((high-at)/dt))
    return
}

// The occurrences of a burst in (before, after] of the clock, and at 0 when
// the clock starts there; those of one cycle go in one group.
@(private)
burst_births :: proc(clock:^Emitter_Clock,burst:effect.Particle_Burst,duration:f64,looping:bool,before,after:f64,inclusive:bool) {
    interval:=f64(burst.interval)
    first_cycle,last_cycle:=f64(0),f64(0)
    if looping {first_cycle,last_cycle=math.floor(before/duration),math.floor(after/duration)}
    // A step longer than many cycles takes the last of them.
    first_cycle=max(first_cycle,last_cycle-63)
    for i in 0..<64 {
        cycle:=first_cycle+f64(i)
        if cycle>last_cycle {break}
        start:=cycle*duration
        first,last:=burst_window(burst,start,duration,before,after,inclusive)
        if last<first {continue}
        at:=start+f64(burst.time)+first*interval
        count:=u32(min((last-first+1)*f64(burst.count),f64(max(u32))))
        births_add(clock,at,count,burst.count,f32(interval))
    }
}

// Particles an effect needs alive at once when it does not say.
emitter_capacity :: proc(info:^effect.Particle_Info,loops:=true) -> u32 {
    if info.max_particles>0 {return info.max_particles}
    return u32(clamp(effect.particle_alive(info,loops)*1.25+16,16,f32(1<<20)))
}

// The effect inputs, the stamp of the entity's values and the shader
// generation (its program says what the effect does) as last resolved.
emission_key :: proc(particle:base.Asset_Id,stamp:u64,revision:u64=0,preset:=effect.Particle_Preset.Default,shaders:u64=0) -> u64 {
    key:=base.hash_combine(base.hash_combine(particle[0],particle[1]),stamp)
    if preset!=.Default {key=base.hash_combine(key,u64(preset))}
    if revision!=0 {key=base.hash_combine(key,revision)}
    if shaders!=0 {key=base.hash_combine(key,shaders)}
    return key|1
}

// The stamp of the row of an entity, 0 without one: it moves when the row is
// written, added or taken.
@(private)
row_stamp :: proc "contextless" (rows:^core.Table($T,$A),e:core.Entity) -> u64 {
    at:=core.row_of(rows,e)
    // The low bit marks a new row until settle clears it.
    return at>=0?core.stamp(rows,at)&~u64(1):0
}
