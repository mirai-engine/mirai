package mirai_audio

import "core:fmt"
import "core:math"
import "core:testing"

// -define:REVERB_CALIBRATE=true prints REVERB_TIMES measured anew.
@(private="file") CALIBRATE :: #config(REVERB_CALIBRATE,false)
@(private="file") RENDER_SECONDS :: 12
@(private="file") BIN :: 0.01 // s

// The 60 dB times at BAND_MIDDLES of the room reverb of a mixer as it rings after a click it is sent: its return,
// past the dry click, through two cascaded band-passes of octaves wide about each middle (Bristow-Johnson's Audio
// EQ Cookbook, 0 dB there; not the IEC 61260 filters ISO 3382-1 asks for), then read as ISO 3382-1 reads a decay,
// T30 else T20, from Schroeder's backward integration over bins of 10 ms.
@(private)
room_ring_times :: proc(t:^testing.T,m:^Mixer,octaves:=f64(1)) -> (times:[BANDS]f32) {
    click:=make([]f32,CHUNK_FRAMES)
    defer delete(click)
    click[0]=0.25
    sound,made:=sound_create(m,click,1,MIXER_RATE)
    testing.expect_value(t,made,Error.None)
    desc:=VOICE_DEFAULT
    desc.reverb=1
    testing.expect(t,voice_play(m,sound,desc)!=0)
    frames:=MIXER_RATE*RENDER_SECONDS
    out:=make([]f32,frames*2)
    defer delete(out)
    mixer_render(m,out)
    mono:=make([]f64,frames)
    defer delete(mono)
    for i in 0..<frames {mono[i]=f64(out[i*2])+f64(out[i*2+1])}
    for i in 0..<int(0.005*MIXER_RATE) {mono[i]=0}
    per:=int(BIN*MIXER_RATE)
    bins:=frames/per
    energy:=make([]f64,bins)
    level:=make([]f64,bins)
    defer {delete(energy);delete(level)}
    for f,k in BAND_MIDDLES {
        w0:=2*math.PI*f64(f)/MIXER_RATE
        alpha:=math.sin(w0)*math.sinh(math.ln(f64(2))/2*octaves*w0/math.sin(w0))
        a0:=1+alpha
        b0,b2,a1,a2:=alpha/a0,-alpha/a0,-2*math.cos(w0)/a0,(1-alpha)/a0
        for &e in energy {e=0}
        z:[2][2]f64
        for x,i in mono {
            y:=x
            for &s in z {
                o:=b0*y+s[0]
                s[0]=-a1*o+s[1]
                s[1]=b2*y-a2*o
                y=o
            }
            if bin:=i/per;bin<bins {energy[bin]+=y*y}
        }
        sum:f64
        for b:=bins-1;b>=0;b-=1 {sum+=energy[b];energy[b]=sum}
        for e,i in energy {level[i]=10*math.log10(e/sum) if e>0 else -400}
        times[k]=line_time(level,-5,-35)
        if times[k]==0 {times[k]=line_time(level,-5,-25)}
    }
    return
}

// The 60 dB time of the least-squares line through the levels of bins of BIN from top down to bottom dB; 0 when
// the curve does not fall as low.
@(private="file")
line_time :: proc(level:[]f64,top,bottom:f64) -> f32 {
    n,st,sl,stt,stl:f64
    reached:=false
    for l,k in level {
        if l>top {continue}
        if l<bottom {reached=true;break}
        t:=(f64(k)+0.5)*BIN
        n+=1;st+=t;sl+=l;stt+=t*t;stl+=t*l
    }
    if !reached || n<3 {return 0}
    slope:=(n*stl-st*sl)/(n*stt-st*st)
    return f32(-60/slope) if slope<0 else 0
}

// The times of the plate at a room_size and damping.
@(private="file")
plate_times :: proc(t:^testing.T,room_size,damping:f32) -> [BANDS]f32 {
    m:=test_mixer(t)
    defer mixer_destroy(m)
    bus,_:=bus_create(m)
    testing.expect(t,reverb_set(m,{room_size=room_size,damping=damping,wet=1,width=1},bus))
    return room_ring_times(t,m)
}

// The plate rings for the times REVERB_TIMES holds of it, within 3 %; with REVERB_CALIBRATE it prints them.
@(test)
the_plate_rings_as_its_calibration_says :: proc(t:^testing.T) {
    sizes,dampings:=REVERB_SIZES,REVERB_DAMPINGS
    table:=REVERB_TIMES
    if CALIBRATE {
        for damping in dampings {
            fmt.printf("    {{")
            for size,r in sizes {
                times:=plate_times(t,size,damping)
                fmt.printf("{{%.4f,%.4f,%.4f}}%s",times[0],times[1],times[2],"," if r<len(sizes)-1 else "")
            }
            fmt.printfln("}},")
        }
        return
    }
    for at in ([?][2]int{{0,0},{len(sizes)-1,0},{len(sizes)/2,len(dampings)/2},{0,len(dampings)-1},{len(sizes)-1,len(dampings)-1}}) {
        times:=plate_times(t,sizes[at[0]],dampings[at[1]])
        want:=table[at[1]][at[0]]
        for k in 0..<BANDS {
            testing.expectf(t,abs(times[k]/want[k]-1)<0.03,"room_size %v damping %v: %v s, the table %v s",sizes[at[0]],dampings[at[1]],times,want)
        }
    }
}

// From the times of a point of the grid, reverb_for_times finds that point again and reverb_times_of its times; a
// room shorter than the plate can ring is its shortest and most damped, a longer one its longest undamped, and
// what is no time is none.
@(test)
times_go_back_to_the_plate_that_rings_them :: proc(t:^testing.T) {
    sizes,dampings,table:=REVERB_SIZES,REVERB_DAMPINGS,REVERB_TIMES
    for d in 0..<len(dampings) {
        for r in 0..<len(sizes) {
            size,damping:=reverb_for_times(table[d][r])
            testing.expectf(t,abs(size-sizes[r])<0.02 && abs(damping-dampings[d])<0.03,"%v, %v: %v, %v",sizes[r],dampings[d],size,damping)
            back:=reverb_times_of(sizes[r],dampings[d])
            for k in 0..<BANDS {testing.expectf(t,abs(back[k]/table[d][r][k]-1)<1e-4,"%v, %v: %v",sizes[r],dampings[d],back)}
        }
    }
    size,damping:=reverb_for_times({0.3,0.3,0.3})
    testing.expect(t,size==0 && damping==1)
    size,damping=reverb_for_times({30,30,30})
    testing.expect(t,size==1 && damping==0)
    size,damping=reverb_for_times({2,1,0.1})
    testing.expectf(t,damping==1 && size>0.45 && size<0.55,"%v, %v",size,damping)
    for bad in ([?][BANDS]f32{{0,1,1},{1,1,0},{-1,1,1},{math.nan_f32(),1,1},{1,1,math.inf_f32(-1)}}) {
        size,damping=reverb_for_times(bad)
        testing.expect(t,size==0 && damping==0)
    }
    // Between the points of the grid, in log time; outside it, its edge.
    middle:=reverb_times_of(0.0625,0)
    testing.expectf(t,abs(middle[0]-math.sqrt(table[0][0][0]*table[0][1][0]))<1e-4,"%v",middle)
    edge:=reverb_times_of(-3,9)
    for k in 0..<BANDS {testing.expectf(t,abs(edge[k]/table[len(dampings)-1][0][k]-1)<1e-5,"%v",edge)}
}
