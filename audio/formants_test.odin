package mirai_audio

import "core:math"
import "core:testing"
import mm "mirai:std/math"

// A voice whose formants move by 1 comes out as it went in, FORMANT_FRAME samples later, and is silent before; its
// last FORMANT_FRAME samples, in the frames still open when its sound ends, are not checked.
@(test)
formants_moved_by_one_change_nothing :: proc(t:^testing.T) {
    m:=test_mixer(t)
    defer mixer_destroy(m)
    noise:=make([]f32,8192,context.temp_allocator)
    state:=u32(1)
    for &x in noise {state=state*1664525+1013904223;x=f32(state>>8)/f32(1<<24)-0.5}
    sound,_:=sound_create(m,noise,1,MIXER_RATE)
    desc:=VOICE_DEFAULT
    desc.formants=1
    testing.expect(t,voice_play(m,sound,desc)!=0)
    out:=test_render(m,8192+FORMANT_FRAME)
    centered:=f32(math.SQRT_TWO/2)
    worst:f32
    for x,i in noise[:len(noise)-FORMANT_FRAME] {worst=max(worst,abs(out[(i+FORMANT_FRAME)*2]-x*centered))}
    for i in 0..<FORMANT_FRAME {worst=max(worst,abs(out[i*2]))}
    testing.expectf(t,worst<1e-4,"%v off",worst)
}

// A vowel [a] of 120 Hz, its formants at 700, 1080 and 2600 Hz (Fant's subject, table 2.31-1), sung through a tract
// whose formants move by 0.773 (CO2), 1 and 1.3: the three peaks of the envelope of its harmonics come out within a
// harmonic of where each formant moves (formant_moved), and between the harmonics there is little: the pitch is
// still 120 Hz. Scaled moves each by 0.773 alone, the first to 541 Hz where the wall holds it at 549.
@(test)
formants_move_and_the_pitch_stays :: proc(t:^testing.T) {
    F0 :: 120
    FORMANTS :: [3]f32{700,1080,2600}
    voice:=make([]f32,MIXER_RATE,context.temp_allocator)
    for i in 0..<MIXER_RATE {voice[i]=0.05 if i%(MIXER_RATE/F0)==0 else 0}
    // Through a cascade of resonances of unity gain at 0 Hz, 100 Hz wide.
    r:=math.exp(-math.PI*100/f32(MIXER_RATE))
    formants:=FORMANTS
    for hz in formants {
        c:=2*r*math.cos(2*math.PI*hz/f32(MIXER_RATE))
        y1,y2:f32
        for &x in voice {
            y:=(1-c+r*r)*x+c*y1-r*r*y2
            y2,y1=y1,y
            x=y
        }
    }
    Case :: struct {scale:f32,form:Formant_Form}
    for c in ([]Case{{0.773,.Wall},{1,.Wall},{1.3,.Wall},{0.773,.Scaled}}) {
        scale:=c.scale
        m:=test_mixer(t)
        defer mixer_destroy(m)
        testing.expect(t,mixer_set_formant_form(m,c.form))
        sound,_:=sound_create(m,voice,1,MIXER_RATE)
        desc:=VOICE_DEFAULT
        desc.loop,desc.formants=true,scale
        testing.expect(t,voice_play(m,sound,desc)!=0)
        out:=test_render(m,MIXER_RATE)
        N :: 16384
        f:mm.Fft
        testing.expect(t,mm.fft_init(&f,N,context.allocator)==nil)
        defer mm.fft_destroy(&f,context.allocator)
        signal:=make([]f32,N,context.temp_allocator)
        spectrum:=make([]f32,N+2,context.temp_allocator)
        for &x,i in signal {x=out[(MIXER_RATE-N+i)*2]*f32(0.5-0.5*math.cos(2*math.PI*f64(i)/N))}
        mm.fft_forward(&f,signal,spectrum)
        level :: proc(spectrum:[]f32,hz:f32) -> f32 {
            b:=int(hz*N/MIXER_RATE+0.5)
            peak:f32
            for k in b-2..=b+2 {peak=max(peak,spectrum[2*k]*spectrum[2*k]+spectrum[2*k+1]*spectrum[2*k+1])}
            return peak
        }
        H :: 40
        levels:[H+2]f32
        for h in 1..=H+1 {levels[h]=level(spectrum,f32(h*F0))}
        // The three strongest harmonics that stand over their neighbours.
        peaks:[3]int
        for h in 2..=H {
            if levels[h]<levels[h-1] || levels[h]<levels[h+1] {continue}
            for slot in 0..<3 {
                if peaks[slot]==0 || levels[h]>levels[peaks[slot]] {
                    for s:=2;s>slot;s-=1 {peaks[s]=peaks[s-1]}
                    peaks[slot]=h
                    break
                }
            }
        }
        found:[3]f32
        for p,i in peaks {found[i]=f32(p*F0)}
        for hz in formants {
            near:=false
            want:=f32(formant_moved(f64(hz),f64(scale),0 if c.form==.Scaled else FORMANT_WALL))
            for at in found {near||=abs(at-want)<=F0}
            testing.expectf(t,near,"by %v, %v: a formant at %v Hz should come out near %v Hz; the peaks are at %v",scale,c.form,hz,want,found)
        }
        between:=level(spectrum,f32(peaks[0]*F0)+F0/2)
        testing.expectf(t,between<levels[peaks[0]]*0.01,"by %v: %v between harmonics against %v",scale,between,levels[peaks[0]])
    }
}

