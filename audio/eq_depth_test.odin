package mirai_audio

import "core:math"
import "core:testing"

// What CO2 and SF6 at 20 C take of each band, nepers a meter (the rows of plugins/fluid_media, as the
// gallery of fluids measures them).
@(private="file") CO2 :: [BANDS]f32{0.005173,0.2055,6.4669}
@(private="file") SF6 :: [BANDS]f32{0.0009075,0.0363,1.4515}

@(private="file")
decibels :: proc(x:f32) -> f32 {return 20*math.log10(max(x,1e-30))}

// Deep meets each band at its middle: the low and the middle within 0.1 dB, and the high one down to 72 dB
// under the loudest, within the 2.5 dB its shelves fall short of their depth at 16 kHz. It takes as many more
// high shelves as it needs past 24 dB, and none in air nearer than about 66 m. Steam_Audio stays three filters
// with the high band at most 24 dB under (its floor is what is checked; its miss of up to 1.1 dB at the middles,
// direct.odin, is not).
@(test)
a_deep_eq_meets_each_band_at_its_middle :: proc(t:^testing.T) {
    Case :: struct {name:string,absorption:[BANDS]f32,distance,occlusion:f32,stages:int}
    cases:=[?]Case{
        {"CO2 at 1.84 m",CO2,1.84,0,5},
        {"CO2 at 0.5 m",CO2,0.5,0,4},
        {"SF6 at 1.87 m",SF6,1.87,0,3},
        {"air at 100 m",AIR_ABSORPTION,100,0,4},
        {"air at 30 m",AIR_ABSORPTION,30,0,3},
        {"behind a wall",AIR_ABSORPTION,2,1,3},
    }
    for c in cases {
        _,goal:=direct_gain_eq(1,1,air_absorption(c.distance,c.absorption),c.occlusion,TRANSMISSION_DEFAULT,.Deep)
        filters,count:=eq_filters(goal,RATE,.Deep)
        testing.expectf(t,count==c.stages,"%s: %d filters",c.name,count)
        have:=cascade_gains(filters[:count],RATE)
        for i in 0..<BANDS {
            miss:=abs(decibels(have[i])-decibels(goal[i]))
            testing.expectf(t,miss<=(0.1 if i<BANDS-1 else 2.5),"%s, band %d: %v dB for %v dB",c.name,i,decibels(have[i]),decibels(goal[i]))
        }
        _,steam:=direct_gain_eq(1,1,air_absorption(c.distance,c.absorption),c.occlusion,TRANSMISSION_DEFAULT)
        three,n:=eq_filters(steam,RATE)
        testing.expect_value(t,n,BANDS)
        testing.expectf(t,decibels(cascade_gains(three[:n],RATE)[2])>=-24.1,"%s: Steam Audio's floor",c.name)
    }
    // At the floor of Deep it takes 72 dB at most; whatever the gains, its filters stay finite.
    _,goal:=direct_gain_eq(1,1,air_absorption(1000,CO2),0,TRANSMISSION_DEFAULT,.Deep)
    testing.expectf(t,abs(decibels(goal[2])+72.25)<0.01,"the floor: %v dB",decibels(goal[2]))
    for gains in ([?][BANDS]f32{{math.nan_f32(),0.5,1e-9},{0,0,0},{math.inf_f32(1),-1,2}}) {
        filters,count:=eq_filters(gains,RATE,.Deep)
        for f in filters[:count] {testing.expectf(t,finite(f.b0) && finite(f.b1) && finite(f.b2) && finite(f.a1) && finite(f.a2),"%v: %v",gains,f)}
    }
}

@(private="file") tone_low :: proc(i:int) -> f32 {return f32(0.25*math.sin(2*math.PI*f64(i%120)/120))} // 400 Hz
@(private="file") tone_high :: proc(i:int) -> f32 {return f32(0.25*math.sin(2*math.PI*f64(i%3)/3))}    // 16 kHz

// The level of the left channel of a mixer, after the EQ has settled.
@(private="file")
level :: proc(m:^Mixer) -> f32 {
    test_render(m,CHUNK_FRAMES*4)
    out:=test_render(m,8192)
    sum:f64
    for i in 0..<len(out)/2 {sum+=f64(out[i*2])*f64(out[i*2])}
    return f32(math.sqrt(sum/f64(len(out)/2)))
}

// In CO2, 1.84 m from a voice, a tone of 16 kHz is heard 23 dB under one of 400 Hz with the EQ of Steam
// Audio and 70 dB under with Deep, as the gas takes it; the depth changes while the voice plays, both ways.
@(test)
a_deep_eq_takes_the_highs_a_gas_takes :: proc(t:^testing.T) {
    heard:[2][Eq_Depth]f32
    for tone,k in ([2]proc(i:int) -> f32{tone_low,tone_high}) {
        m:=test_mixer(t)
        defer mixer_destroy(m)
        testing.expect(t,listener_air_set(m,0,CO2,266))
        sound:=test_mono(t,m,RATE,tone)
        desc:=VOICE_DEFAULT
        desc.loop,desc.spatial,desc.position,desc.attenuation=true,true,{0,0,-1.84},{model=.None,min_distance=1,max_distance=100}
        testing.expect(t,voice_play(m,sound,desc)!=0)
        heard[k][.Steam_Audio]=level(m)
        testing.expect(t,mixer_set_eq_depth(m,.Deep) && mixer_eq_depth(m)==.Deep)
        heard[k][.Deep]=level(m)
        testing.expect(t,mixer_set_eq_depth(m,.Steam_Audio))
        testing.expectf(t,abs(decibels(level(m))-decibels(heard[k][.Steam_Audio]))<0.1,"back to Steam Audio: %v dB for %v dB",decibels(level(m)),decibels(heard[k][.Steam_Audio]))
    }
    steam:=decibels(heard[1][.Steam_Audio])-decibels(heard[0][.Steam_Audio])
    deep:=decibels(heard[1][.Deep])-decibels(heard[0][.Deep])
    testing.expectf(t,steam>-24.5 && steam<-21.5,"Steam Audio: 16 kHz %v dB under 400 Hz",steam)
    testing.expectf(t,deep>-72.5 && deep<-67.5,"Deep: 16 kHz %v dB under 400 Hz",deep)
}

@(test)
an_eq_depth_that_is_none_is_refused :: proc(t:^testing.T) {
    m,error:=mixer_create({eq_depth=Eq_Depth(7)})
    testing.expect(t,m==nil && error==.Invalid_Desc)
    m=test_mixer(t)
    defer mixer_destroy(m)
    testing.expect(t,!mixer_set_eq_depth(m,Eq_Depth(200)) && mixer_eq_depth(m)==.Steam_Audio)
}
