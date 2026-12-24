package mirai_audio

import "base:runtime"

// Room and bus reverb: two parallel stages summing into a stereo return.
//
//   - Early reflections: stereo input bandwidth low-pass feeding two
//     4-channel feedback delay networks (one per channel, the network of
//     Stautner and Puckette 1982) with embedded all-pass diffusion,
//     per-line absorption (after Jot and Chaigne 1991) and an orthogonal
//     4x4 matrix.
//   - Late reflections: the plate of Dattorro 1997 ("Effect Design, Part 1:
//     Reverberator and Other Filters", JAES 45(9)): mono input bandwidth
//     low-pass and four series all-pass diffusers feeding a figure-eight
//     cross-coupled two-plate tank with quadrature-modulated all-pass delays,
//     damping low-pass filters and a 7-tap decorrelated stereo output matrix.
//
// The mixer holds one room reverb (voices send a share via Voice_Desc.reverb
// and its return plays into a bus) and one reverb per bus (applied in place
// before the bus filters and volume).

Reverb :: struct {
    room_size:f32 `mirai:"min=0,max=1"`, // tail duration and room scale
    damping:f32 `mirai:"min=0,max=1"`,   // high-frequency absorption and input bandwidth rolloff
    wet:f32 `mirai:"min=0"`,             // gain of what it returns; 0 turns it off
    width:f32 `mirai:"min=0,max=1"`,     // stereo spread from mono to wide stereo
}

// Delay lengths are specified in frames at 48 kHz and scaled in reverb_init.
@(private) REVERB_REF_RATE :: f64(48000)

// Early reflections: mutually prime delay lengths (~11.3 to 47.9 ms at 48 kHz).
@(private) REVERB_ER_DELAYS :: [2][4]int{
    {541,863,1381,2113},
    {613,977,1523,2297},
}
@(private) REVERB_ER_APF_G :: [4]f32{0.10,0.20,0.30,0.40}
@(private) REVERB_ER_DAMP_OFFSET :: [2][4]f32{
    { 0.10,-0.12, 0.08,-0.07},
    { 0.17,-0.07, 0.05,-0.11},
}
@(private) REVERB_ER_INPUT_SCALE :: f32(0.25)
@(private) REVERB_ER_GAIN :: f32(0.25)

// Late reflections input diffuser: four prime all-pass stages (~3.6 to 12.8 ms at 48 kHz).
@(private) REVERB_IN_APF_DELAYS :: [4]int{229,173,613,449}
@(private) REVERB_IN_APF_G :: [4]f32{0.75,0.75,0.625,0.625}

@(private)
Reverb_Plate_Spec :: struct {
    mod_base,mod_excursion:int,
    d1_len:int,
    d1_taps:[3]int,
    apf_len:int,
    apf_taps:[2]int,
    d2_len:int,
    d2_taps:[2]int,
}

@(private)
REVERB_PLATE_SPECS :: [2]Reverb_Plate_Spec{
    {
        mod_base=1464,mod_excursion=26,
        d1_len=6801,d1_taps={569,1919,5850},
        apf_len=4284,apf_taps={302,1981},
        d2_len=5058,d2_taps={1719,4311},
    },
    {
        mod_base=1084,mod_excursion=26,
        d1_len=7182,d1_taps={429,3405,4797},
        apf_len=2903,apf_taps={540,3085},
        d2_len=6000,d2_taps={195,3219},
    },
}

@(private) REVERB_LFO_HZ :: f32(0.9)           // Hz: slow tank modulation to break up standing modes
@(private) REVERB_LATE_GAIN :: f32(0.12)       // scales the 7-tap tank sum to balanced wet return
@(private) REVERB_SILENCE_FLOOR :: f32(1e-7)   // -140 dB linear peak below which tail is silent
@(private) REVERB_SILENCE_HOLD_S :: f64(0.8)   // s: exceeds one full tank round-trip (~0.73 s)

@(private)
Reverb_Delay :: struct {
    buffer:[]f32,
    at:int,
}

@(private)
Reverb_Fdn :: struct {
    lines:[4]Reverb_Delay,
    lpf_z:[4]f32, // one-pole absorption filter state per line
    fmo:[4]f32,   // feedback matrix output from the previous sample
}

@(private)
Reverb_Plate :: struct {
    mod_apf:Reverb_Delay,
    mod_base:f32,
    mod_excursion:f32,
    delay1:Reverb_Delay,
    d1_taps:[3]int,
    lpf_z:f32,
    decay_apf:Reverb_Delay,
    apf_delay:int,
    apf_taps:[2]int,
    delay2:Reverb_Delay,
    d2_taps:[2]int,
}

