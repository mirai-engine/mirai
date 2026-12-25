package mirai_audio

import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"
import "core:time"

AUDIO_BENCHMARK :: #config(AUDIO_BENCHMARK,false)

@(private="file")
Scenario :: enum {
    // Sounds at the rate of the mixer, as every imported one is: at their own pitch they are
    // copied, at another resampled.
    Mono_Direct,Mono_Pitched,Stereo_Direct,Stereo_Pitched,
    // Spatial voices that move every 10 ms: within 2.5 m and in sight, 30 to 50 m away, hidden, or
    // within 2.5 m of a listener in CO2, which takes the highs past 24 dB; or near with the 24 early reflections of
    // a box room of 6 by 3 by 4 m, two orders of image sources, whose delays move with them.
    Speakers_Near,Speakers_Far,Speakers_Occluded,Speakers_Gas,Speakers_Reflected,
    // Near and reflected as Speakers_Reflected, stereo voices: by their mid and by each channel (Reflection_Width).
    Speakers_Reflected_Stereo,
    // Near, each a voice whose vocal tract SF6 fills (formants moved by 0.389): FORMANT_SLOTS of them move theirs.
    Speakers_Sung,
    Headphones_Near,Headphones_Far,Headphones_Occluded,Headphones_Gas,Headphones_Reflected,
    Mixed_Buses,
    // Voices that send half of themselves to the room reverb, ringing for about a second: the plate and the network.
    Room_Reverb,
}

// Time to mix 10 ms of audio (480 frames at 48 kHz) with every voice playing; the spatial scenarios at each
// Eq_Depth, the room reverb at each Reverb_Model.
@(test)
benchmark_mixing_ten_milliseconds :: proc(t:^testing.T) {
    if !AUDIO_BENCHMARK {return}
    FRAMES :: 480
    RUNS :: 2000
    out:=make([]f32,FRAMES*2)
    defer delete(out)
    times:=make([]f64,RUNS)
    defer delete(times)
    for scenario in Scenario {
        headphones:=scenario>=.Headphones_Near && scenario<=.Headphones_Reflected
        spatial:=scenario>=.Speakers_Near && scenario<=.Headphones_Reflected
        reflected:=scenario==.Speakers_Reflected || scenario==.Headphones_Reflected || scenario==.Speakers_Reflected_Stereo
        far:=scenario==.Speakers_Far || scenario==.Headphones_Far
        gas:=scenario==.Speakers_Gas || scenario==.Headphones_Gas
        for depth in Eq_Depth do for model in Reverb_Model do for width in Reflection_Width do for count in ([?]int{64,256}) {
            if depth!=.Steam_Audio && !spatial || model!=.Plate && scenario!=.Room_Reverb {continue}
            if width!=.Mid && scenario!=.Speakers_Reflected_Stereo {continue}
            m:=test_mixer(t,{voice_capacity=count,command_capacity=16384,output=.Headphones if headphones else .Speakers,eq_depth=depth,reverb_model=model,reflection_width=width})
            defer mixer_destroy(m)
            if scenario==.Room_Reverb {testing.expect(t,reverb_set(m,{room_size=0.125,wet=1,width=1}))}
            if gas {testing.expect(t,listener_air_set(m,0,{0.005173,0.2055,6.4669},266))}
            mono:=test_mono(t,m,RATE,proc(i:int) -> f32 {return 0.01*math.sin_f32(f32(i)*0.05)})
            stereo:=test_stereo(t,m,RATE,proc(i:int) -> f32 {return 0.01*math.sin_f32(f32(i)*0.05)})
            buses:[3]Bus
            for &bus in buses {bus,_=bus_create(m)}
            if scenario==.Mixed_Buses {
                bus_set_filter(m,buses[0],0,{kind=.Lowpass,frequency=4000})
                bus_set_filter(m,buses[1],0,{kind=.Lowpass,frequency=800})
                bus_set_filter(m,buses[1],1,{kind=.Peak,frequency=2000,q=1,gain=-6})
                bus_set_duck(m,buses[0],{source=buses[2],threshold=0.001,amount=0.5,attack=0.01,release=0.2})
            }
            voices:=make([]Voice,count,context.temp_allocator)
            for &voice,i in voices {
                desc:=VOICE_DEFAULT
                desc.loop=true
                desc.pan=f32(i%9)/4-1
                desc.offset=f64(i)*0.003
                sound:=mono
                switch scenario {
                case .Mono_Direct:
                case .Mono_Pitched:desc.pitch=0.8+f32(i%8)*0.05
                case .Stereo_Direct:sound=stereo
                case .Stereo_Pitched:sound=stereo;desc.pitch=0.8+f32(i%8)*0.05
                case .Speakers_Near,.Speakers_Far,.Speakers_Occluded,.Speakers_Gas,.Speakers_Reflected,.Speakers_Reflected_Stereo,.Speakers_Sung,.Headphones_Near,.Headphones_Far,.Headphones_Occluded,.Headphones_Gas,.Headphones_Reflected:
                    desc.spatial=true;desc.doppler=1
                    desc.position=bench_place(i,0,far)
                    if scenario==.Speakers_Occluded || scenario==.Headphones_Occluded {desc.occlusion=1}
                    if scenario==.Speakers_Sung {desc.formants=0.389}
                    if scenario==.Speakers_Reflected_Stereo {sound=stereo;desc.attenuation.spread=2}
                case .Room_Reverb:desc.reverb=0.5
                case .Mixed_Buses:
                    sound=stereo if i%4==1 else mono;desc.pitch=0.9 if i%2==0 else 1
                    desc.bus=buses[i%3];desc.spatial=i%4==0;desc.position={f32(i%16)-8,0,-2}
                }
                voice=voice_play(m,sound,desc)
                if reflected {
                    images:=bench_images(desc.position)
                    testing.expect(t,voice_set_reflections(m,voice,images[:]))
                }
            }
            testing.expect_value(t,mixer_stats(m).commands_dropped,u64(0))
            mixer_render(m,out)
            testing.expect_value(t,mixer_stats(m).voices_active,count)
            for &sample,run in times {
                if spatial {
                    // Every voice and the listener move every 10 ms: all positions are worked out again.
                    for voice,i in voices {voice_set_position(m,voice,bench_place(i,run,far),{1,0,0})}
                    listener_set(m,{f32(run%50)*0.01,0,0},1)
                }
                start:=time.tick_now()
                mixer_render(m,out)
                sample=f64(time.duration_microseconds(time.tick_since(start)))
            }
            slice.sort(times)
            fmt.printfln("%-25v %-11v %-7v %-6v %3d voices: median %7.1f us, best %7.1f us, 99th percentile %7.1f us (%.2f%% of 10 ms)",scenario,depth,model,width,count,times[RUNS/2],times[0],times[RUNS*99/100],times[RUNS/2]/100)
        }
    }
}

