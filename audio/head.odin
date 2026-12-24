package mirai_audio

import "core:math"

// The head of a listener on headphones as Brown and Duda 1998 model it (IEEE Trans. Speech Audio Process. 6:476),
// what each early reflection becomes at each ear (reflections.odin); the direct sound goes through the measured HRTF
// (hrtf.odin). It costs nothing a sample: each tap is a delay and a gain of each band at each ear, worked out as its
// image moves.
//
// - Sphere: Rayleigh's sphere of radius a = HEAD_RADIUS as their structural model approximates it. Each ear hears
//   the image a time Woodworth and Schlosberg's formula gives after the middle of the head would, -a/c cos t for
//   an angle of incidence t under 90 degrees and a/c (t - pi/2) past it (eq. 2), t between the way to the image and
//   the way to the ear, and through the head-shadow filter H = (1 + j alpha w / 2 w0) / (1 + j w / 2 w0),
//   w0 = c / a (eqs. 3, 4), alpha = 1 + alpha_min / 2 + (1 - alpha_min / 2) cos(t / t_min 180 degrees) (eq. 5,
//   alpha_min 0.1, t_min 150 degrees): up to 6 dB more of the highs at the near ear, down to 20 dB less at the far.
// - Pinna: the sphere and the echoes of the outer ear (their table I, PB and NH): five more arrivals rho_n at
//   tau_n = A_n cos(theta / 2) sin(D_n (90 - phi)) + B_n samples of 44.1 kHz (eq. 8), theta the azimuth and phi the
//   elevation of the interaural-polar coordinates (fig. 3), the left ear at -theta. The paper fits them in front,
//   phi from -90 to 90 degrees; an image behind takes those of its mirror in front.
//
// The three bands of the mixer hold a filter as the energy it passes over each, its mean over BAND_POINTS from edge
// to edge (20 Hz below the low one, 20 kHz above the high one): the notches of the pinna, a few kHz wide, change
// the energy of the high bands, not where they fall.
// - Torso: the pinna and the echo of the torso, the "snowman" of Algazi et al. 2002 (JASA 112:2053) fitted to KEMAR
//   with a spherical torso (sec. V.A): a sphere of radius TORSO_RADIUS whose middle lies TORSO_DROP under that of the
//   head. The paper solves it numerically; here, as their reading of it (sec. III) does, the echo is the specular
//   reflection of the torso, there for a source above the torso-shadow cone (the rays from the ear tangent to the
//   torso, their fig. 1) and none within it. Its amplitude is the spreading of the ray tube off a convex sphere,
//   sqrt(r1 r2 / ((r1 + r)(r2 + r))), r1 = b cos i / 2 and r2 = b / (2 cos i) the radii of the reflected wavefront
//   at the torso for an angle of incidence i and r the way on to the ear; it reaches the ear through the head-shadow
//   filter of the way it comes from. Neither the head's shadow on the torso nor the torso's on the direct sound is
//   modeled.
Reflection_Head :: enum u8 {Sphere,Pinna,Torso}

HEAD_RADIUS :: f32(0.0875) // m: the average adult head the paper takes after Kuhn
@(private) HEAD_ALPHA_MIN :: 0.1
@(private) HEAD_THETA_MIN :: 150.0 // degrees
@(private) BAND_POINTS :: 12
@(private) PINNA_RATE :: 44100.0
// Table I: n = 2 to 6, the first arrival being the sound itself.
@(private) PINNA_RHO :: [5]f64{0.5,-1,0.5,-0.25,0.25}
@(private) PINNA_A :: [5]f64{1,5,5,5,5}
@(private) PINNA_B :: [5]f64{2,4,7,11,13}
@(private) PINNA_D :: [5]f64{1,0.5,0.5,0.5,0.5}
TORSO_RADIUS :: 0.169 // m: the geometric mean of the semi-axes of the ellipsoid fitted to KEMAR (sec. V.A)
TORSO_DROP :: 0.309   // m: the middle of the torso under that of the head (their Delta_d)
@(private) TORSO_STEPS :: 40

// The torso's specular echo of a far source in direction u (unit, toward it) at an ear at e, of a torso of radius b
// whose middle is at t, the middle of the head at the origin: its amplitude, when it comes after a plane wave
// through the origin would (s, at speed c) and the direction it comes from at the ear. None within the torso's
// shadow. The point of reflection lies in the plane of u, t and e, between where the torso faces the ear (e1) and
// where it faces the source: found by halving the angle at which the reflected ray passes the ear.
torso_echo :: proc "contextless" (u,e,t:[3]f64,b,c:f64) -> (amplitude,delay:f64,from:[3]f64,found:bool) {
    w:=e-t
    // A ray from the ear toward the source that meets the torso: the ear is in its shadow.
    along:=w.x*u.x+w.y*u.y+w.z*u.z
    disc:=along*along-(w.x*w.x+w.y*w.y+w.z*w.z-b*b)
    if disc>0 && -along-math.sqrt(disc)>0 {return}
    D:=math.sqrt(w.x*w.x+w.y*w.y+w.z*w.z)
    if !(D>b) {return}
    e1:=w/D
    ue:=u.x*e1.x+u.y*e1.y+u.z*e1.z
    across:=u-ue*e1
    L:=math.sqrt(across.x*across.x+across.y*across.y+across.z*across.z)
    e2:=across/L if L>1e-12 else [3]f64{0,0,1}
    beta:=math.atan2(L,ue)
    u2:=[2]f64{math.cos(beta),math.sin(beta)}
    lo,hi:=0.0,beta
    for _ in 0..<TORSO_STEPS {
        psi:=(lo+hi)/2
        n:=[2]f64{math.cos(psi),math.sin(psi)}
        to:=[2]f64{D-b*n.x,-b*n.y}
        un:=u2.x*n.x+u2.y*n.y
        r:=[2]f64{-u2.x+2*un*n.x,-u2.y+2*un*n.y}
        if math.atan2(to.x*r.y-to.y*r.x,to.x*r.x+to.y*r.y)<0 {lo=psi} else {hi=psi}
    }
    psi:=(lo+hi)/2
    n:=math.cos(psi)*e1+math.sin(psi)*e2
    incidence:=u.x*n.x+u.y*n.y+u.z*n.z
    if !(incidence>0) {return}
    p:=t+b*n
    way:=p-e
    r:=math.sqrt(way.x*way.x+way.y*way.y+way.z*way.z)
    r1,r2:=b*incidence/2,b/(2*incidence)
    amplitude=math.sqrt(r1*r2/((r1+r)*(r2+r)))
    delay=(r-(u.x*p.x+u.y*p.y+u.z*p.z))/c
    from=way/r
    found=true
    return
}

