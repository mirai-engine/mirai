package mirai_audio

import "core:log"
import "core:math"
import "core:testing"

@(private="file")
network_mixer :: proc(t:^testing.T,times:[BANDS]f32={},room:=Reverb{room_size=0.5,damping=0.5,wet=1,width=1}) -> ^Mixer {
    m:=test_mixer(t,{reverb_model=.Network})
    bus,_:=bus_create(m)
    testing.expect(t,reverb_set(m,room,bus))
    testing.expect(t,room_times_set(m,times))
    return m
}

// The times a network rings for: the low and middle bands read by octaves, the high one by a third of an octave
// about its middle. A third about 400 Hz is 92 Hz wide, too narrow for a room of 0.17 s: ISO 3382-1, 7.3, asks a
// bandwidth times a time over 16. An octave about 16 kHz holds the slope of the high shelf down from 8 kHz,
// where the network rings longer than at 16 kHz.
@(private="file")
network_times :: proc(t:^testing.T,times:[BANDS]f32={},room:=Reverb{room_size=0.5,damping=0.5,wet=1,width=1}) -> (got:[BANDS]f32) {
    for octaves,k in ([2]f64{1,1.0/3}) {
        m:=network_mixer(t,times,room)
        defer mixer_destroy(m)
        read:=room_ring_times(t,m,octaves)
        if k==0 {got[0],got[1]=read[0],read[1]} else {got[2]=read[2]}
    }
    return
}

// The network rings for the times asked of each band within 10 %, under the 5 to 12 % a listener tells apart in an
// impulse response (as Schlecht and Habets 2017 cite): from a soft room of 0.17 s to a hall of 8 s, and a hard
// room whose highs the air takes (4, 2.4, 0.4 s).
@(test)
the_network_rings_for_the_times_asked :: proc(t:^testing.T) {
    cases:=[?][BANDS]f32{{0.17,0.15,0.10},{0.5,0.4,0.25},{1.0,0.8,0.4},{2.0,1.5,0.6},{4.0,2.4,0.4},{8,6,3}}
    for want in cases {
        got:=network_times(t,want)
        for k in 0..<BANDS {
            testing.expectf(t,abs(got[k]/want[k]-1)<0.1,"asked %v s, rings %v s",want,got)
        }
    }
}

// Without times, the network rings for those the plate rings at its room_size and damping (reverb_times_of).
@(test)
an_authored_room_rings_alike_in_both :: proc(t:^testing.T) {
    for room in ([?]Reverb{{room_size=0.125,damping=0,wet=1,width=1},{room_size=0.5,damping=0.5,wet=1,width=1}}) {
        got:=network_times(t,{},room)
        want:=reverb_times_of(room.room_size,room.damping)
        for k in 0..<BANDS {testing.expectf(t,abs(got[k]/want[k]-1)<0.1,"%v: %v s, the plate %v s",room,got,want)}
    }
}

// The tails of the network and the plate at about a second carry the same energy, within 1 dB.
@(test)
the_network_is_as_loud_as_the_plate :: proc(t:^testing.T) {
    energy:[Reverb_Model]f64
    for model in Reverb_Model {
        m:=test_mixer(t,{reverb_model=model})
        defer mixer_destroy(m)
        bus,_:=bus_create(m)
        testing.expect(t,reverb_set(m,{room_size=0.125,damping=0,wet=1,width=1},bus))
        click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
        click[0]=0.25
        sound,_:=sound_create(m,click,1,MIXER_RATE)
        desc:=VOICE_DEFAULT
        desc.reverb=1
        testing.expect(t,voice_play(m,sound,desc)!=0)
        out:=make([]f32,MIXER_RATE*6*2,context.temp_allocator)
        mixer_render(m,out)
        for x,i in out[int(0.005*MIXER_RATE)*2:] {energy[model]+=f64(x)*f64(x)}
    }
    db:=10*math.log10(energy[.Network]/energy[.Plate])
    testing.expectf(t,abs(db)<1,"the network is %v dB of the plate",db)
}