// The 24 image sources of a source at p in a box of 6 by 3 by 4 m about the origin, up to two reflections: the
// lattice of Allen and Berkley 1979, each wall giving back 0.9, 0.8 and 0.7 of the bands.
@(private="file")
bench_images :: proc(p:[3]f32) -> (images:[REFLECTIONS_MAX]Reflection) {
    half:=[3]f32{3,1.5,2}
    k:=0
    for nx in -2..=2 do for ny in -2..=2 do for nz in -2..=2 {
        order:=abs(nx)+abs(ny)+abs(nz)
        if order==0 || order>2 {continue}
        n:=[3]int{nx,ny,nz}
        for axis in 0..<3 {
            images[k].position[axis]=p[axis]+2*half[axis]*f32(n[axis]) if n[axis]%2==0 else 2*half[axis]*f32(n[axis])-p[axis]
        }
        images[k].reflectance=[3]f32{0.9,0.8,0.7}*[3]f32{0.9,0.8,0.7} if order==2 else {0.9,0.8,0.7}
        k+=1
    }
    return
}

// Where spatial voice i is in run: around the listener, ahead, drifting.
@(private="file")
bench_place :: proc(i,run:int,far:bool) -> [3]f32 {
    near:=[3]f32{f32(i%5)*0.5-1+f32(run%100)*0.005,f32(i%3)*0.3-0.3,-1.5-f32(i%4)*0.25}
    return near*20 if far else near
}

// The time of the game thread of a tick that starts 1, 8 and 32 voices of a
// loaded sound in one batch, on a mixer with a decoder thread: an Ogg Vorbis
// at 44.1 kHz and a lossless sound at the rate of the mixer.
@(test)
benchmark_starts_on_one_tick :: proc(t:^testing.T) {
    if !AUDIO_BENCHMARK {return}
    RUNS :: 200
    samples:=make([]i16,48000,context.temp_allocator)
    for &sample,i in samples {sample=i16(9000*math.sin_f32(f32(i)*0.031))}
    lossless,_:=lossless_encode(samples,1,MIXER_RATE,context.temp_allocator)
    Named :: struct {name:string,file:[]u8}
    times:=make([]f64,RUNS,context.temp_allocator)
    for sound_file in ([?]Named{{"Ogg Vorbis",#load("testdata/sine_mono.ogg")},{"lossless",lossless}}) {
        for count in ([?]int{1,8,32}) {
            m:=test_mixer(t,{voice_capacity=64,decoder_thread=true})
            sound,_:=sound_load(m,sound_file.file)
            out:=make([]f32,CHUNK_FRAMES*8*2,context.temp_allocator)
            for &sample in times {
                start:=time.tick_now()
                mixer_batch_begin(m)
                for _ in 0..<count {voice_play(m,sound)}
                mixer_batch_end(m)
                sample=time.duration_microseconds(time.tick_since(start))
                // Every voice ends before the next tick of the measure.
                for &shadow,i in m.shadows {
                    if shadow.active {command_push(m,{kind=.Voice_Stop,index=u32(i),generation=shadow.generation})}
                }
                mixer_render(m,out)
                mixer_render(m,out)
                for m.free_count<len(m.shadows) || m.free_feed_count<len(m.feeds) {mixer_render(m,out[:CHUNK_FRAMES*2]);mixer_update(m)}
            }
            mixer_destroy(m)
            slice.sort(times)
            fmt.printfln("%-10s %2d starts on one tick: median %7.1f us, 90th %7.1f us",sound_file.name,count,times[RUNS/2],times[RUNS*9/10])
        }
    }
}
