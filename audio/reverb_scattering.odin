package mirai_audio

import "core:math"
import "core:math/linalg"

// The room reverb as a scattering delay network (De Sena, Hacıhabiboğlu, Cvetković and Smith 2015, IEEE/ACM TASLP
// 23:1478; Reverb_Model.Scattering): a node on each wall of the room where its first-order reflection meets it, the
// nodes joined two by two by delay lines as long as the way between them, each scattering what comes in to the
// others and taking what its wall absorbs. The sound comes in at the listener, as the room measure hears it: the
// sends of the voices, each at its level a meter from its source (send_scale), so the node of a wall d meters away
// is where the listener's own reflection meets it, its foot.
//
// - The source feeds each node over a line of d / c with the gain 1 / d (eq. 11), half of it to each of the waves
//   coming in there (eq. 8).
// - A node of K = N - 1 neighbors scatters by the isotropic matrix A = 2 / K 1 1^T - I (eq. 9): its pressure is
//   p = 2 / K the sum of what comes in, and each wave leaves as p less what came in on its line.
// - Its wall takes of each wave that leaves, S = H A (eq. 10): H the EQ of a voice at Steam_Audio's depth, its gains
//   sqrt(1 - alpha) of each band of the wall. Its lines carry them to the others, N (N - 1) of them in all.
// - The listener hears each node over a line of d / c with the gain 1 / (1 + d / d) = 1/2 (eq. 14), its pressure
//   2 / K the sum of what leaves (eqs. 12, 13): a first-order reflection arrives as 1 / (2 d) times what its wall
//   gives back, the 1 / r law of its path. On speakers and headphones alike each node is panned by its side.
//
// Higher orders come out coarser, as the paper says, and its decay follows Sabine's and Eyring's (its V-A):
// reverb_scattering_test.odin holds it to Eyring in a box. Air takes nothing on its lines. A node moves to its new
// place at once, the lines a whole frame long: the listener walking 1.4 m/s moves its walls a frame every 0.5 s.
SCATTERING_NODES :: 6
// The longest line, m: a room of up to 40 m across.
SCATTERING_REACH :: f32(40)
// The frames of each line: a power of two past SCATTERING_REACH at MIXER_RATE and the slowest air.
@(private) SCATTERING_RING :: 8192
#assert(f64(SCATTERING_REACH)/300*MIXER_RATE<SCATTERING_RING)

// The walls of the room of the listener a scattering delay network rings in: where the reflection of the listener
// meets each, as seen from the listener (m, in the world's axes), and what each absorbs of each band.
Room_Nodes :: struct {
    count:int,
    at:[SCATTERING_NODES][3]f32,
    absorption:[SCATTERING_NODES][BANDS]f32,
}

@(private)
Scattering :: struct {
    nodes:Room_Nodes,
    count:int,                                      // of nodes, 0 until two are set
    inject,listen:[SCATTERING_NODES]int,            // frames from the listener to each node and back
    gain:[SCATTERING_NODES]f32,                     // 1 / d of each
    lines:[SCATTERING_NODES][SCATTERING_NODES]int,  // frames from each node to each other
    wall:[SCATTERING_NODES][EQ_STAGES]Biquad,       // H of each wall
    states:[SCATTERING_NODES][SCATTERING_NODES][EQ_STAGES]Biquad_State, // of H on each line leaving a node
    rings:[SCATTERING_NODES][SCATTERING_NODES][]f32, // what leaves each node for each other, SCATTERING_RING frames
    input:[]f32,                                    // what came in, SCATTERING_RING frames
    output:[2][]f32,                                // what reaches the listener, ahead of time, SCATTERING_RING frames
    at:int,                                         // frames run
    wet:f32,
    quiet:int,
    silent:bool,
    memory:[]f32,
}

@(private)
scattering_init :: proc(m:^Mixer,s:^Scattering) -> Error {
    total:=(SCATTERING_NODES*SCATTERING_NODES+3)*SCATTERING_RING
    memory,failed:=make([]f32,total,m.allocator)
    if failed!=nil {return .Out_Of_Memory}
    s.memory=memory
    at:=0
    for j in 0..<SCATTERING_NODES {
        for k in 0..<SCATTERING_NODES {
            s.rings[j][k]=memory[at:][:SCATTERING_RING]
            at+=SCATTERING_RING
        }
    }
    s.input=memory[at:][:SCATTERING_RING];at+=SCATTERING_RING
    s.output[0]=memory[at:][:SCATTERING_RING];at+=SCATTERING_RING
    s.output[1]=memory[at:][:SCATTERING_RING]
    s.silent=true
    return .None
}

@(private)
scattering_clear :: proc "contextless" (s:^Scattering) {
    for &x in s.memory {x=0}
    s.states={}
    s.quiet=0
    s.silent=true
}

