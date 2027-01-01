package creatures

import "core:math"

// Asymmetric flight feathers with a curved shaft. The web bends away
// from the midrib, and the atlas resolves the barbs and separated tips.
flight :: proc(m:^Builder,f:Feature) {
    side:=f32(-1) if f.p.x<0 else f32(1)
    n:=V{side,0,0}
    rectrix:=f.kind=="rectrix"
    covert:=f.kind=="covert"
    if rectrix {n={0,1,0}}
    d:=unit(f.q-f.p)
    u:=unit(cross(d,n))
    v:=cross(u,d)
    seed:=u32(m.dna.seed)+u32(len(m.vanes))*391
    tile:=int(random_unit(&seed)*8)
    pale:=m.plan.palette[2]
    brown:=m.plan.palette[0]
    ink:=m.plan.palette[1]
    root:=mix(ink,brown,0.21+0.18*random_unit(&seed))
    if covert {root=mix(ink,brown,0.71)}
    jitter:=0.52*(random_unit(&seed)-0.5)
    across:=u32(6+2*m.detail)
    steps:=15+m.detail*6
    for i in 0..=steps {
        t:=f32(i)/f32(steps)
        width:=f.r.x*(0.73+0.27*ease(t*3.21)-0.89*ease((t-0.81)*5.36))
        for j in 0..=across {
            h:=f32(j)/f32(across)
            x:=2*h-1
            offset:=width*x*(1+side*x*0.19)
            arc:=math.sin(3.14*t)
            p:=mix(f.p,f.q,t)+u*(offset+side*(0.74+jitter)*arc)
            p+=v*(arc*(0.65-0.37*abs(x))+side*0.27*x+0.09*(1-abs(x)))
            a:=t-0.091*abs(x)-0.054*x*x+0.031*jitter
            barring:=ease((math.sin(23*a+0.42)-0.29)*1.9)
            c:=mix(root,brown,0.49*barring+0.12*x*x)
            if covert {c=mix(root,ink,0.71*ease((a-0.44)*5.3))}
            if rectrix {c=mix(ink,brown,0.61*barring)}
            c=mix(c,pale,0.61*ease((a-0.86)*18)+0.043*(1-abs(x)))
            c*=1.04+0.27*t+0.11*x+0.57*jitter
            idx:=vertex(m,p,vmin(c,white),f.joint)
            m.uv[idx]={(f32(tile%4)+0.011+0.978*h)/4,(f32(tile/4)+0.07+0.916*t)/2}
            if i>0 && j>0 {quad(&m.vanes,idx-across-2,idx-across-1,idx,idx-1)}
        }
    }
}

// The second pedal digit curls clear of the ground. The elongated third
// and fourth digits carry the load, with a small hallux on the rear face.
raptor_foot :: proc(m:^Builder,f:Feature) {
    k:=m.dna.traits
    side:=f32(-1) if f.p.x<0 else f32(1)
    size:=V{side*k["stance"],1,k["length"]}
    j:=f.joint
    x:=V{1,0,0}
    skin:=V{0.225,0.121,0.051}
    nail:=V{0.041,0.025,0.015}
    sweep(m,[]Station{
        {-0.42,0.12,0.32,1.44,1.41},{-1.36,0.81,1.29,1.26,1.21},
        {-2.31,1.26,2.21,0.82,0.94},{-2.91,2.7,2.83,0.97,1.01},
        {-3.01,3.59,2.98,0.79,0.86},
    },f.p,size,x,skin,j,"scale")
    sweep(m,[]Station{
        {-2.81,2.96,2.81,0.85,1.01},{-3.02,3.98,2.93,0.79,1},
        {-3.09,5.31,3.72,0.64,0.91},{-3.14,5.84,4.94,0.49,0.68},
        {-3.15,5.84,6.51,0.31,0.44},{-3.09,5.51,7.61,0.19,0.28},
        {-3.03,4.87,8.63,0.017,0.019},
    },f.p,size,x,nail,j,"talon",2)
    for digit in 0..<2 {
        outer:=f32(digit)
        s:=0.22+outer*3.16
        z:=9.06-2.04*outer
        sweep(m,[]Station{
            {-0.35+1.36*outer,0.18,0,1.15,1.11},{0.43*s,-0.66,2.1,1.15,1.29},
            {0.58*s,-1.16,0.47*z,0.98,1.24},{0.73*s,-1.41,0.64*z,0.88,1.16},
            {0.93*s,-1.56,0.87*z,0.81,1.03},{s,-1.71,z,0.69,0.78},
        },f.p,size,x,skin,j,"scale",2)
        sweep(m,[]Station{
            {0.89*s,-1.52,z-0.62,0.57,0.69},{s+0.16*outer,-1.43,z+0.65,0.62,0.52},
            {s+0.34*outer,-1.71,z+1.74,0.35,0.26},{s+0.53*outer,-2.36,z+2.84,0.027,0.036},
        },f.p,size,x,nail,j,"talon")
    }
    sweep(m,[]Station{
        {-0.46,1.49,-0.44,0.68,0.72},{-1.11,0.79,-1.69,0.59,0.62},
        {-1.74,0.12,-2.84,0.46,0.54},{-1.93,-1.24,-3.44,0.041,0.051},
    },f.p,size,x,nail,j,"talon")
}

