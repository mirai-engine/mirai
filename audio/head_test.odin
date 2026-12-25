package mirai_audio

import "core:math"
import "core:testing"

// Ahead, both ears hear alike at the same time. From the right, the right ear hears it first, by Woodworth and
// Schlosberg's a/c (1 + pi/2), 0.66 ms for a head of 8.75 cm, with its highs up toward the 6 dB of alpha = 2; the
// lows alike. The left ear, at 150 degrees from a sound 30 degrees behind the right, hears its highs down toward the
// 20 dB of alpha_min = 0.1 (Brown and Duda 1998, eqs. 2 to 5).
@(test)
the_sphere_shades_and_delays_the_far_ear :: proc(t:^testing.T) {
    ahead,ahead_lags:=head_ears({0,0,-1},343,.Sphere)
    testing.expectf(t,ahead[0]==ahead[1] && ahead_lags=={0,0},"ahead %v %v",ahead,ahead_lags)
    right,lags:=head_ears({1,0,0},343,.Sphere)
    itd:=f64(HEAD_RADIUS)/343*(1+math.PI/2)
    testing.expectf(t,lags[1]==0 && abs(f64(lags[0])/itd-1)<1e-4,"lags %v, wants %v s",lags,itd)
    testing.expectf(t,right[1][2]>1.8 && right[1][2]<2,"the near ear's highs %v",right[1][2])
    shadowed,_:=head_ears({0.866,0,0.5},343,.Sphere)
    testing.expectf(t,20*math.log10(shadowed[0][2])< -12,"the far ear's highs %v dB",20*math.log10(shadowed[0][2]))
    testing.expectf(t,abs(right[0][0]-right[1][0])<0.15*right[1][0],"the lows %v",right)
}

// The echoes of the outer ear add up to nothing at 0 Hz (1 + 0.5 - 1 + 0.5 - 0.25 + 0.25 = 1): the lows are the
// sphere's within 0.5 dB. Above, they change what each band carries, the middle band (0.8 to 8 kHz, where their
// notches fall) differently above and below the ear.
@(test)
the_pinna_changes_the_highs_by_elevation :: proc(t:^testing.T) {
    sphere,_:=head_ears({0,0,-1},343,.Sphere)
    level,_:=head_ears({0,0,-1},343,.Pinna)
    testing.expectf(t,abs(20*math.log10(level[0][0]/sphere[0][0]))<0.5,"lows %v, the sphere's %v",level[0][0],sphere[0][0])
    up,_:=head_ears(math.SQRT_TWO/2*[3]f32{0,1,-1},343,.Pinna)
    down,_:=head_ears(math.SQRT_TWO/2*[3]f32{0,-1,-1},343,.Pinna)
    testing.expectf(t,abs(up[0][1]-down[0][1])>0.05*level[0][1],"up %v, down %v",up,down)
    testing.expectf(t,up[0]==up[1],"in the median plane both ears alike: %v",up)
}

// On headphones an image off to the right of the listener reaches the right ear first and the left ear as much later
// as the sphere says.
@(test)
on_headphones_an_image_reaches_each_ear_at_its_time :: proc(t:^testing.T) {
    m:=test_mixer(t,{output=.Headphones})
    defer mixer_destroy(m)
    testing.expect(t,listener_air_set(m,0,{},343))
    click:=make([]f32,CHUNK_FRAMES,context.temp_allocator)
    click[0]=1
    sound,_:=sound_create(m,click,1,MIXER_RATE)
    desc:=VOICE_DEFAULT
    desc.spatial=true
    desc.position={0,0,-2}
    desc.attenuation={model=.Inverse,min_distance=1,max_distance=100,rolloff=1}
    desc.occlusion,desc.transmission=1,{}
    voice:=voice_play(m,sound,desc)
    testing.expect(t,voice_set_reflections(m,voice,{{position={4,0,-2},reflectance={1,1,1}}}))
    out:=test_render(m,4096)
    first:[2]int={-1,-1}
    for i in 0..<4096 {
        for side in 0..<2 {
            if first[side]<0 && abs(out[i*2+side])>1e-6 {first[side]=i}
        }
    }
    _,lags:=head_ears({0.894427,0,-0.447214},343,.Sphere)
    testing.expectf(t,first[0]-first[1]==int(lags[0]*MIXER_RATE+0.5),"right at %d, left at %d",first[1],first[0])
}