// Its lines are of prime lengths, rising, all longer than a chunk, and together long enough for the mode density of
// Schroeder and Logan up to NETWORK_DENSE. No filter of a line passes more than unity at any frequency, whatever
// the times, so the network always dies down: it falls silent after a click, and frees its work.
@(test)
the_network_always_dies_down :: proc(t:^testing.T) {
    lengths:=network_lengths()
    total:=0
    for l,i in lengths {
        testing.expectf(t,prime(l) && l>CHUNK_FRAMES && (i==0 || l>lengths[i-1]),"%v",lengths)
        total+=l
    }
    testing.expectf(t,f32(total)>=0.15*NETWORK_DENSE*MIXER_RATE,"%d frames",total)
    m:=test_mixer(t,{reverb_model=.Network})
    defer mixer_destroy(m)
    for form in Network_Filter {
        m.network.form=form
        for times in ([?][BANDS]f32{{30,30,30},{30,0.1,30},{0.1,30,0.1},{30,30,0.1},{0.1,0.1,30},{2,1,0.5},{0.05,0.05,0.05},{1e9,-1,math.nan_f32()}}) {
            network_filter(&m.network,times)
            for i in 0..<NETWORK_LINES {
                all:[EQ_STAGES+1]Biquad
                all[0]=m.network.shelves[i]
                copy(all[1:],m.network.filters[i][:m.network.counts[i]])
                peak:=cascade_peak(all[:m.network.counts[i]+1])
                testing.expectf(t,peak<=NETWORK_PEAK*1.0001,"%v %v, line %d: %v",form,times,i,peak)
            }
        }
    }
    n:=network_mixer(t,{3,3,3})
    defer mixer_destroy(n)
    click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
    click[0]=0.25
    sound,_:=sound_create(n,click,1,MIXER_RATE)
    desc:=VOICE_DEFAULT
    desc.reverb=1
    testing.expect(t,voice_play(n,sound,desc)!=0)
    test_render(n,MIXER_RATE)
    testing.expect(t,!n.network.silent)
    out:=test_render(n,MIXER_RATE*30)
    tail:f64
    for x in out[len(out)-MIXER_RATE*2:] {tail+=f64(x)*f64(x)}
    testing.expectf(t,tail==0 && n.network.silent,"after 30 s: %v",tail)
}

// The model and the times go to the mixer between chunks; what is no model, or times some zero and some not, or
// none of 0 or more, is refused and changes nothing.
@(test)
the_room_reverb_takes_its_model_and_times :: proc(t:^testing.T) {
    m:=test_mixer(t)
    defer mixer_destroy(m)
    testing.expect(t,mixer_reverb_model(m)==.Plate && room_times(m)=={})
    testing.expect(t,mixer_set_reverb_model(m,.Network) && mixer_reverb_model(m)==.Network)
    testing.expect(t,!mixer_set_reverb_model(m,Reverb_Model(9)) && mixer_reverb_model(m)==.Network)
    testing.expect(t,room_times_set(m,{0.2,0.15,0.1}) && room_times(m)==[BANDS]f32{0.2,0.15,0.1})
    for bad in ([?][BANDS]f32{{0.2,0,0.1},{-1,1,1},{math.nan_f32(),1,1},{1,math.inf_f32(1),1}}) {
        testing.expectf(t,!room_times_set(m,bad),"%v",bad)
    }
    testing.expect(t,room_times(m)==[BANDS]f32{0.2,0.15,0.1} && room_times_set(m,{}))
    test_render(m,CHUNK_FRAMES)
    testing.expect(t,m.reverb_model_now==.Network && m.room_times_now=={})
    _,error:=mixer_create({reverb_model=Reverb_Model(7)})
    testing.expect_value(t,error,Error.Invalid_Desc)
}

// Measured times drive the plate as reverb_for_times says: its tail rings as the plate at that room_size and damping.
@(test)
measured_times_drive_the_plate :: proc(t:^testing.T) {
    m:=test_mixer(t)
    defer mixer_destroy(m)
    bus,_:=bus_create(m)
    testing.expect(t,reverb_set(m,{room_size=0.5,damping=0.5,wet=1,width=1},bus))
    want:=reverb_times_of(0.75,1)
    testing.expect(t,room_times_set(m,want))
    got:=room_ring_times(t,m)
    for k in 0..<BANDS {testing.expectf(t,abs(got[k]/want[k]-1)<0.05,"asked %v s, rings %v s",want,got)}
    authored,_:=reverb_get(m)
    testing.expect(t,authored.room_size==0.5,"what was authored stays")
}

// The network gives back NETWORK_ENERGY of what it is sent for each second of its time: within 3 % for rooms of 2
// and 4 s, 7 % for 1 s, which gives back a little less: its first milliseconds, before the shortest line, carry
// none, and they are more of a short tail.
@(test)
the_network_gives_back_energy_by_its_time :: proc(t:^testing.T) {
    for c in ([?]struct{time,within:f32}{{1,0.07},{2,0.03},{4,0.03}}) {
        m:=network_mixer(t,{c.time,c.time,c.time})
        defer mixer_destroy(m)
        click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
        click[0]=1
        sound,_:=sound_create(m,click,1,MIXER_RATE)
        desc:=VOICE_DEFAULT
        desc.reverb=1
        testing.expect(t,voice_play(m,sound,desc)!=0)
        out:=make([]f32,MIXER_RATE*int(c.time*8+2)*2,context.temp_allocator)
        mixer_render(m,out)
        sent:=f64(out[0])*f64(out[0])+f64(out[1])*f64(out[1])
        tail:f64
        for x in out[int(0.005*MIXER_RATE)*2:] {tail+=f64(x)*f64(x)}
        got:=tail/sent/f64(c.time)
        testing.expectf(t,abs(got/f64(NETWORK_ENERGY)-1)<f64(c.within),"%v s: %v of what it is sent a second",c.time,got)
    }
}