// The lines, gains and walls of nodes for sound at speed m/s: from two nodes on.
@(private)
scattering_build :: proc "contextless" (s:^Scattering,nodes:Room_Nodes,speed:f32) {
    s.nodes=nodes
    count:=clamp(nodes.count,0,SCATTERING_NODES)
    rate:=f32(MIXER_RATE)/max(speed,1)
    longest:=SCATTERING_RING-CHUNK_FRAMES-1
    for k in 0..<count {
        d:=max(linalg.length(nodes.at[k]),0.05)
        s.inject[k]=clamp(int(d*rate+0.5),1,longest)
        s.listen[k]=s.inject[k]
        s.gain[k]=1/d
        gains:[BANDS]f32
        for &g,b in gains {g=math.sqrt(clamp(1-nodes.absorption[k][b],0,1))}
        s.wall[k],_=eq_filters(gains,MIXER_RATE,.Steam_Audio)
        for j in 0..<count {s.lines[k][j]=clamp(int(linalg.length(nodes.at[k]-nodes.at[j])*rate+0.5),1,longest)}
    }
    if count!=s.count {scattering_clear(s)}
    s.count=count if count>=2 else 0
}

// Adds to out what the network makes of n stereo frames of input, at the wet of params, for a listener of rotation;
// out may be input.
@(private)
scattering_run :: proc "contextless" (s:^Scattering,params:Reverb,rotation:quaternion128,input,out:[^]f32,n:int) #no_bounds_check {
    if n<=0 || len(s.memory)==0 || s.count<2 {return}
    wet:=max(params.wet,0) if params.wet==params.wet else 0
    if !(wet>0) && !(s.wet>0) {
        if !s.silent {scattering_clear(s)}
        s.wet=wet
        return
    }
    if s.silent {
        found:=false
        for k in 0..<n {
            if abs(input[k*2])>REVERB_SILENCE_FLOOR || abs(input[k*2+1])>REVERB_SILENCE_FLOOR {found=true;break}
        }
        if !found {
            s.wet=wet
            return
        }
        s.silent=false
    }
    count:=s.count
    neighbors:=f32(count-1)
    // Each node by its side, at constant power: all to the right at 90 degrees, both alike ahead and behind.
    pan:[SCATTERING_NODES][2]f32
    right:=linalg.quaternion128_mul_vector3(rotation,[3]f32{1,0,0})
    for k in 0..<count {
        side:=clamp(linalg.dot(linalg.normalize0(s.nodes.at[k]),right),-1,1)
        angle:=(side+1)*math.PI/4
        pan[k]={math.cos(angle),math.sin(angle)}
    }
    mask:=SCATTERING_RING-1
    loudest:f32
    w0,dw:=s.wet,(wet-s.wet)/f32(n)
    for f in 0..<n {
        t:=s.at+f
        x:=0.5*(input[f*2]+input[f*2+1])
        if !(abs(x)<=max(f32)) {x=0}
        s.input[t&mask]=x
        for k in 0..<count {
            // What comes in on each line, with half of what the source sends.
            source:=0.5*s.gain[k]*s.input[(t-s.inject[k])&mask]
            came:[SCATTERING_NODES]f32
            sum:f32
            for j in 0..<count {
                if j==k {continue}
                came[j]=s.rings[j][k][(t-s.lines[j][k])&mask]+source
                sum+=came[j]
            }
            p:=2/neighbors*sum
            heard:f32
            for j in 0..<count {
                if j==k {continue}
                leaves:=p-came[j]
                st:=&s.states[k][j]
                #unroll for stage in 0..<BANDS {leaves=biquad_tick(s.wall[k][stage],&st[stage],leaves)}
                s.rings[k][j][t&mask]=leaves
                heard+=leaves
                loudest=max(loudest,abs(leaves))
            }
            heard*=2/neighbors*0.5
            at:=(t+s.listen[k])&mask
            s.output[0][at]+=heard*pan[k][0]
            s.output[1][at]+=heard*pan[k][1]
        }
        g:=w0+dw*f32(f)
        out[f*2]+=s.output[0][t&mask]*g
        out[f*2+1]+=s.output[1][t&mask]*g
        s.output[0][t&mask],s.output[1][t&mask]=0,0
    }
    s.at+=n
    s.wet=wet
    if loudest>REVERB_SILENCE_FLOOR {s.quiet=0} else {s.quiet+=n}
    if s.quiet>SCATTERING_RING {scattering_clear(s)}
}

// The walls of the room of the listener for the scattering delay network (Reverb_Model.Scattering): fewer than two
// nodes, none, and the network rings in its place. False for a place or an absorption that is not a number or
// out of 0 to 1, a node farther than SCATTERING_REACH, or a full queue.
room_nodes_set :: proc(m:^Mixer,nodes:Room_Nodes) -> bool {
    count:=nodes.count
    if count<0 || count>SCATTERING_NODES {return false}
    for k in 0..<count {
        if !finite3(nodes.at[k]) || !(linalg.length(nodes.at[k])<=SCATTERING_REACH) {return false}
        for a in nodes.absorption[k] {
            if !(a>=0 && a<=1) {return false}
        }
    }
    if nodes==m.room_nodes {return true}
    mixer_batch_begin(m)
    defer mixer_batch_end(m)
    for k in 0..<count {
        if !command_push(m,{kind=.Room_Node,index=u32(k),vectors={0=nodes.at[k],1=nodes.absorption[k]}}) {return false}
    }
    if !command_push(m,{kind=.Room_Nodes,index=u32(count)}) {return false}
    m.room_nodes=nodes
    return true
}

room_nodes :: proc(m:^Mixer) -> Room_Nodes {return m.room_nodes}