// The torso's echo on the snowman of Algazi et al. 2002 (sec. III): with the head removed the longest delay is that
// of a source on the ray from the middle of the torso B through the ear E, 74.6 degrees up on their physical
// snowman (an 8.75 cm head on a 23 cm torso it touches), there 2 (|EB| - b) / c; from overhead it comes 0.57 ms
// late, the first notch at 1 / (2 dT) = 880 Hz, between the 700 Hz of their HRIR and the 1 kHz of their fig. 6.
// Toward the edge of the torso-shadow cone it comes ever sooner, and within it there is none.
@(test)
the_torso_echoes_a_source_above_its_shadow :: proc(t:^testing.T) {
    a,b,c:=f64(HEAD_RADIUS),0.23,343.0
    ear,torso:=[3]f64{a,0,0},[3]f64{0,-(a+b),0}
    elevation :: proc(degrees:f64) -> [3]f64 {return {math.cos(degrees*math.PI/180),math.sin(degrees*math.PI/180),0}}
    // After the sound itself at the ear, which comes u . e / c before a plane wave through the middle of the head.
    after :: proc(u,ear,torso:[3]f64,b,c:f64) -> (delay:f64,found:bool) {
        _,d,_,f:=torso_echo(u,ear,torso,b,c)
        return d+(u.x*ear.x+u.y*ear.y+u.z*ear.z)/c,f
    }
    eb:=math.sqrt(a*a+(a+b)*(a+b))
    up:=math.atan2(a+b,a)*180/math.PI
    testing.expectf(t,abs(up-74.6)<0.05,"the ray BE: %v degrees",up)
    longest,found:=after(elevation(up),ear,torso,b,c)
    testing.expect(t,found)
    testing.expectf(t,abs(longest-2*(eb-b)/c)<1e-7,"along BE: %v s, 2 (|EB| - b) / c = %v",longest,2*(eb-b)/c)
    for degrees in ([4]f64{0,45,90,150}) {
        delay,_:=after(elevation(degrees),ear,torso,b,c)
        testing.expectf(t,delay<longest,"%v degrees: %v s",degrees,delay)
    }
    overhead,_:=after({0,1,0},ear,torso,b,c)
    testing.expectf(t,1/(2*overhead)>700 && 1/(2*overhead)<1000,"overhead: %v ms, the notch %v Hz",overhead*1e3,1/(2*overhead))
    // Down toward the cone the echo comes sooner and weaker; the ray from E tangent to the torso bounds it.
    edge:=up-180+math.asin(b/eb)*180/math.PI
    previous:=longest
    for degrees in ([3]f64{0,-30,-45}) {
        delay,f:=after(elevation(degrees),ear,torso,b,c)
        testing.expectf(t,f && delay<previous,"%v degrees: %v s",degrees,delay)
        previous=delay
    }
    testing.expectf(t,previous<0.05e-3,"near the cone, %v degrees: %v s",edge,previous)
    _,_,_,shadowed:=torso_echo(elevation(edge-2),ear,torso,b,c)
    testing.expect(t,!shadowed)
    _,_,_,below:=torso_echo({0,-1,0},ear,torso,b,c)
    testing.expect(t,!below)
}

// Torso adds the echo to the pinna: from above, the low band of the near ear changes; from below, in the torso's
// shadow, it hears what Pinna gives.
@(test)
the_torso_changes_what_the_ears_hear_from_above :: proc(t:^testing.T) {
    above:=[3]f32{0.5,0.8,-0.2}
    pinna,_:=head_ears(above,343,.Pinna)
    torso,_:=head_ears(above,343,.Torso)
    testing.expectf(t,abs(torso[1][0]-pinna[1][0])>0.02,"from above: pinna %v, torso %v",pinna[1],torso[1])
    below:=[3]f32{0,-1,0}
    pinna,_=head_ears(below,343,.Pinna)
    torso,_=head_ears(below,343,.Torso)
    testing.expect_value(t,torso,pinna)
}
