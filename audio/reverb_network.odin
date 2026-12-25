package mirai_audio

import "core:math"

// The room reverb as a feedback delay network (Gerzon 1971; Stautner and Puckette 1982; as Smith, Physical Audio
// Signal Processing, 3.7.1, credits and describes it).
//
// - NETWORK_LINES delay lines of prime lengths, so mutually prime (Schroeder; PASP, "Choice of Delay Lengths"),
//   spread geometrically from NETWORK_SHORTEST to NETWORK_LONGEST seconds.
// - Their outputs are mixed back into their inputs by a Hadamard matrix ("Hadamard Matrix"), the input reaching
//   each line and the two outputs taking from each with signs of rows of it.
// - Each line is followed by a filter that takes, every pass, G^M = 10^(-3 M / (fs T60)) of each band at its middle,
//   in proportion to its delay as Jot and Chaigne 1991 (AES preprint 3030) do ("Multiband Delay-Filter Design"): the EQ of a voice at Deep (eq_filters), whose gains meet the middles of the
//   bands, as a reverberation time asks (Schlecht and Habets 2017), and no more than unity at any frequency, which
//   would make it ring on (network_filter).
//
// It rings for the times of each band from NETWORK_TIME_MIN up; for times longer than NETWORK_DENSE its modes are
// sparser than Schroeder and Logan ask (PASP, "Mode Density Requirement": the sum of the lengths at least 0.15 T60
// fs). No tonal correction: the energy of each band grows nearly with its time (about -6 % at 1 s, NETWORK_ENERGY),
// as that of a room does with its Sabine time, 1 / A.
Reverb_Model :: enum u8 {
    Plate,   // reverb.odin: early reflections and a plate after Dattorro, 0.86 to 8.9 s at 400 Hz (REVERB_TIMES)
    Network, // this: any time of each band from 0.1 s, +32 % over the cost of the plate by the benchmark
    Scattering, // reverb_scattering.odin: the walls of the measured room as a scattering delay network; the network where none are
}

// The filter of each line (network_filter), Two_Stage by default: against the times asked between the middles of
// the bands and past them, it rings within 2.9 % on average and 28 % at worst where the EQ alone rings within 12 % and
// 42 % (reverb_network_test.odin), for one first-order filter more a line.
// - Equalizer: the EQ of a voice at Deep, its gains G^M at the middle of each band.
// - Two_Stage: the attenuation filter of Välimäki, Prawda and Schlecht 2024 (IEEE SPL 31:391): a first-order low
//   shelf (eq. 6) that meets the target at 0 Hz and at half the rate (eq. 5), there the times of the low and the high
//   band as the nearest (their IV-B), crossing over between the two bands whose times differ most (their III, where
//   the change is biggest), then the EQ for what remains at each
//   middle (eq. 7). The shelf gives the EQ the shape of the decay to finish, and the ends of the range their own
//   gains, which the shelves of the EQ only near.
Network_Filter :: enum u8 {Two_Stage,Equalizer}

NETWORK_LINES :: 16
NETWORK_SHORTEST :: 0.008 // s
NETWORK_LONGEST :: 0.040  // s
// The shortest time of a band: the longest line takes EQ_GAIN_MIN (about 24 dB) a pass of it.
NETWORK_TIME_MIN :: f32(60*NETWORK_LONGEST/24)
NETWORK_TIME_MAX :: f32(30)
// The longest time its lines hold the mode density of Schroeder and Logan for: their sum, 15556 frames, over 0.15 fs.
NETWORK_DENSE :: f32(2.16)
// Its return against the plate's: the tails of both at about a second (room_size 0.125, undamped) carry the same
// energy, 6.6 dB less than with none (reverb_network_test.odin).
@(private) NETWORK_GAIN :: f32(0.469)

#assert(int(NETWORK_SHORTEST*MIXER_RATE)>CHUNK_FRAMES) // a chunk reads nothing it writes