// What each ear (0 the left, 1 the right) hears of each band of a sound from direction (of the listener: x to its
// right, y up, z behind), at speed m/s, and how long after the earlier ear, s.
head_ears :: proc "contextless" (direction:[3]f32,speed:f32,model:Reflection_Head) -> (gains:[2][BANDS]f32,lags:[2]f32) {
    c:=f64(speed) if speed>0 else f64(AIR_SPEED)
    a:=f64(HEAD_RADIUS)
    d:=[3]f64{f64(direction.x),f64(direction.y),f64(direction.z)}
    length:=math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)
    if !(length>0) {d,length={0,0,-1},1}
    d/=length
    // Interaural-polar: the azimuth from the median plane, the elevation about the ear axis from the front.
    azimuth:=math.asin(clamp(d.x,-1,1))*180/math.PI
    elevation:=math.atan2(d.y,-d.z)*180/math.PI
    if elevation>90 {elevation=180-elevation} else if elevation< -90 {elevation=-180-elevation}
    arrival:[2]f64
    edges:=[4]f64{20,f64(BAND_EDGES[0]),f64(BAND_EDGES[1]),20000}
    for ear in 0..<2 {
        side:=f64(1 if ear==1 else -1)
        t:=math.acos(clamp(d.x*side,-1,1)) // the angle of incidence
        arrival[ear]=-a/c*math.cos(t) if t<math.PI/2 else a/c*(t-math.PI/2)
        alpha:=1+HEAD_ALPHA_MIN/2+(1-HEAD_ALPHA_MIN/2)*math.cos(t*180/math.PI/HEAD_THETA_MIN*math.PI)
        theta:=azimuth*side
        echo,lag:f64
        echo_alpha:=1.0
        if model==.Torso {
            if amplitude,delay,from,found:=torso_echo(d,{side*a,0,0},{0,-TORSO_DROP,0},TORSO_RADIUS,c);found {
                te:=math.acos(clamp(from.x*side,-1,1))
                echo,lag=amplitude,delay-arrival[ear]
                echo_alpha=1+HEAD_ALPHA_MIN/2+(1-HEAD_ALPHA_MIN/2)*math.cos(te*180/math.PI/HEAD_THETA_MIN*math.PI)
            }
        }
        for b in 0..<BANDS {
            power:f64
            for k in 0..<BAND_POINTS {
                f:=edges[b]*math.pow(edges[b+1]/edges[b],(f64(k)+0.5)/BAND_POINTS)
                x:=2*math.PI*f/(2*c/a)
                shade:=(1+alpha*alpha*x*x)/(1+x*x)
                if model!=.Sphere {
                    re,im:=1.0,0.0
                    rho,A,B,D:=PINNA_RHO,PINNA_A,PINNA_B,PINNA_D
                    for n in 0..<5 {
                        tau:=(A[n]*math.cos(theta/2*math.PI/180)*math.sin(D[n]*(90-elevation)*math.PI/180)+B[n])/PINNA_RATE
                        re+=rho[n]*math.cos(2*math.PI*f*tau)
                        im-=rho[n]*math.sin(2*math.PI*f*tau)
                    }
                    if echo>0 {
                        // The direct sound, H (1 + j alpha x) / (1 + j x) through the pinna, and the echo through
                        // its own H, lag later.
                        hr,hi:=(1+alpha*x*x)/(1+x*x),(alpha*x-x)/(1+x*x)
                        er,ei:=(1+echo_alpha*x*x)/(1+x*x),(echo_alpha*x-x)/(1+x*x)
                        cr,ci:=math.cos(2*math.PI*f*lag),-math.sin(2*math.PI*f*lag)
                        tr:=hr*re-hi*im+echo*(er*cr-ei*ci)
                        ti:=hr*im+hi*re+echo*(er*ci+ei*cr)
                        shade=tr*tr+ti*ti
                    } else {
                        shade*=re*re+im*im
                    }
                }
                power+=shade
            }
            gains[ear][b]=f32(math.sqrt(power/BAND_POINTS))
        }
    }
    first:=min(arrival[0],arrival[1])
    lags={f32(arrival[0]-first),f32(arrival[1]-first)}
    return
}

// How the early reflections of the voices are heard on headphones: through Rayleigh's sphere (Sphere), with the
// echoes of the outer ear too (Pinna), or with those and the echo of the torso (Torso). False for one that is none of them, or a full queue.
mixer_set_reflection_head :: proc(m:^Mixer,head:Reflection_Head) -> bool {
    if head>max(Reflection_Head) {return false}
    if head==m.reflection_head {return true}
    if !command_push(m,{kind=.Reflection_Head,index=u32(head)}) {return false}
    m.reflection_head=head
    return true
}

mixer_reflection_head :: proc(m:^Mixer) -> Reflection_Head {return m.reflection_head}
