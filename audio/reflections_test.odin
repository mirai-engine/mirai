package mirai_audio

import "core:math"
import "core:testing"

// A mixer whose listener, at the origin and looking down -Z, hears through a medium that takes nothing over
// distance and carries sound at 343 m/s.
@(private="file")
still_mixer :: proc(t:^testing.T,desc:Mixer_Desc={}) -> ^Mixer {
    m:=test_mixer(t,desc)
    testing.expect(t,listener_air_set(m,0,{},343))
    return m
}

// A spatial voice of samples at position, falling as 1/d past 1 m, with images; hidden: its direct sound is not heard.
@(private="file")
reflected_voice :: proc(t:^testing.T,m:^Mixer,samples:[]f32,position:[3]f32,images:[]Reflection,hidden:=false,loop:=false) -> Voice {
    sound,made:=sound_create(m,samples,1,MIXER_RATE)
    testing.expect_value(t,made,Error.None)
    desc:=VOICE_DEFAULT
    desc.spatial=true
    desc.loop=loop
    desc.position=position
    desc.attenuation={model=.Inverse,min_distance=1,max_distance=100,rolloff=1}
    if hidden {desc.occlusion,desc.transmission=1,{}}
    voice:=voice_play(m,sound,desc)
    testing.expect(t,voice!=0)
    testing.expect(t,voice_set_reflections(m,voice,images))
    return voice
}

// A click 2 m ahead with one image 6 m ahead, its walls giving back 0.8: the click comes at once at a half (its
// 1/d), centered, and again after the 4 m more of its path (560 frames at 343 m/s) with all of the energy of 0.8 / 6
// of it. Its three bands add up to an all-pass of the click: none of its energy is lost or gained, and none of it
// comes early.
@(test)
an_image_is_heard_later_by_its_longer_path_and_weaker_by_its_distance :: proc(t:^testing.T) {
    m:=still_mixer(t)
    defer mixer_destroy(m)
    click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
    click[0]=1
    reflected_voice(t,m,click,{0,0,-2},{{position={0,0,-6},reflectance={0.8,0.8,0.8}}})
    out:=test_render(m,4096)
    centered:=f32(math.SQRT_TWO/2)
    testing.expectf(t,abs(out[0]-0.5*centered)<1e-5 && abs(out[1]-0.5*centered)<1e-5,"direct %v %v",out[0],out[1])
    speed:=f32(343)
    delay:=int((6-2)/speed*MIXER_RATE+0.5)
    early,energy:f64
    for i in 1..<delay {early+=f64(out[i*2])*f64(out[i*2])}
    for i in delay..<4096 {energy+=f64(out[i*2])*f64(out[i*2])}
    want:=f64(0.8/6*centered)
    testing.expectf(t,early==0,"%v before its delay",early)
    testing.expectf(t,abs(math.sqrt(energy)/want-1)<0.01,"its pressure %v, %v wanted",math.sqrt(energy),want)
    testing.expectf(t,out[delay*2]!=0,"it starts at frame %d",delay)
}

// Each band of an image is heard by the reflectance of its walls at its middle within 0.6 dB (-0.53 dB at 400 Hz),
// and a band they give nothing of 24 dB or more under it: a sine at 400 Hz, 2.53 kHz and 16 kHz from images that give back one band only.
@(test)
each_band_of_an_image_is_what_its_walls_give_back :: proc(t:^testing.T) {
    middles:=BAND_MIDDLES
    for frequency,band in middles {
        for given in 0..<BANDS {
            m:=still_mixer(t)
            defer mixer_destroy(m)
            tone:=make([]f32,MIXER_RATE,context.temp_allocator)
            for &x,i in tone {x=0.5*math.sin(2*math.PI*frequency*f32(i)/MIXER_RATE)}
            reflectance:[BANDS]f32
            reflectance[given]=1
            reflected_voice(t,m,tone,{0,0,-2},{{position={0,0,-4},reflectance=reflectance}},hidden=true,loop=true)
            out:=test_render(m,MIXER_RATE/2)
            power:f64
            for i in MIXER_RATE/4..<MIXER_RATE/2 {power+=f64(out[i*2])*f64(out[i*2])}
            rms:=math.sqrt(power/f64(MIXER_RATE/4))
            want:=0.25*0.5/math.SQRT_TWO*math.SQRT_TWO/2 // 1/4 m, the tone's rms, centered
            db:=20*math.log10(rms/want)
            if given==band {
                testing.expectf(t,abs(db)<0.6,"%v Hz from band %d: %.2f dB",frequency,given,db)
            } else {
                testing.expectf(t,db< -24,"%v Hz from band %d: %.2f dB",frequency,given,db)
            }
        }
    }
}