@(private)
Network :: struct {
    lengths:[NETWORK_LINES]int,
    rings:[NETWORK_LINES][]f32, // each a power of two of frames, past its length by a chunk
    at:int,                     // frames written
    filters:[NETWORK_LINES][EQ_STAGES]Biquad,
    counts:[NETWORK_LINES]u8,
    states:[NETWORK_LINES][EQ_STAGES]Biquad_State,
    shelves:[NETWORK_LINES]Biquad,            // of Two_Stage, before the EQ; unity otherwise
    shelf_states:[NETWORK_LINES]Biquad_State,
    made:[BANDS]f32,            // the times its filters are of
    form,made_form:Network_Filter, // its filters are to be of form, and are of made_form
    wet,width:f32,              // reached at the end of the last chunk
    quiet:int,                  // frames in a row nothing above REVERB_SILENCE_FLOOR came in or went round
    silent:bool,                // its lines and filters hold zeros
    scratch:[NETWORK_LINES][CHUNK_FRAMES]f32,
    memory:[]f32,
}

// The prime lengths of the lines in frames: geometric from NETWORK_SHORTEST to NETWORK_LONGEST, each the first
// prime from its place up, every one past the last.
network_lengths :: proc "contextless" () -> (lengths:[NETWORK_LINES]int) {
    shortest,longest:=f64(NETWORK_SHORTEST)*MIXER_RATE,f64(NETWORK_LONGEST)*MIXER_RATE
    last:=0
    for &l,i in lengths {
        target:=int(math.round(shortest*math.pow(longest/shortest,f64(i)/f64(NETWORK_LINES-1))))
        l=max(target,last+1)
        for !prime(l) {l+=1}
        last=l
    }
    return
}

@(private)
prime :: proc "contextless" (n:int) -> bool {
    if n<2 {return false}
    for d:=2;d*d<=n;d+=1 {
        if n%d==0 {return false}
    }
    return true
}

@(private)
network_init :: proc(m:^Mixer,net:^Network) -> Error {
    net.lengths=network_lengths()
    total:=0
    sizes:[NETWORK_LINES]int
    for l,i in net.lengths {
        size:=1
        for size<l+CHUNK_FRAMES {size*=2}
        sizes[i]=size
        total+=size
    }
    memory,failed:=make([]f32,total,m.allocator)
    if failed!=nil {return .Out_Of_Memory}
    net.memory=memory
    at:=0
    for size,i in sizes {
        net.rings[i]=memory[at:][:size]
        at+=size
    }
    net.silent=true
    return .None
}

@(private)
network_clear :: proc "contextless" (net:^Network) {
    for &x in net.memory {x=0}
    net.states={}
    net.shelf_states={}
    net.quiet=0
    net.silent=true
}

// The filters of each line for times, in its form, at most unity at every frequency.
@(private)
network_filter :: proc "contextless" (net:^Network,times:[BANDS]f32) {
    middles:=BAND_MIDDLES
    for length,i in net.lengths {
        gains:[BANDS]f32
        for &g,b in gains {
            t:=clamp(times[b],NETWORK_TIME_MIN,NETWORK_TIME_MAX) if times[b]==times[b] else NETWORK_TIME_MIN
            g=f32(math.pow(10,-3*f64(length)/(f64(MIXER_RATE)*f64(t))))
        }
        shelf:=Biquad{b0=1}
        if net.form==.Two_Stage {
            // Crossing over where the decay changes most, as the paper places it: between the low and the middle
            // band, or the middle and the high.
            low:=abs(math.ln(gains[1]/gains[0]))>abs(math.ln(gains[2]/gains[1]))
            crossover:=math.sqrt(middles[0]*middles[1]) if low else math.sqrt(middles[1]*middles[2])
            shelf=two_stage_shelf(gains[0],gains[2],crossover,MIXER_RATE)
            for &g,b in gains {g/=f32(cascade_gain_at({shelf},2*math.PI*f64(middles[b])/MIXER_RATE))}
        }
        filters,count:=eq_filters(gains,MIXER_RATE,.Deep)
        all:[EQ_STAGES+1]Biquad
        all[0]=shelf
        copy(all[1:],filters[:count])
        if peak:=cascade_peak(all[:count+1]);peak>NETWORK_PEAK {
            s:=NETWORK_PEAK/peak
            filters[0].b0*=s;filters[0].b1*=s;filters[0].b2*=s
        }
        net.filters[i],net.counts[i],net.shelves[i]=filters,u8(count),shelf
    }
    net.made,net.made_form=times,net.form
}