@(private)
Reverb_Unit :: struct {
    params:Reverb,
    now:Reverb,             // smoothed parameters reached at the end of the last chunk
    silent:bool,            // all delay lines and filter states hold zeros
    quiet_frames:int,       // consecutive frames with input and raw output below REVERB_SILENCE_FLOOR
    silent_hold_frames:int, // quiet frames required before flushing buffers to zero
    lfo_phase:f32,          // turns in [0, 1)
    lfo_inc:f32,            // turns per sample
    er_in_lpf:[2]f32,
    er_fdn:[2]Reverb_Fdn,
    in_lpf:f32,
    in_apf:[4]Reverb_Delay,
    plates:[2]Reverb_Plate,
    memory:[]f32,
}

@(private)
Reverb_Shadow :: struct {params:Reverb,bus:Bus}

@(private)
reverb_init :: proc(m:^Mixer,u:^Reverb_Unit) -> Error {
    scale:=f64(m.sample_rate)/REVERB_REF_RATE
    scaled :: proc(frames:int,scale:f64) -> int {return max(int(f64(frames)*scale+0.5),1)}

    // Compute exact delay buffer sizes for a single contiguous allocation.
    er_lens:[2][4]int
    in_lens:[4]int
    mod_base,mod_exc,mod_buf:[2]int
    d1_len,apf_delay,apf_buf,d2_len:[2]int
    d1_taps:[2][3]int
    apf_taps,d2_taps:[2][2]int

    total:=0
    for side_delays,side in REVERB_ER_DELAYS {
        for frames,j in side_delays {
            n:=scaled(frames,scale)
            er_lens[side][j]=n
            total+=n
        }
    }
    for frames,j in REVERB_IN_APF_DELAYS {
        n:=scaled(frames,scale)
        in_lens[j]=n
        total+=n
    }
    for spec,side in REVERB_PLATE_SPECS {
        mb:=max(scaled(spec.mod_base,scale),2)
        me:=clamp(scaled(spec.mod_excursion,scale),0,mb-1)
        mod_base[side],mod_exc[side]=mb,me
        mod_buf[side]=mb+me+4
        total+=mod_buf[side]

        d1:=max(scaled(spec.d1_len,scale),4)
        d1_len[side]=d1
        for t,i in spec.d1_taps {d1_taps[side][i]=clamp(scaled(t,scale),1,d1-1)}
        total+=d1

        ad:=max(scaled(spec.apf_len,scale),1)
        apf_delay[side]=ad
        max_tap:=ad
        for t,i in spec.apf_taps {
            tv:=max(scaled(t,scale),1)
            apf_taps[side][i]=tv
            max_tap=max(max_tap,tv)
        }
        // Buffer exceeds the furthest tap/feedback offset by 1 so reads never alias the write head.
        apf_buf[side]=max_tap+1
        total+=apf_buf[side]

        d2:=max(scaled(spec.d2_len,scale),3)
        d2_len[side]=d2
        for t,i in spec.d2_taps {d2_taps[side][i]=clamp(scaled(t,scale),1,d2-1)}
        total+=d2
    }

    failed:runtime.Allocator_Error
    if u.memory,failed=make([]f32,total,m.allocator);failed!=nil {return .Out_Of_Memory}

    at:=0
    take :: proc(memory:[]f32,at:^int,count:int) -> []f32 {
        s:=memory[at^:][:count]
        at^+=count
        return s
    }
    for side in 0..<2 {
        for j in 0..<4 {u.er_fdn[side].lines[j].buffer=take(u.memory,&at,er_lens[side][j])}
    }
    for j in 0..<4 {u.in_apf[j].buffer=take(u.memory,&at,in_lens[j])}
    for side in 0..<2 {
        p:=&u.plates[side]
        p.mod_apf.buffer=take(u.memory,&at,mod_buf[side])
        p.mod_base=f32(mod_base[side])
        p.mod_excursion=f32(mod_exc[side])
        p.delay1.buffer=take(u.memory,&at,d1_len[side])
        p.d1_taps=d1_taps[side]
        p.decay_apf.buffer=take(u.memory,&at,apf_buf[side])
        p.apf_delay=apf_delay[side]
        p.apf_taps=apf_taps[side]
        p.delay2.buffer=take(u.memory,&at,d2_len[side])
        p.d2_taps=d2_taps[side]
    }

    u.lfo_inc=REVERB_LFO_HZ/f32(max(m.sample_rate,1))
    u.silent_hold_frames=max(int(REVERB_SILENCE_HOLD_S*f64(max(m.sample_rate,1))+0.5),1)
    u.silent=true
    return .None
}

