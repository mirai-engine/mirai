package creatures

import "core:math"

// A shared, folded membrane spans the elongated neural spines. The same
// construction fans out on either side of the skull and at the tail fork.
crest :: proc(m:^Builder,f:Feature) {
    rows:=f.sections
    per:=7+4*m.detail
    rings:=(len(rows)-1)*per
    count:=u32(20+10*m.detail)
    top:=f.kind=="crest"
    pal:=m.plan.palette
    seed:=u32(m.dna.seed)
    start:=u32(len(m.points))
    for i in 0..=rings {
        t:=f32(i)/f32(rings)
        s:=section(rows,t)
        base:=center_of(s)
        edge:=V{s[3],s[4],s[5]}
        direction:=center_of(section(rows,t+0.003))-center_of(section(rows,t-0.003))
        n:=unit(cross(direction,edge))
        phase:=2*math.PI*f32(i%per)/f32(per)
        ridge:=math.pow(0.5+0.5*math.cos(phase),4)
        bevel:=0.73+0.27*math.sin(t*math.PI)
        row:=u32(len(m.points))
        for j in 0..<count {
            angle:=2*math.PI*f32(j)/f32(count)
            v:=0.5-0.5*math.cos(angle)
            h:=math.sin(angle)
            rib:=ridge*v
            p:=base+edge*(v*(1-0.095*(1-ridge)*v*v))
            p+=n*(s[6]*h*((0.16+0.58*ridge)*bevel+0.36*(1-v)))
            p+=n*(0.29*math.sin(7*t+5*v)*v+0.121*math.sin(phase)*v)
            speckle:=mottle(p*0.48,seed)
            bar:=ease(0.61+0.72*math.sin(25*t+1.4*v+0.71*speckle))
            c:=mix(pal[1],pal[0],0.57+0.48*speckle+0.16*bar)
            warm:=mix(V{0.303,0.052,0.019},V{0.806,0.367,0.081},0.48+0.41*speckle+0.31*bar)
            c=mix(c,warm,ease((v-0.43+0.39*speckle)*2.76))
            c=mix(c,pal[1],0.63*ridge+0.61*ease((v-0.94)*22))
            c=mix(c,pal[2],0.38*ease((rib-0.86)*9))
            c*=0.81+0.19*math.sin(phase+1.91*v)+0.24*v+0.11*math.sin(3.31*phase)
            idx:=vertex(m,p,c,f.joint)
            m.uv[idx]={t*3,v*1.28}
            if top {
                a,b,u,_:=bind_ring(m,base.z)
                m.ids[idx]={a,b,0,0}
                m.weights[idx]={1-u,u,0,0}
            }
            next:=row+(j+1)%count
            if i>0 {quad(&m.armour,idx-count,idx,next,next-count)}
        }
    }
    // Close both terminal ribs with fans across the oval cross section.
    for j in u32(1)..<count-1 {
        last:=u32(len(m.points))-count
        append(&m.armour,start,start+j,start+j+1,last,last+j+1,last+j)
    }
}