manual_digit :: proc(m:^Builder,f:Feature) {
    side:=f32(-1) if f.p.x<0 else f32(1)
    x:=V{1,0,0}
    v:=f.q-f.p
    sweep(m,[]Station{
        {0,0,0,0.69,0.79},{0.24*v.x,0.36*v.y,0.51*v.z,0.53,0.64},
        {0.62*v.x,0.68*v.y,0.85*v.z,0.45,0.53},{v.x,v.y,v.z,0.46,0.55},
    },f.p,white,x,V{0.147,0.078,0.034},f.joint,"scale")
    sweep(m,[]Station{
        {0,0.48,0,0.48,0.59},{-0.36,-0.79,0.07,0.41,0.43},
        {-0.68,-1.74,-0.47,0.27,0.36},{-0.84,-2.63,-1.53,0.019,0.024},
    },f.q,V{side,1,1},x,DARK,f.joint,"talon")
}

raptor_coat :: proc(m:^Builder,p,n:V,k:f32)->V {
    pal:=m.plan.palette
    z:=p.z/m.dna.traits["length"]
    seed:=u32(m.dna.seed)
    fleck:=mottle(p*0.38,seed)
    spine:=43.6+0.22*z+0.38*max(0,z-8)
    high:=p.y-spine+5.41*fleck
    color:=mix(pal[0],pal[1],ease((high+2.13)/9.4))
    throat:=ease((z-8)/11)
    light:=max(ease(-1.35*n.y-0.14),throat*ease(0.92-abs(p.x)/5.87))
    color=mix(color,pal[2],light*0.86)
    // Short streaks concentrate on the throat. Bars traverse the longer
    // feathers across the lower back and distal tail.
    mark:=noise3(V{p.x*1.23,p.y*0.246,p.z*0.68},seed+98)+0.44*fleck
    color=mix(color,pal[0],ease(mark*3.8)*throat*k)
    bar:=math.cos(z*0.48+0.18*p.y+fleck*0.7)
    color=mix(color,pal[1],ease(1.51*bar-0.11)*k*ease((14-z)/31))
    if p.y<21 {
        step:=math.sin(p.y*6.45+1.75*p.z+fleck*0.63)
        tarsus:=V{0.21,0.112,0.056}*(0.86+0.18*step+0.19*fleck)
        color=mix(color,tarsus,ease((21-p.y)/4))
    }
    return color*(1.04+0.44*fleck)
}

raptor_face :: proc(m:^Builder,p,h:V,k:f32)->V {
    pal:=m.plan.palette
    seed:=u32(m.dna.seed)
    d:=noise3(p*V{1.26,1.61,0.48},seed+7)
    y:=h.y+0.34*d
    cap:=ease((y-6.95)/2.06)
    orbit:=norm((h-V{5.17,6.54,9.31})/V{2.17,2.08,2.84})
    c:=mix(pal[0],pal[1],cap*0.93)
    c=mix(c,pal[2],0.89*ease((5.4-y)/4.2))
    streak:=ease(1.49-abs(y-5.95-0.175*(h.z-8)))
    c=mix(c,pal[1],max(streak*k,ease(1.81-orbit))*0.97)
    brow:=ease(1.06-abs(y-8.32+0.075*(h.z-8)))
    c=mix(c,pal[2],brow*0.86)
    c=mix(c,pal[3],ease((1.12-orbit)*4.2)*0.59)
    muzzle:=ease((h.z-11.54+d)/4.63)
    lip:=1.56-0.057*(h.z-18)
    ridge:=0.54+0.36*math.cos(3.54*h.z+1.24*y)
    scales:=mix(pal[1],pal[0],0.27+0.27*ridge+0.19*d)
    scales=mix(scales,pal[2],ease((lip-y)/0.88)*0.54)
    scales=mix(scales,DARK,ease((h.z-22)/4.1)*0.56)
    return mix(c,scales,muzzle)*(1+0.27*d)
}