// The low shelf of the first stage (Välimäki et al. 2024, eq. 6): low at 0 Hz and high at half the rate, crossing
// over at Hz, G = low / high, u = tan(w_c / 2):
// H = high (G u + sqrt G + (G u - sqrt G) z^-1) / (u + sqrt G + (u - sqrt G) z^-1).
two_stage_shelf :: proc "contextless" (low,high,crossover:f32,rate:int) -> Biquad {
    if !(low>0) || !(high>0) {return {b0=1}}
    G:=f64(low)/f64(high)
    root:=math.sqrt(G)
    u:=math.tan(math.PI*f64(crossover)/f64(rate))
    a0:=u+root
    h:=f64(high)
    return {b0=f32(h*(G*u+root)/a0),b1=f32(h*(G*u-root)/a0),a1=f32((u-root)/a0)}
}

// The most a filter of a line may pass at any frequency: a hair under unity, so the network always dies down.
@(private) NETWORK_PEAK :: f32(0.9999)

// The greatest gain of a cascade over the band: at 0 Hz, at half the rate and at 48 frequencies between, evenly in log.
@(private)
cascade_peak :: proc "contextless" (filters:[]Biquad) -> (peak:f32) {
    for k in 0..=49 {
        w:f64
        switch k {
        case 0:w=0
        case 49:w=math.PI
        case:w=2*math.PI*20*math.pow(f64(20000)/20,f64(k-1)/47)/f64(MIXER_RATE)
        }
        peak=max(peak,f32(cascade_gain_at(filters,w)))
    }
    return
}

// Adds to out what the network makes of n stereo frames of input, ringing for times at BAND_MIDDLES, its wet and
// width those of params; out may be input.
@(private)
network_run :: proc "contextless" (net:^Network,params:Reverb,times:[BANDS]f32,input,out:[^]f32,n:int) #no_bounds_check {
    if n<=0 || n>CHUNK_FRAMES || len(net.memory)==0 {return}
    wet,width:=max(params.wet,0) if params.wet==params.wet else 0,clamp(params.width,0,1) if params.width==params.width else 0
    if !(wet>0) && !(net.wet>0) {
        if !net.silent {network_clear(net)}
        net.wet,net.width=wet,width
        return
    }
    if net.silent {
        found:=false
        for k in 0..<n {
            if abs(input[k*2])>REVERB_SILENCE_FLOOR || abs(input[k*2+1])>REVERB_SILENCE_FLOOR {found=true;break}
        }
        if !found {
            net.wet,net.width=wet,width
            return
        }
        net.silent=false
        net.width=width
    }
    if times!=net.made || net.form!=net.made_form {network_filter(net,times)}
    // Each line's output over the chunk, through its filter: all written before the chunk.
    for length,i in net.lengths {
        ring:=net.rings[i]
        mask:=len(ring)-1
        for k in 0..<n {net.scratch[i][k]=ring[(net.at+k-length)&mask]}
        if net.made_form==.Two_Stage {
            for k in 0..<n {net.scratch[i][k]=biquad_tick(net.shelves[i],&net.shelf_states[i],net.scratch[i][k])}
        }
        eq_run(&net.filters[i],&net.states[i],net.scratch[i][:n],int(net.counts[i]))
    }
    taps:=NETWORK_TAPS
    loudest:f32
    w0,dw:=net.wet,(wet-net.wet)/f32(n)
    d0,dd:=net.width,(width-net.width)/f32(n)
    for k in 0..<n {
        x:=0.5*(input[k*2]+input[k*2+1])
        if !(abs(x)<=max(f32)) {x=0}
        s:[NETWORK_LINES]f32
        for i in 0..<NETWORK_LINES {s[i]=net.scratch[i][k]}
        left,right:f32
        for i in 0..<NETWORK_LINES {
            left+=s[i] if taps[0][i]>0 else -s[i]
            right+=s[i] if taps[1][i]>0 else -s[i]
        }
        hadamard(&s)
        for i in 0..<NETWORK_LINES {
            v:=s[i]+(x if taps[2][i]>0 else -x)*0.25
            net.rings[i][(net.at+k)&(len(net.rings[i])-1)]=v
            loudest=max(loudest,abs(v))
        }
        g:=(w0+dw*f32(k))*NETWORK_GAIN*0.25
        spread:=d0+dd*f32(k)
        mid,side:=0.5*(left+right),0.5*(left-right)*spread
        out[k*2]+=(mid+side)*g
        out[k*2+1]+=(mid-side)*g
    }
    net.at+=n
    net.wet,net.width=wet,width
    // Silent once nothing has come in or gone round for as long as the longest line holds.
    if loudest>REVERB_SILENCE_FLOOR {net.quiet=0} else {net.quiet+=n}
    if net.quiet>net.lengths[NETWORK_LINES-1]+CHUNK_FRAMES {network_clear(net)}
}