// A cardioid (weight 0.5, power 1) facing -Z, 2 m ahead, with one image 6 m ahead: the path that leaves it forward
// is heard as an omni's would be, the one that leaves it backward not at all, and one that does not say which way it
// leaves as an omni's. A talker sends a path that leaves behind it less than ahead, but not nothing.
@(test)
an_image_takes_what_the_source_sends_its_way :: proc(t:^testing.T) {
    energy_of :: proc(t:^testing.T,directivity:Directivity,leaves:[3]f32) -> f64 {
        m:=still_mixer(t)
        defer mixer_destroy(m)
        click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
        click[0]=1
        sound,made:=sound_create(m,click,1,MIXER_RATE)
        testing.expect_value(t,made,Error.None)
        desc:=VOICE_DEFAULT
        desc.spatial=true
        desc.position={0,0,-2}
        desc.attenuation={model=.Inverse,min_distance=1,max_distance=100,rolloff=1}
        desc.occlusion,desc.transmission=1,{}
        desc.directivity=directivity
        voice:=voice_play(m,sound,desc)
        testing.expect(t,voice_set_reflections(m,voice,{{position={0,0,-6},reflectance={0.8,0.8,0.8},leaves=leaves}}))
        out:=test_render(m,4096)
        energy:f64
        for i in 0..<4096 {energy+=f64(out[i*2])*f64(out[i*2])}
        return energy
    }
    cardioid:=Directivity{weight=0.5,power=1}
    omni:=energy_of(t,{power=1},{0,0,-1})
    forward:=energy_of(t,cardioid,{0,0,-1})
    backward:=energy_of(t,cardioid,{0,0,1})
    unknown:=energy_of(t,cardioid,{})
    testing.expectf(t,omni>0 && abs(forward/omni-1)<1e-4,"forward %v, omni %v",forward,omni)
    testing.expectf(t,backward<1e-12*omni,"backward %v",backward)
    testing.expectf(t,abs(unknown/omni-1)<1e-4,"unknown %v",unknown)
    talker:=energy_of(t,{talker=true},{0,0,1})
    testing.expectf(t,talker>0 && talker<0.6*omni,"a talker sends less behind it: %v of the omni's",talker/omni)
}

// An image to the right of the listener is heard on the right; on speakers it is panned as a voice there would be.
@(test)
an_image_is_heard_from_where_it_is :: proc(t:^testing.T) {
    m:=still_mixer(t)
    defer mixer_destroy(m)
    tone:=make([]f32,MIXER_RATE,context.temp_allocator)
    for &x,i in tone {x=0.5*math.sin(2*math.PI*1000*f32(i)/MIXER_RATE)}
    reflected_voice(t,m,tone,{0,0,-2},{{position={4,0,0},reflectance={1,1,1}}},hidden=true,loop=true)
    out:=test_render(m,MIXER_RATE/4)
    left,right:f64
    for i in MIXER_RATE/8..<MIXER_RATE/4 {left+=f64(out[i*2])*f64(out[i*2]);right+=f64(out[i*2+1])*f64(out[i*2+1])}
    testing.expectf(t,left<1e-12*right && right>0,"left %v, right %v",left,right)
}

// Images go with their voice: none takes them away, and what is in the rings plays out. What is no image is
// refused: too many, a place or a reflectance that is not a number, a reflectance out of 0 to 1, a voice that ended.
@(test)
reflections_come_and_go :: proc(t:^testing.T) {
    m:=still_mixer(t)
    defer mixer_destroy(m)
    tone:=make([]f32,MIXER_RATE,context.temp_allocator)
    for &x,i in tone {x=0.5*math.sin(2*math.PI*500*f32(i)/MIXER_RATE)}
    voice:=reflected_voice(t,m,tone,{0,0,-2},{{position={0,0,-4},reflectance={1,1,1}}},hidden=true,loop=true)
    out:=test_render(m,CHUNK_FRAMES*8)
    heard:f64
    for x in out[CHUNK_FRAMES*6*2:] {heard+=f64(x)*f64(x)}
    testing.expect(t,heard>0)
    testing.expect(t,voice_set_reflections(m,voice,nil))
    test_render(m,EARLY_FRAMES)
    out=test_render(m,CHUNK_FRAMES*4)
    for x in out {testing.expectf(t,x==0,"after its images went: %v",x)}
    many:[REFLECTIONS_MAX+1]Reflection
    testing.expect(t,!voice_set_reflections(m,voice,many[:]))
    testing.expect(t,voice_set_reflections(m,voice,many[:REFLECTIONS_MAX]))
    for bad in ([?]Reflection{{position={math.nan_f32(),0,0}},{reflectance={math.inf_f32(1),0,0}},{reflectance={1.5,0,0}},{reflectance={0,-0.1,0}}}) {
        testing.expectf(t,!voice_set_reflections(m,voice,{bad}),"%v",bad)
    }
    testing.expect(t,voice_stop(m,voice))
    test_render(m,CHUNK_FRAMES*2)
    mixer_update(m)
    testing.expect(t,!voice_set_reflections(m,voice,nil))
}