// In a room of measured level its tail carries that level of the energy of a source heard from 1 m, wherever the
// source is: 3 times it in a room of 2 s, from 1 m and from 4 m (a sixteenth of the direct sound) alike, within 5 %.
@(test)
a_measured_room_rings_as_loud_as_its_level_from_anywhere :: proc(t:^testing.T) {
    level:=f32(3)
    for distance in ([?]f32{1,4}) {
        m:=network_mixer(t,{2,2,2})
        defer mixer_destroy(m)
        testing.expect(t,room_levels_set(m,{level,level,level}))
        testing.expect(t,listener_air_set(m,0,{},343))
        click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
        click[0]=1
        sound,_:=sound_create(m,click,1,MIXER_RATE)
        desc:=VOICE_DEFAULT
        desc.reverb=1
        desc.spatial=true
        desc.position={0,0,-distance}
        desc.attenuation={model=.Inverse,min_distance=1,max_distance=100,rolloff=1}
        testing.expect(t,voice_play(m,sound,desc)!=0)
        out:=make([]f32,MIXER_RATE*18*2,context.temp_allocator)
        mixer_render(m,out)
        direct:=f64(out[0])*f64(out[0])+f64(out[1])*f64(out[1])
        tail:f64
        for x in out[int(0.005*MIXER_RATE)*2:] {tail+=f64(x)*f64(x)}
        near:=direct*f64(distance*distance) // the direct sound from 1 m
        testing.expectf(t,abs(tail/near/f64(level)-1)<0.05,"from %v m: the tail %v of the direct sound at 1 m",distance,tail/near)
    }
    m:=network_mixer(t,{2,2,2})
    defer mixer_destroy(m)
    testing.expect(t,!room_levels_set(m,{-1,1,1}))
    testing.expect_value(t,room_level_gain(0,2),1)
}

// How near each form of the filters of the lines rings to the times asked, as Välimäki et al. 2024 measure it (their
// eqs. 8, 9): the time a filter rings at each of 64 frequencies from 20 Hz to 20 kHz evenly in log, -60 M / (fs 20
// lg |H|), against the times asked between the middles of the bands, in log time over log frequency, and those of
// the low and the high band beyond (their nearest, IV-B), over every line and the rooms of the_network_rings_for_the
// _times_asked: Two_Stage within half the mean error of the EQ alone and a smaller worst, the default for it.
@(test)
the_two_stage_filter_rings_nearer_the_times_asked :: proc(t:^testing.T) {
    m:=test_mixer(t,{reverb_model=.Network})
    defer mixer_destroy(m)
    middles:=BAND_MIDDLES
    mean,worst:[Network_Filter]f64
    count:f64
    for form in Network_Filter {
        m.network.form=form
        for times in ([?][BANDS]f32{{0.17,0.15,0.10},{0.5,0.4,0.25},{1.0,0.8,0.4},{2.0,1.5,0.6},{4.0,2.4,0.4},{8,6,3}}) {
            network_filter(&m.network,times)
            for i in 0..<NETWORK_LINES {
                all:[EQ_STAGES+1]Biquad
                all[0]=m.network.shelves[i]
                copy(all[1:],m.network.filters[i][:m.network.counts[i]])
                for k in 0..<64 {
                    f:=20*math.pow(f64(1000),f64(k)/63)
                    want:f64
                    switch {
                    case f<=f64(middles[0]):want=f64(times[0])
                    case f>=f64(middles[2]):want=f64(times[2])
                    case:
                        b:=0 if f<f64(middles[1]) else 1
                        s:=math.ln(f/f64(middles[b]))/math.ln(f64(middles[b+1])/f64(middles[b]))
                        want=math.exp(math.ln(f64(times[b]))+(math.ln(f64(times[b+1]))-math.ln(f64(times[b])))*s)
                    }
                    g:=cascade_gain_at(all[:m.network.counts[i]+1],2*math.PI*f/MIXER_RATE)
                    rings:=-60*f64(m.network.lengths[i])/(MIXER_RATE*20*math.log10(g))
                    e:=abs(rings-want)/want
                    mean[form]+=e
                    worst[form]=max(worst[form],e)
                    if form==.Equalizer {count+=1}
                }
            }
        }
    }
    for &x in mean {x/=count}
    log.infof("the error of the times rung: Equalizer mean %.1f %%, worst %.1f %%; Two_Stage mean %.1f %%, worst %.1f %%",100*mean[.Equalizer],100*worst[.Equalizer],100*mean[.Two_Stage],100*worst[.Two_Stage])
    testing.expectf(t,mean[.Two_Stage]<0.5*mean[.Equalizer] && worst[.Two_Stage]<worst[.Equalizer],"Equalizer %v, %v; Two_Stage %v, %v",mean[.Equalizer],worst[.Equalizer],mean[.Two_Stage],worst[.Two_Stage])
}