// The signs of rows of the Hadamard matrix of 16: the left output, the right one and the input. Rows of it are
// orthogonal, so the two outputs are nearly uncorrelated (exactly so for uncorrelated lines of equal power).
@(private)
NETWORK_TAPS :: [3][NETWORK_LINES]i8{
    {1,-1,1,-1,1,-1,1,-1,1,-1,1,-1,1,-1,1,-1},
    {1,1,-1,-1,1,1,-1,-1,1,1,-1,-1,1,1,-1,-1},
    {1,1,1,1,-1,-1,-1,-1,-1,-1,-1,-1,1,1,1,1},
}

// s times the orthonormal Hadamard matrix of 16, H_2 = [[1,1],[1,-1]] / sqrt(2) embedded in itself by Sylvester's
// construction (PASP, "Hadamard Matrix"), applied as the fast Walsh-Hadamard transform: four stages of sums and
// differences, then a quarter.
@(private)
hadamard :: #force_inline proc "contextless" (s:^[NETWORK_LINES]f32) {
    // A stage of butterflies a line, unrolled: 4 times as fast as a loop that tests each element.
    #assert(NETWORK_LINES==16)
    v:=s^
    #unroll for i in 0..<8 {a,b:=v[2*i],v[2*i+1];v[2*i],v[2*i+1]=a+b,a-b}
    #unroll for i in 0..<4 {#unroll for j in 0..<2 {a,b:=v[4*i+j],v[4*i+j+2];v[4*i+j],v[4*i+j+2]=a+b,a-b}}
    #unroll for i in 0..<2 {#unroll for j in 0..<4 {a,b:=v[8*i+j],v[8*i+j+4];v[8*i+j],v[8*i+j+4]=a+b,a-b}}
    #unroll for j in 0..<8 {a,b:=v[j],v[j+8];v[j],v[j+8]=a+b,a-b}
    #unroll for i in 0..<16 {v[i]*=0.25}
    s^=v
}

// What the room reverb is (Reverb_Model). False for a model that is none of them or a full queue.
mixer_set_reverb_model :: proc(m:^Mixer,model:Reverb_Model) -> bool {
    if model>max(Reverb_Model) {return false}
    if model==m.reverb_model {return true}
    if !command_push(m,{kind=.Reverb_Model,index=u32(model)}) {return false}
    m.reverb_model=model
    return true
}

mixer_reverb_model :: proc(m:^Mixer) -> Reverb_Model {return m.reverb_model}

// What filters the lines of the network (Network_Filter). False for one that is none of them or a full queue.
mixer_set_network_filter :: proc(m:^Mixer,form:Network_Filter) -> bool {
    if form>max(Network_Filter) {return false}
    if form==m.network_filter {return true}
    if !command_push(m,{kind=.Network_Filter,index=u32(form)}) {return false}
    m.network_filter=form
    return true
}

mixer_network_filter :: proc(m:^Mixer) -> Network_Filter {return m.network_filter}