@(private)
reverb_clamp :: proc "contextless" (r:Reverb) -> Reverb {
    unit :: proc "contextless" (x:f32) -> f32 {
        if !finite(x) {return 1 if x>0 else 0}
        return clamp(x,0,1)
    }
    wet:=max(r.wet,0) if finite(r.wet) else 0
    return {unit(r.room_size),unit(r.damping),wet,unit(r.width)}
}

// The room reverb of the mixer and the bus its return plays in. A wet of 0
// turns it off; its tail fades over a chunk.
reverb_set :: proc(m:^Mixer,reverb:Reverb,bus:Bus=BUS_MASTER) -> bool {
    if !bus_valid(m,bus) {return false}
    r:=reverb_clamp(reverb)
    if !command_push(m,{kind=.Reverb,index=u32(bus),vectors={0={r.room_size,r.damping,r.wet}},value=r.width}) {return false}
    m.reverb_shadow={r,bus}
    return true
}
reverb_get :: proc(m:^Mixer) -> (reverb:Reverb,bus:Bus) {return m.reverb_shadow.params,m.reverb_shadow.bus}

// The reverb of a bus, on all it plays; what it returns adds to what the bus
// plays dry. A wet of 0 turns it off.
bus_set_reverb :: proc(m:^Mixer,bus:Bus,reverb:Reverb) -> bool {
    if !bus_valid(m,bus) {return false}
    r:=reverb_clamp(reverb)
    if !command_push(m,{kind=.Bus_Reverb,index=u32(bus),vectors={0={r.room_size,r.damping,r.wet}},value=r.width}) {return false}
    m.bus_shadows[bus].reverb=r
    return true
}
bus_reverb :: proc(m:^Mixer,bus:Bus) -> Reverb {return m.bus_shadows[bus].reverb if bus_valid(m,bus) else {}}

@(private)
reverb_command :: proc "contextless" (command:^Command) -> Reverb {
    return {command.vectors[0][0],command.vectors[0][1],command.vectors[0][2],command.value}
}

@(private)
reverb_wrap :: #force_inline proc "contextless" (index,length:int) -> int {
    return index+length if index<0 else index
}

// Smooth sine approximation for phase in [0, 1) turns (max error < 0.001, zero drift).
@(private)
reverb_lfo :: #force_inline proc "contextless" (phase:f32) -> f32 {
    u:=1-phase*2
    y:=4*u*(1-abs(u))
    return y*(0.225*abs(y)+0.775)
}

@(private)
reverb_clear :: proc "contextless" (u:^Reverb_Unit) {
    for &sample in u.memory {sample=0}
    u.er_in_lpf={}
    for &fdn in u.er_fdn {
        fdn.lpf_z={}
        fdn.fmo={}
        for &line in fdn.lines {line.at=0}
    }
    u.in_lpf=0
    for &apf in u.in_apf {apf.at=0}
    for &plate in u.plates {
        plate.mod_apf.at=0
        plate.delay1.at=0
        plate.lpf_z=0
        plate.decay_apf.at=0
        plate.delay2.at=0
    }
    u.lfo_phase=0
    u.quiet_frames=0
    u.silent=true
}