// An image that moves a little each chunk glides there: its level holds within a decibel chunk to chunk, and no
// sample jumps further than a still one lets a tone move.
@(test)
a_moving_image_glides :: proc(t:^testing.T) {
    m:=still_mixer(t)
    defer mixer_destroy(m)
    tone:=make([]f32,MIXER_RATE,context.temp_allocator)
    for &x,i in tone {x=0.5*math.sin(2*math.PI*300*f32(i)/MIXER_RATE)}
    voice:=reflected_voice(t,m,tone,{0,0,-2},{{position={0,0,-4},reflectance={1,1,1}}},hidden=true,loop=true)
    test_render(m,EARLY_FRAMES)
    step:=f32(2*math.PI*300/MIXER_RATE)*0.5*0.25 // the steepest a tone of 300 Hz moves at the level of 1/4 m
    last:f64=-1
    previous:=f32(0)
    for chunk in 0..<64 {
        testing.expect(t,voice_set_reflections(m,voice,{{position={0,0,-4-f32(chunk)*0.01},reflectance={1,1,1}}}))
        out:=test_render(m,CHUNK_FRAMES)
        power:f64
        for i in 0..<CHUNK_FRAMES {
            power+=f64(out[i*2])*f64(out[i*2])
            if chunk>0 || i>0 {testing.expectf(t,abs(out[i*2]-previous)<step*1.5,"chunk %d frame %d jumps %v",chunk,i,out[i*2]-previous)}
            previous=out[i*2]
        }
        if last>0 {testing.expectf(t,abs(10*math.log10(power/last))<1,"chunk %d: %v of %v",chunk,power,last)}
        last=power
    }
}

// A voice's own low-pass dulls its reflections as it dulls it: a tone of 12 kHz reflects whole without one, and
// over 20 dB down through a low-pass at 500 Hz.
@(test)
a_dulled_voice_reflects_dulled :: proc(t:^testing.T) {
    level :: proc(t:^testing.T,cutoff:f32) -> f64 {
        m:=still_mixer(t)
        defer mixer_destroy(m)
        tone:=make([]f32,MIXER_RATE,context.temp_allocator)
        for &x,i in tone {x=0.5*math.sin(2*math.PI*12000*f32(i)/MIXER_RATE)}
        voice:=reflected_voice(t,m,tone,{0,0,-2},{{position={0,0,-4},reflectance={1,1,1}}},hidden=true,loop=true)
        testing.expect(t,voice_set_lowpass(m,voice,cutoff))
        out:=test_render(m,MIXER_RATE/4)
        power:f64
        for i in MIXER_RATE/8..<MIXER_RATE/4 {power+=f64(out[i*2])*f64(out[i*2])}
        return power
    }
    whole,dulled:=level(t,0),level(t,500)
    testing.expectf(t,whole>0 && 10*math.log10(dulled/whole)< -20,"through the low-pass: %.1f dB",10*math.log10(dulled/whole))
}

// A stereo click whose channels are opposite (all side, no mid), its direct sound hidden, 2 m ahead with one image
// 6 m ahead: by its mid alone (Mid) it reflects nothing; by each channel (Stereo) its channels come from either side
// of the image, turned by the spread of 4 m at 6 m, and are heard. A click alike in both channels reflects the
// same either way where its spread is none.
@(test)
a_stereo_voice_reflects_its_side_by_its_channels :: proc(t:^testing.T) {
    reflected :: proc(t:^testing.T,width:Reflection_Width,right:f32,spread:f32) -> (energy:f64,out:[]f32) {
        m:=still_mixer(t,{reflection_width=width})
        defer mixer_destroy(m)
        click:=make([]f32,CHUNK_FRAMES*2,context.temp_allocator)
        click[0],click[1]=1,right
        sound,made:=sound_create(m,click,2,MIXER_RATE)
        testing.expect_value(t,made,Error.None)
        desc:=VOICE_DEFAULT
        desc.spatial=true
        desc.position={0,0,-2}
        desc.attenuation={model=.Inverse,min_distance=1,max_distance=100,rolloff=1,spread=spread}
        desc.occlusion,desc.transmission=1,{}
        voice:=voice_play(m,sound,desc)
        testing.expect(t,voice_set_reflections(m,voice,{{position={0,0,-6},reflectance={0.8,0.8,0.8}}}))
        out=test_render(m,4096)
        for x in out {energy+=f64(x)*f64(x)}
        return
    }
    side_mid,_:=reflected(t,.Mid,-1,4)
    side_stereo,_:=reflected(t,.Stereo,-1,4)
    testing.expectf(t,side_mid<1e-12,"by its mid: %v",side_mid)
    testing.expectf(t,side_stereo>1e-4,"by its channels: %v",side_stereo)
    _,mid:=reflected(t,.Mid,1,0)
    _,both:=reflected(t,.Stereo,1,0)
    worst:f32
    for x,i in mid {worst=max(worst,abs(x-both[i]))}
    testing.expectf(t,worst<1e-6,"alike channels at no spread: %v apart",worst)
}