// The times the room rings for at BAND_MIDDLES, s, as a measure of it says (the acoustics plugin): they take the
// place of the room_size and damping of the room reverb, the plate ringing as near them as it goes
// (reverb_for_times). All zero: none, its room_size and damping ring. False for times that are not 0 or more, or
// some zero and some not, or a full queue.
room_times_set :: proc(m:^Mixer,times:[BANDS]f32) -> bool {
    some,all:=false,true
    for t in times {
        if !(t>=0) || !(t<=max(f32)) {return false}
        some||=t>0
        all&&=t>0
    }
    if some && !all {return false}
    if times==m.room_times {return true}
    if !command_push(m,{kind=.Room_Times,vectors={0=times}}) {return false}
    m.room_times=times
    return true
}

room_times :: proc(m:^Mixer) -> [BANDS]f32 {return m.room_times}

// The energy of the tail of the room at BAND_MIDDLES over the direct sound of a source 1 m away, as a measure of it
// says (the acoustics plugin, from its echogram): with measured times and the network, the room reverb rings that
// loud. All zero: unmeasured, its wet as set. False for levels that are not 0 or more, or a full queue.
room_levels_set :: proc(m:^Mixer,levels:[BANDS]f32) -> bool {
    for l in levels {
        if !(l>=0) || !(l<=max(f32)) {return false}
    }
    if levels==m.room_levels {return true}
    if !command_push(m,{kind=.Room_Levels,vectors={0=levels}}) {return false}
    m.room_levels=levels
    return true
}

room_levels :: proc(m:^Mixer) -> [BANDS]f32 {return m.room_levels}

// The energy the network gives back for each second of its time, of what it is sent, with its wet and width at 1 and
// its filters Two_Stage: 0.0453 for a click into a room of 4 s, 0.0443 of 2 s, 0.0424 of 1 s
// (reverb_network_test.odin); the EQ alone gives back about 5 % more, its gain between the middles of the bands a
// little over the times asked. A short room gives back a little less than NETWORK_ENERGY times its time: its first
// milliseconds, before the shortest line, carry none, and they are more of a short tail.
NETWORK_ENERGY :: f32(0.0453)
// The most a voice sends over what it is heard with: 40 dB, a source 100 m away under the inverse law.
SEND_SCALE_MAX :: f32(100)

// Whether the room reverb rings at a measured level: the network at measured times and levels, or the walls of the
// room as a scattering delay network, whose lines carry the 1 / r law.
@(private)
room_leveled :: #force_inline proc "contextless" (m:^Mixer) -> bool {
    return m.reverb_model_now==.Network && m.room_times_now[1]>0 && m.room_levels_now[1]>0 || m.reverb_model_now==.Scattering && m.scattering.count>=2
}

// The gain on the wet of the network for a room whose tail carries level of the energy of the direct sound at 1 m
// at its middle band, ringing for time there: what each voice sends is its sound at 1 m (send_scale), so the energy
// of the tail is level times it. The lows and highs follow, as the network's energy goes nearly with the time of
// each band (about -6 % at 1 s) as a room's does with its Sabine time, 1 / A.
room_level_gain :: proc "contextless" (level,time:f32) -> f32 {
    if !(level>0) || !(time>0) {return 1}
    return math.sqrt(level/(NETWORK_ENERGY*time))
}

// Adds the room reverb of n frames of what the voices sent it to out: the plate, at the room_size and damping its
// times ask when it has some, or the network at its times or those of its room_size and damping.
@(private)
room_run :: proc "contextless" (m:^Mixer,input,out:[^]f32,n:int) {
    measured:=m.room_times_now[0]>0
    if m.reverb_model_now==.Scattering && m.scattering.count>=2 {
        scattering_run(&m.scattering,m.reverb.params,m.listeners[0].rotation,input,out,n)
        return
    }
    if m.reverb_model_now!=.Plate {
        times:=m.room_times_now if measured else m.authored_times
        params:=m.reverb.params
        if room_leveled(m) {params.wet*=room_level_gain(m.room_levels_now[1],times[1])}
        network_run(&m.network,params,times,input,out,n)
        return
    }
    if !measured {
        reverb_run(&m.reverb,input,out,n)
        return
    }
    authored:=m.reverb.params
    m.reverb.params.room_size,m.reverb.params.damping=reverb_for_times(m.room_times_now)
    reverb_run(&m.reverb,input,out,n)
    m.reverb.params=authored
}
