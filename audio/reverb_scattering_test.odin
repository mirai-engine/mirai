package mirai_audio

import "core:math"
import "core:testing"

// A box of 6 x 4 x 3 m, the listener 2 m from the wall at -x, 1.5 m from that at -z and 1.2 m over the floor, its
// walls absorbing alpha of every band.
@(private="file")
box_nodes :: proc(alpha:f32) -> (nodes:Room_Nodes) {
    nodes.count=6
    nodes.at={{-2,0,0},{4,0,0},{0,-1.2,0},{0,1.8,0},{0,0,-1.5},{0,0,2.5}}
    for &a in nodes.absorption {a={alpha,alpha,alpha}}
    return
}

@(private="file") BOX_VOLUME :: f64(6*4*3)
@(private="file") BOX_SURFACE :: f64(2*(6*4+6*3+4*3))
@(private="file") SPEED :: f32(343)

// The response of a network of nodes to a click, the energy of each frame over both channels, for seconds.
@(private="file")
scattering_response :: proc(t:^testing.T,nodes:Room_Nodes,seconds:f64) -> []f64 {
    m:=test_mixer(t,{})
    defer mixer_destroy(m)
    s:Scattering
    if !testing.expect(t,scattering_init(m,&s)==.None) {return nil}
    defer delete(s.memory,m.allocator)
    scattering_build(&s,nodes,SPEED)
    frames:=int(seconds*MIXER_RATE)/CHUNK_FRAMES*CHUNK_FRAMES
    energy:=make([]f64,frames,context.temp_allocator)
    input,out:[CHUNK_FRAMES*2]f32
    for at:=0;at<frames;at+=CHUNK_FRAMES {
        input={}
        if at==0 {input[0],input[1]=1,1}
        out={}
        scattering_run(&s,{wet=1},1,raw_data(input[:]),raw_data(out[:]),CHUNK_FRAMES)
        for k in 0..<CHUNK_FRAMES {energy[at+k]=f64(out[k*2])*f64(out[k*2])+f64(out[k*2+1])*f64(out[k*2+1])}
    }
    return energy
}

// The first reflection off each wall reaches the listener when its path of 2 d does, with the 1 / r law of that
// path and the sqrt(1 - alpha) its wall gives back (De Sena et al. 2015, eqs. 11, 14 and 15).
@(test)
the_first_reflections_come_when_and_as_loud_as_their_paths :: proc(t:^testing.T) {
    alpha:=f32(0.2)
    energy:=scattering_response(t,box_nodes(alpha),0.05)
    if energy==nil {return}
    for d in ([?]f32{1.2,1.5,1.8,2}) {
        at:=int(d*2*MIXER_RATE/SPEED+0.5)
        want:=f64(math.sqrt(1-alpha)/(2*d))
        got:=math.sqrt(energy[at])
        testing.expectf(t,abs(got/want-1)<1e-3,"the wall %v m away: %v at frame %d, wants %v",d,got,at,want)
    }
    // Nothing comes back before the nearest wall.
    nearest:=f32(1.2)
    for e,k in energy[:int(nearest*2*MIXER_RATE/SPEED)] {testing.expectf(t,e==0,"frame %d: %v",k,e)}
}

// Its decay is Eyring's with the mean length of its lines for the mean free path, l: T = 6 ln 10 l / (-c ln(1 - alpha)),
// within 8 %, read as T30 from the Schroeder curve of its response. Those of this box average 3.43 m against its 4V/S
// of 2.67 m, so it rings longer than Eyring's, as De Sena et al. find of the network and the image sources alike at
// low absorption, averaged over places in a cube (their V-A, fig. 13).
@(test)
the_network_of_the_walls_rings_as_eyring_says_of_its_lines :: proc(t:^testing.T) {
    nodes:=box_nodes(0)
    line:f64
    for a,j in nodes.at {
        for b,k in nodes.at {if j!=k {line+=f64(math.sqrt((a.x-b.x)*(a.x-b.x)+(a.y-b.y)*(a.y-b.y)+(a.z-b.z)*(a.z-b.z)))/30}}
    }
    for alpha in ([?]f32{0.1,0.3}) {
        energy:=scattering_response(t,box_nodes(alpha),2.5)
        if energy==nil {return}
        curve:=make([]f64,len(energy),context.temp_allocator)
        sum:f64
        for k:=len(energy)-1;k>=0;k-=1 {sum+=energy[k];curve[k]=sum}
        // T30: the line from -5 to -35 dB.
        n,st,sl,stt,stl:f64
        for c,k in curve {
            level:=10*math.log10(c/sum)
            if level>-5 || level<-35 {continue}
            x:=f64(k)/MIXER_RATE
            n+=1;st+=x;sl+=level;stt+=x*x;stl+=x*level
        }
        slope:=(n*stl-st*sl)/(n*stt-st*st)
        got:=-60/slope
        want:=6*math.ln(f64(10))*line/(-f64(SPEED)*math.ln(1-f64(alpha)))
        eyring:=24*math.ln(f64(10))*BOX_VOLUME/(-f64(SPEED)*BOX_SURFACE*math.ln(1-f64(alpha)))
        testing.expectf(t,abs(got/want-1)<0.08 && got>eyring,"alpha %v: T30 %v s, with its lines %v s, Eyring %v s",alpha,got,want,eyring)
    }
}

// With fewer than two walls there is nothing to scatter: the mixer rings the network in its place. A node out of
// reach, or an absorption past 1, is refused.
@(test)
a_room_of_fewer_than_two_walls_is_no_network :: proc(t:^testing.T) {
    m:=test_mixer(t,{reverb_model=.Scattering})
    defer mixer_destroy(m)
    one:=box_nodes(0.2)
    one.count=1
    testing.expect(t,room_nodes_set(m,one))
    far:=box_nodes(0.2)
    far.at[0]={50,0,0}
    testing.expect(t,!room_nodes_set(m,far))
    much:=box_nodes(0.2)
    much.absorption[2]={0,1.5,0}
    testing.expect(t,!room_nodes_set(m,much))
    testing.expect(t,room_nodes_set(m,box_nodes(0.2)))
    out:[CHUNK_FRAMES*2]f32
    mixer_render(m,out[:])
    testing.expect_value(t,m.scattering.count,6)
}