// Adds to out what a reverb makes of n stereo frames of input; out may be input.
@(private)
reverb_run :: proc "contextless" (u:^Reverb_Unit,input,out:[^]f32,n:int) {
    if n<=0 || len(u.memory)==0 {return}
    target:=reverb_clamp(u.params)
    if target.wet<=0 && u.now.wet<=0 {
        if !u.silent {reverb_clear(u)}
        u.now=target
        return
    }

    start:=0
    if u.silent {
        found:=-1
        #no_bounds_check for k in 0..<n {
            l,r:=input[k*2],input[k*2+1]
            if (finite(l) && abs(l)>REVERB_SILENCE_FLOOR) || (finite(r) && abs(r)>REVERB_SILENCE_FLOOR) {
                found=k
                break
            }
        }
        if found<0 {
            u.now=target
            return
        }
        start=found
        // Waking from silence: snap tone, room and stereo spread immediately so
        // the initial attack does not sweep from zero.
        u.now.room_size=target.room_size
        u.now.damping=target.damping
        u.now.width=target.width
        u.silent=false
        u.quiet_frames=0
    }

    inv_n:=1/f32(n)
    rs0,drs:=u.now.room_size,(target.room_size-u.now.room_size)*inv_n
    dp0,ddp:=u.now.damping,(target.damping-u.now.damping)*inv_n
    wt0,dwt:=u.now.wet,(target.wet-u.now.wet)*inv_n
    wd0,dwd:=u.now.width,(target.width-u.now.width)*inv_n
    lfo_phase,lfo_inc:=u.lfo_phase,u.lfo_inc
    quiet,hold:=u.quiet_frames,u.silent_hold_frames
    er_apf_g:=REVERB_ER_APF_G
    er_damp_off:=REVERB_ER_DAMP_OFFSET
    in_apf_g:=REVERB_IN_APF_G

    #no_bounds_check for k:=start;k<n;k+=1 {
        in_l,in_r:=input[k*2],input[k*2+1]
        if !finite(in_l) {in_l=0}
        if !finite(in_r) {in_r=0}

        fk:=f32(k)
        room_size:=rs0+drs*fk
        damping:=dp0+ddp*fk
        wet:=wt0+dwt*fk
        width:=wd0+dwd*fk

        in_bw_b1:=0.05+0.70*damping
        in_bw_a0:=1-in_bw_b1
        er_fb:=0.18+0.30*room_size
        er_damp_base:=0.12+0.73*damping
        late_decay:=0.18+0.68*room_size
        late_damp_b1:=0.05+0.77*damping
        late_damp_a0:=1-late_damp_b1
        density:=0.55+0.20*room_size
        mod_apf_g:=-density
        decay_apf_g:=density-0.15

        // Early reflections: stereo 4-channel FDN with embedded APF and absorption.
        er_in:=[2]f32{in_l,in_r}
        er_out:[2]f32
        for side in 0..<2 {
            x:=er_in[side]*in_bw_a0+u.er_in_lpf[side]*in_bw_b1
            u.er_in_lpf[side]=x
            scaled:=x*REVERB_ER_INPUT_SCALE
            fdn:=&u.er_fdn[side]
            sum:=f32(0)
            for j in 0..<4 {
                line:=&fdn.lines[j]
                d:=line.buffer[line.at]
                g:=er_apf_g[j]
                w:=(scaled+fdn.fmo[j])+g*d
                line.buffer[line.at]=w
                line.at+=1
                if line.at==len(line.buffer) {line.at=0}
                apf_out:=d-g*w
                b1:=clamp(er_damp_base+er_damp_off[side][j],0,0.92)
                z:=apf_out*(1-b1)+fdn.lpf_z[j]*b1
                fdn.lpf_z[j]=z
                sum+=z
            }
            // Orthogonal 4x4 feedback matrix (singular values sqrt(2); er_fb <= 0.48 keeps radius <= 0.68).
            z0,z1,z2,z3:=fdn.lpf_z[0],fdn.lpf_z[1],fdn.lpf_z[2],fdn.lpf_z[3]
            fdn.fmo[0]=er_fb*(-z1+z2)
            fdn.fmo[1]=er_fb*( z0+z3)
            fdn.fmo[2]=er_fb*( z0-z3)
            fdn.fmo[3]=er_fb*(-z1-z2)
            er_out[side]=sum*REVERB_ER_GAIN
        }

        // Late reflections input bandwidth low-pass and 4-stage series diffuser.
        mono:=(in_l+in_r)*0.5
        diff:=mono*in_bw_a0+u.in_lpf*in_bw_b1
        u.in_lpf=diff
        for j in 0..<4 {
            apf:=&u.in_apf[j]
            d:=apf.buffer[apf.at]
            g:=in_apf_g[j]
            w:=diff+g*d
            apf.buffer[apf.at]=w
            apf.at+=1
            if apf.at==len(apf.buffer) {apf.at=0}
            diff=d-g*w
        }

        // Cross-coupled feedback read before either plate advances.
        p0:=&u.plates[0]
        p1:=&u.plates[1]
        fb_from_1:=p1.delay2.buffer[p1.delay2.at]
        fb_from_0:=p0.delay2.buffer[p0.delay2.at]
        tank_in:=[2]f32{diff+late_decay*fb_from_1,diff+late_decay*fb_from_0}

        q_phase:=lfo_phase+0.25
        if q_phase>=1 {q_phase-=1}
        lfo:=[2]f32{reverb_lfo(lfo_phase),reverb_lfo(q_phase)}
        lfo_phase+=lfo_inc
        if lfo_phase>=1 {lfo_phase-=1}

        taps:[2][7]f32
        for side in 0..<2 {
            p:=&u.plates[side]

            // Modulated all-pass with linear-interpolated fractional delay.
            mod_buf:=p.mod_apf.buffer
            mod_len:=len(mod_buf)
            mod_delay:=p.mod_base+p.mod_excursion*lfo[side]
            d_int:=int(mod_delay)
            frac:=mod_delay-f32(d_int)
            i0:=p.mod_apf.at-d_int
            if i0<0 {i0+=mod_len}
            i1:=i0-1
            if i1<0 {i1+=mod_len}
            mod_d:=mod_buf[i0]+frac*(mod_buf[i1]-mod_buf[i0])
            mod_w:=tank_in[side]+mod_apf_g*mod_d
            mod_buf[p.mod_apf.at]=mod_w
            p.mod_apf.at+=1
            if p.mod_apf.at==mod_len {p.mod_apf.at=0}
            mod_y:=mod_d-mod_apf_g*mod_w

            // Delay 1 with three output taps.
            d1_buf:=p.delay1.buffer
            d1_len:=len(d1_buf)
            d1_at:=p.delay1.at
            taps[side][0]=d1_buf[reverb_wrap(d1_at-p.d1_taps[0],d1_len)]
            taps[side][1]=d1_buf[reverb_wrap(d1_at-p.d1_taps[1],d1_len)]
            taps[side][2]=d1_buf[reverb_wrap(d1_at-p.d1_taps[2],d1_len)]
            d1_out:=d1_buf[d1_at]
            d1_buf[d1_at]=mod_y
            d1_at+=1
            if d1_at==d1_len {d1_at=0}
            p.delay1.at=d1_at

            // Tank damping low-pass and half-loop decay.
            p.lpf_z=d1_out*late_damp_a0+p.lpf_z*late_damp_b1
            damped:=p.lpf_z*late_decay

            // Decay all-pass with two internal taps on its delay buffer.
            apf_buf:=p.decay_apf.buffer
            apf_len:=len(apf_buf)
            apf_at:=p.decay_apf.at
            taps[side][3]=apf_buf[reverb_wrap(apf_at-p.apf_taps[0],apf_len)]
            taps[side][4]=apf_buf[reverb_wrap(apf_at-p.apf_taps[1],apf_len)]
            apf_d:=apf_buf[reverb_wrap(apf_at-p.apf_delay,apf_len)]
            apf_w:=damped+decay_apf_g*apf_d
            apf_buf[apf_at]=apf_w
            apf_at+=1
            if apf_at==apf_len {apf_at=0}
            p.decay_apf.at=apf_at
            apf_y:=apf_d-decay_apf_g*apf_w

            // Delay 2 with two output taps; its end feeds the opposite plate next sample.
            d2_buf:=p.delay2.buffer
            d2_len:=len(d2_buf)
            d2_at:=p.delay2.at
            taps[side][5]=d2_buf[reverb_wrap(d2_at-p.d2_taps[0],d2_len)]
            taps[side][6]=d2_buf[reverb_wrap(d2_at-p.d2_taps[1],d2_len)]
            d2_buf[d2_at]=apf_y
            d2_at+=1
            if d2_at==d2_len {d2_at=0}
            p.delay2.at=d2_at
        }

        late_l:=(taps[1][0]+taps[1][2]-taps[1][4]+taps[1][6]-taps[0][1]-taps[0][3]-taps[0][5])*REVERB_LATE_GAIN
        late_r:=(taps[0][0]+taps[0][2]-taps[0][4]+taps[0][6]-taps[1][1]-taps[1][3]-taps[1][5])*REVERB_LATE_GAIN

        raw_l:=er_out[0]+late_l
        raw_r:=er_out[1]+late_r

        same,other:=wet*(width*0.5+0.5),wet*((1-width)*0.5)
        out[k*2]+=raw_l*same+raw_r*other
        out[k*2+1]+=raw_r*same+raw_l*other

        peak:=max(max(abs(in_l),abs(in_r)),max(abs(raw_l),abs(raw_r)))
        if peak>REVERB_SILENCE_FLOOR {
            quiet=0
        } else {
            quiet+=1
            if quiet>=hold {
                reverb_clear(u)
                lfo_phase=0
                quiet=0
                next_active:=-1
                for j in k+1..<n {
                    rl,rr:=input[j*2],input[j*2+1]
                    if (finite(rl) && abs(rl)>REVERB_SILENCE_FLOOR) || (finite(rr) && abs(rr)>REVERB_SILENCE_FLOOR) {
                        next_active=j
                        break
                    }
                }
                if next_active<0 {
                    u.now=target
                    return
                }
                u.silent=false
                k=next_active-1
            }
        }
    }

    u.lfo_phase=lfo_phase
    u.quiet_frames=quiet
    u.now=target
    if target.wet<=0 {reverb_clear(u)}
}