vesper_toes :: proc(m:^Builder,f:Feature) {
    k:=m.dna.traits
    side:=f32(1) if f.p.x>0 else f32(-1)
    size:=V{side*k["stance"],1,k["length"]}
    axis:=V{0,1,0}
    skin:=mix(m.plan.palette[0],m.plan.palette[1],0.31)
    paths:[4][6]Station
    for i in 0..<4 {
        dx:=f32(i)-1.5
        reach:=10.32-1.74*dx*dx+0.57*dx
        tip:=3.81*dx+1.3
        paths[i]={
            {0.79*dx,-0.02,0.27,1.28,1.07},{1.41*dx,-0.62,2.43,1.13,0.97},
            {0.63*tip,-1.23,reach*0.6,0.94,0.83},{0.81*tip,-1.58,reach*0.81,0.68,0.61},
            {tip,-1.68,reach,0.69,0.94},{1.08*tip,-1.68,reach+0.87,0.34,0.44},
        }
        sweep(m,paths[i][:],f.p,size,axis,skin,f.joint,"scale")
        sweep(m,[]Station{
            {tip,-1.36,reach,0.42,0.4},{1.09*tip,-1.08,reach+0.81,0.39,0.37},
            {1.16*tip,-1.23,reach+1.57,0.24,0.21},{1.19*tip,-2.21,reach+2.46,0.024,0.033},
        },f.p,size,axis,V{0.146,0.081,0.028},f.joint,"talon")
    }
    // Span adjacent phalanges with a curved sheet of interdigital tissue.
    // Both sides meet the axes of the toes, so the insertion is buried even
    // at the limits of the leg-span trait.
    steps:=u32(8+4*m.detail)
    for i in 0..<3 {
        for row in 0..=steps {
            t:=f32(row)/f32(steps)
            for j in 0..=steps {
                u:=f32(j)/f32(steps)
                bow:=math.sin(math.PI*u)
                s:=0.07+t*(0.58-0.163*bow)
                a:=xyz(path_point(paths[i][:],s))
                b:=xyz(path_point(paths[i+1][:],s))
                p:=mix(a,b,u)
                p.y+=0.13+bow*(0.19-0.36*t)
                c:=mix(skin,m.plan.palette[2],0.39*t+0.17*bow)
                c*=0.77+0.21*math.cos(u*17.34+s*1.57)+0.28*ease((t-0.9)*12)
                idx:=vertex(m,f.p+p*size,c,f.joint)
                if row>0 && j>0 {
                    if side>0 {quad(&m.membrane,idx-steps-2,idx-1,idx,idx-steps-1)}
                    else {quad(&m.membrane,idx-steps-2,idx-steps-1,idx,idx-1)}
                }
            }
        }
    }
}

vesper_color :: proc(m:^Builder,p,n:V,k:f32) -> V {
    pal:=m.plan.palette
    seed:=u32(m.dna.seed)
    speckle:=mottle(p*0.31,seed)
    y,z:=p.y,p.z/m.dna.traits["length"]
    ridge:=y-39.56-0.14*z+speckle*3.41
    tail:=ease((-p.z-33)/15)
    band:=math.sin(0.51*z+0.23*y+1.23*math.sin(0.113*y)+speckle*1.61)
    c:=mix(pal[0],pal[1],ease((ridge+1.04)/10.51))
    c=mix(c,pal[1],ease(0.31+band*1.79)*k*(0.56+0.33*tail))
    c=mix(c,pal[2],ease((-n.y-0.19+speckle*0.36)*1.36)*0.91)
    c=mix(c,pal[2],k*ease((1.41-abs(ridge))*1.49)*ease((abs(p.x)-6)/4))
    // Broken turquoise ocelli above a discontinuous pale lateral stripe.
    a:=norm(V{0,(ridge-4.12)*0.54,math.sin(z*0.35+0.631)*2.38+speckle})
    c=mix(c,V{0.081,0.629,0.58},k*ease(1.68-a)*ease((abs(p.x)-4.36)/3))
    c=mix(c,pal[1],ease((14.31-y+3*speckle)/14.75)*0.74)
    return c*(1.16+0.56*speckle+0.33*noise3(p*1.51,seed+14))
}

vesper_face :: proc(m:^Builder,p,h:V,k:f32) -> V {
    pal:=m.plan.palette
    seed:=u32(m.dna.seed)
    grain:=noise3(p*1.51,seed)
    d:=mottle(p*0.44,seed+67)
    band:=h.y-6.44+0.061*h.z-0.47*d
    jaw:=h.y-0.74-0.117*h.z+0.54*d
    c:=mix(pal[0],pal[1],ease((h.y-7)/6))
    c=mix(c,pal[1],k*ease(2.49-abs(band)))
    c=mix(c,pal[2],ease((4.04-jaw+2*d)/3.61)*0.74)
    c=mix(c,pal[3],ease(1.02-abs(band-3.51))*k*ease((h.z+1)/7))
    c=mix(c,pal[1],ease(1.31-abs(jaw)*2.19))
    c=mix(c,V{0.244,0.139,0.041},ease((-h.y-0.67)/5.23))
    return c*(1.03+0.58*d+0.36*grain)
}
