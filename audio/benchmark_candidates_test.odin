package mirai_audio

import "core:fmt"
import "core:math"
import "core:testing"
import "core:time"

// A call of each hot loop of the mixer, alone: the room reverb's
// network through its transform (hadamard, a call each sample), and a cascade of 3 to 5 biquads over a chunk
// (eq_run). Their share of a chunk is measured by engine/audio's bench_candidates, which may sample the thread.
// mirai test audio benchmark_candidates_alone --no-gpu --release -define:AUDIO_BENCHMARK=true
@(test)
benchmark_candidates_alone :: proc(t:^testing.T) {
    if !AUDIO_BENCHMARK {return}
    {
        s:[NETWORK_LINES]f32
        for &x,i in s {x=f32(i+1)*0.01}
        CALLS :: 4_000_000
        best:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {hadamard(&s)}
            best=min(best,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        fmt.printfln("  alone: hadamard %.2f ns a call (%v)",best/CALLS,s[0])
    }
    for count in BANDS..=EQ_STAGES {
        filters:[EQ_STAGES]Biquad
        states:[EQ_STAGES]Biquad_State
        for &f in filters {f={b0=0.2,b1=0.4,b2=0.2,a1=-0.5,a2=0.3}}
        input,samples:[CHUNK_FRAMES]f32
        for &x,i in input {x=math.sin_f32(f32(i)*0.05)}
        CALLS :: 20_000
        best:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {
                samples=input
                eq_run(&filters,&states,samples[:],count)
            }
            best=min(best,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        // The copy of the input each call is timed alone and taken off.
        refill:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {samples=input;eq_touch(&samples)}
            refill=min(refill,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        fmt.printfln("  alone: eq_run of %d stages %.2f us a call of %d frames (%v)",count,(best-refill)/CALLS/1000,CHUNK_FRAMES,samples[0])
    }
    // In place: the room reverb's network of the Room_Reverb scenario (64 voices sending half to it), after a
    // second of it; its 16 cascades over a chunk, on copies of their states and of what its lines held, and the
    // whole of network_run.
    {
        m:=test_mixer(t,{voice_capacity=64,command_capacity=16384,output=.Speakers,reverb_model=.Network})
        defer mixer_destroy(m)
        testing.expect(t,reverb_set(m,{room_size=0.125,wet=1,width=1}))
        mono:=test_mono(t,m,RATE,proc(i:int) -> f32 {return 0.01*math.sin_f32(f32(i)*0.05)})
        for i in 0..<64 {
            desc:=VOICE_DEFAULT
            desc.loop,desc.pan,desc.offset,desc.reverb=true,f32(i%9)/4-1,f64(i)*0.003,0.5
            voice_play(m,mono,desc)
        }
        out:=make([]f32,CHUNK_FRAMES*2)
        defer delete(out)
        for _ in 0..<RATE/CHUNK_FRAMES {mixer_render(m,out)}
        net:=&m.network
        counts:[NETWORK_LINES]int
        for c,i in net.counts {counts[i]=int(c)}
        CALLS :: 20_000
        scratch:=new([NETWORK_LINES][CHUNK_FRAMES]f32)
        defer free(scratch)
        states:[NETWORK_LINES][EQ_STAGES]Biquad_State
        best:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {
                scratch^=net.scratch
                states=net.states
                for i in 0..<NETWORK_LINES {eq_run(&net.filters[i],&states[i],scratch[i][:],counts[i])}
            }
            best=min(best,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        copies:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {scratch^=net.scratch;states=net.states;eq_touch(&scratch[0])}
            copies=min(copies,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        fmt.printfln("  in place: the network's 16 cascades (stages %v) %.2f us a chunk, %.2f us a cascade",counts,(best-copies)/CALLS/1000,(best-copies)/CALLS/1000/NETWORK_LINES)
        params:=Reverb{room_size=0.125,wet=1,width=1}
        input:=make([]f32,CHUNK_FRAMES*2)
        defer delete(input)
        for &x,i in input {x=0.01*math.sin_f32(f32(i)*0.05)}
        best=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<2000 {network_run(net,params,net.made,raw_data(input),raw_data(out),CHUNK_FRAMES)}
            best=min(best,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        fmt.printfln("  in place: network_run %.2f us a chunk",best/2000/1000)
    }
    // In place: the EQ of 64 spatial voices far away (air) or occluded, at each Eq_Depth, after a second of them
    // moving: of each voice whose EQ is on, its cascade over a chunk, on copies of its state.
    Case :: struct {name:string,far,occluded:bool,depth:Eq_Depth}
    for c in ([]Case{{"Speakers_Far",true,false,.Steam_Audio},{"Speakers_Far",true,false,.Deep},{"Speakers_Occluded",false,true,.Steam_Audio},{"Speakers_Occluded",false,true,.Deep}}) {
        m:=test_mixer(t,{voice_capacity=64,command_capacity=16384,output=.Speakers,eq_depth=c.depth})
        defer mixer_destroy(m)
        mono:=test_mono(t,m,RATE,proc(i:int) -> f32 {return 0.01*math.sin_f32(f32(i)*0.05)})
        place :: proc(i,run:int,far:bool) -> [3]f32 {
            near:=[3]f32{f32(i%5)*0.5-1+f32(run%100)*0.005,f32(i%3)*0.3-0.3,-1.5-f32(i%4)*0.25}
            return near*20 if far else near
        }
        voices:[64]Voice
        for &voice,i in voices {
            desc:=VOICE_DEFAULT
            desc.loop,desc.pan,desc.offset,desc.spatial,desc.doppler=true,f32(i%9)/4-1,f64(i)*0.003,true,1
            desc.position=place(i,0,c.far)
            if c.occluded {desc.occlusion=1}
            voice=voice_play(m,mono,desc)
        }
        out:=make([]f32,CHUNK_FRAMES*2)
        defer delete(out)
        for run in 0..<RATE/CHUNK_FRAMES {
            for voice,i in voices {voice_set_position(m,voice,place(i,run,c.far),{1,0,0})}
            listener_set(m,{f32(run%50)*0.01,0,0},1)
            mixer_render(m,out)
        }
        on,stages:=0,0
        for &v in m.voices {
            if !v.eq_on {continue}
            on+=1
            stages+=int(v.eq_count[v.eq_current])
        }
        samples:[CHUNK_FRAMES]f32
        for &x,i in samples {x=0.01*math.sin_f32(f32(i)*0.05)}
        scratch:[CHUNK_FRAMES]f32
        CALLS :: 2000
        best:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {
                for &v in m.voices {
                    if !v.eq_on {continue}
                    current:=int(v.eq_current)
                    state:=v.eq_state[current][0]
                    scratch=samples
                    eq_run(&v.eq[current],&state,scratch[:],int(v.eq_count[current]))
                }
            }
            best=min(best,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        copies:=max(f64)
        for _ in 0..<5 {
            start:=time.tick_now()
            for _ in 0..<CALLS {for &v in m.voices {if v.eq_on {scratch=samples;eq_touch(&scratch)}}}
            copies=min(copies,f64(time.duration_nanoseconds(time.tick_since(start))))
        }
        fmt.printfln("  in place: %s %v, %d voices with their EQ on (%.1f stages each): their cascades %.2f us a chunk",c.name,c.depth,on,f64(stages)/f64(max(on,1)),(best-copies)/CALLS/1000)
    }
}

// Keeps the copy before it from being left out.
@(private="file")
eq_touch :: proc "contextless" (samples:^[CHUNK_FRAMES]f32) {
    @(static) sink:f32
    sink+=samples[0]
}