// FORMANT_SLOTS voices move their formants at once; one more plays as recorded, at once. A slot a voice gives back
// when it ends is taken by the next.
@(test)
formant_slots_are_shared :: proc(t:^testing.T) {
    m:=test_mixer(t)
    defer mixer_destroy(m)
    click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
    click[0]=1
    sound,_:=sound_create(m,click,1,MIXER_RATE)
    desc:=VOICE_DEFAULT
    desc.formants,desc.loop=1,true
    voices:[FORMANT_SLOTS]Voice
    for &v in voices {v=voice_play(m,sound,desc)}
    out:=test_render(m,CHUNK_FRAMES)
    testing.expectf(t,out[0]==0,"the voices with slots are late: %v",out[0])
    late:=voice_play(m,sound,desc)
    out=test_render(m,CHUNK_FRAMES)
    testing.expectf(t,out[0]>0.5,"the one without a slot plays at once: %v",out[0])
    used:=0
    for s in m.formant_slots {if s.used {used+=1}}
    testing.expect_value(t,used,FORMANT_SLOTS)
    for v in voices {voice_stop(m,v)}
    voice_stop(m,late)
    test_render(m,CHUNK_FRAMES*2)
    used=0
    for s in m.formant_slots {if s.used {used+=1}}
    testing.expect_value(t,used,0)
    testing.expect(t,!voice_set_formants(m,late,0) && !voice_set_formants(m,late,math.nan_f32()))
}

// Each formant moves by its own: halving the speed of sound takes a first formant of 300 Hz to 198 Hz, not 150, as
// the walls of the tract hold it up (Fant 1970, p. 131), and one of 2300 Hz to 1157 Hz, nearly half. A voice of
// 50 Hz through those two resonances comes out with its envelope's first peak on the harmonic of 200 Hz.
@(test)
the_walls_hold_the_first_formant_up :: proc(t:^testing.T) {
    testing.expectf(t,abs(formant_moved(300,0.5)-198.4)<0.1 && abs(formant_moved(2300,0.5)-1157.3)<0.1,"%v %v",formant_moved(300,0.5),formant_moved(2300,0.5))
    testing.expectf(t,abs(formant_source(formant_moved(700,0.773),0.773)-700)<1e-6,"the inverse")
    F0 :: 50
    voice:=make([]f32,MIXER_RATE,context.temp_allocator)
    for i in 0..<MIXER_RATE {voice[i]=0.05 if i%(MIXER_RATE/F0)==0 else 0}
    r:=math.exp(-math.PI*60/f32(MIXER_RATE))
    for hz in ([2]f32{300,2300}) {
        c:=2*r*math.cos(2*math.PI*hz/f32(MIXER_RATE))
        y1,y2:f32
        for &x in voice {
            y:=(1-c+r*r)*x+c*y1-r*r*y2
            y2,y1=y1,y
            x=y
        }
    }
    m:=test_mixer(t)
    defer mixer_destroy(m)
    sound,_:=sound_create(m,voice,1,MIXER_RATE)
    desc:=VOICE_DEFAULT
    desc.loop,desc.formants=true,0.5
    testing.expect(t,voice_play(m,sound,desc)!=0)
    out:=test_render(m,MIXER_RATE)
    N :: 16384
    f:mm.Fft
    testing.expect(t,mm.fft_init(&f,N,context.allocator)==nil)
    defer mm.fft_destroy(&f,context.allocator)
    signal:=make([]f32,N,context.temp_allocator)
    spectrum:=make([]f32,N+2,context.temp_allocator)
    for &x,i in signal {x=out[(MIXER_RATE-N+i)*2]*f32(0.5-0.5*math.cos(2*math.PI*f64(i)/N))}
    mm.fft_forward(&f,signal,spectrum)
    loudest,at:=f32(0),0
    for h in 2..=12 {
        b:=h*F0*N/MIXER_RATE
        p:f32
        for k in b-2..=b+2 {p=max(p,spectrum[2*k]*spectrum[2*k]+spectrum[2*k+1]*spectrum[2*k+1])}
        if p>loudest {loudest,at=p,h*F0}
    }
    testing.expectf(t,at==200,"the first peak at %v Hz",at)
}
