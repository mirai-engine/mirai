package creatures

import "core:math"

// The mandible has its own pivot. Roots of the upper teeth and the lip
// move with the maxilla. A curved tongue rests over the lower incisors.
pant :: proc(m:^Builder,f:Feature) {
    k:=m.dna.traits["head_size"]
    size:=V{k,k,k}
    origin:=m.neck
    upper:=m.joints[f.joint].parent
    axis:=V{1,0,0}
    sweep(m,[]Station{
        {0,0.32,8.63,4.79,3.49},{0,-1.6,11.25,5.21,3.17},{0,-2.77,13.91,4.69,2.01},
        {0,-3.68,16.72,3.99,1.66},{0,-4.53,18.93,3.48,1.43},{0,-4.94,20.21,2.84,1.18},
        {0,-5.03,21.31,1.81,0.84},{0,-4.85,21.92,0.24,0.19},
    },origin,size,axis,DARK,f.joint,"chin",3)
    // The upper lip forms a broad continuation of the cheek. Its curled
    // lower edge hangs over the teeth and rises under the nose.
    sweep(m,[]Station{
        {0,1.31,9.03,4.67,1.81},{0,0.81,11.72,5.39,2.18},
        {0,0.41,13.87,5.12,2.03},{0,0.23,16.34,4.81,1.86},
        {0,0.25,18.78,4.64,2.19},{0,0.61,20.93,4.05,2.36},
        {0,1.07,22.21,3.41,2.32},{0,1.49,23.68,2.52,1.92},
        {0,1.97,24.44,1.57,1.31},{0,2.21,24.81,0.21,0.31},
    },origin,size,axis,DARK,upper,"flew",3)
    for side in ([2]f32{-1,1}) {
        mirror:=V{side*k,k,k}
        sweep(m,[]Station{
            {4.17,-1.16,11.41,0.68,0.73},{4.46,-1.96,13.43,0.79,1.29},
            {3.72,-2.93,15.97,0.68,0.79},{3.46,-3.24,17.21,0.47,0.63},
            {2.97,-3.66,19.64,0.39,0.44},{1.66,-4.03,21.29,0.32,0.29},
            {0,-4.23,21.44,0.18,0.23},
        },origin,mirror,axis,DARK,f.joint,"gum",2)
        // The long canines taper and turn slightly inwards.
        sweep(m,[]Station{
            {2.93,-0.42,20.68,0.48,0.55},{2.89,-1.66,20.61,0.38,0.53},
            {2.75,-2.39,20.53,0.26,0.32},{2.68,-3.01,20.27,0.04,0.044},
        },origin,mirror,axis,LIGHT,upper,"enamel")
        sweep(m,[]Station{
            {2.11,-4.81,19.42,0.43,0.45},{2.41,-3.69,19.61,0.26,0.32},
            {2.53,-2.62,19.83,0.05,0.036},
        },origin,mirror,axis,LIGHT,f.joint,"enamel")
        for i in 0..<4 {
            t:=f32(i)
            z:=14.87+t*1.15
            x:=side*(3.54-0.13*t)
            hr:=0.43+0.19*math.sin(t*2.55)
            solid(m,origin+V{x,-0.44,z}*k,origin+V{x,-1.44-hr,z-0.16}*k,0.36*k,0.57*k,0.54,axis,LIGHT*0.68,upper,"tooth")
            y:= -2.81-t*0.31
            solid(m,origin+V{x*0.91,y-0.89,z+0.5}*k,origin+V{x*0.91,y+0.48,z+0.41}*k,0.36*k,0.45*k,0.62,axis,LIGHT*0.66,f.joint,"tooth")
        }
    }
    sweep(m,[]Station{
        {0,-0.7,11.52,2.61,1.32},{0,-1.46,13.24,3.48,1.32},{0,-1.96,16.62,3.07,1.14},
        {0,-2.78,19.92,2.27,0.93},{0.14,-3.11,21.18,2.09,0.71},
        {0.23,-3.55,22.39,2.12,0.61},{0.34,-4.57,23.36,2.09,0.59},
        {0.49,-5.83,23.81,2.08,0.47},{0.57,-7.11,23.91,1.76,0.43},
        {0.65,-7.68,23.98,1.16,0.29},{0.69,-7.97,24.01,0.21,0.092},
    },origin,size,axis,V{0.44,0.098,0.112},f.joint,"tongue",3)
}

shepherd_coat :: proc(m:^Builder,p,n:V,k:f32)->V {
    pal:=m.plan.palette
    y,z:=p.y,p.z/m.dna.traits["length"]
    noise:=mottle(p*0.19,u32(m.dna.seed))
    scatter:=noise3(p*0.78,u32(m.dna.seed)+91)
    edge:=noise*4.82+scatter*1.47
    thigh:=ease((-z-9)/12)
    ventral:=ease((34.91-y+edge*0.62)/8.73)*ease((y-18)/7.84)
    cream:=0.26*ease(-n.y*1.49)+0.34*ease((14-y+noise)/14)
    cream+=ventral*(0.42+0.27*thigh)*ease((19-z)/11)*ease((z+30)/6.61)
    coat:=mix(pal[0],pal[2],cream*0.87)
    coat=mix(coat,V{0.298,0.067,0.009},0.65*ease((y-27)/9)*thigh)
    // The saddle narrows at the loin and climbs over the thigh.
    boundary:=34.4+3.7*thigh+5.14*ease((z-6)/8)-4.19*ease((-z-23)/10)
    saddle:=min(y-boundary+edge,13-z+max(0,y-47)*0.95+edge)
    tan:=V{0.218,0.072,0.021}
    coal:=mix(pal[1],tan,0.043+0.101*noise+0.032*scatter+0.037*thigh)
    coat=mix(coat,tan,ease((saddle+6.8)/7.2)*0.84*k)
    coat=mix(coat,coal,(0.47+0.72*k)*ease((saddle+2.41)/6.72))
    nape:=ease((y-50+edge)/10)*ease((32.34-z+edge)/5.96)
    coat=mix(coat,coal,nape*0.9)
    front:=ease((z-16+edge*0.72)/15)*ease((59-y)/16)*ease((y-25)/7)
    coat=mix(coat,pal[2],front*(0.31+0.19*noise))
    if m.dna.parts["tail"]=="dog" {
        tail:=ease((-p.z-31*m.dna.traits["length"])/6)*ease((7.5-abs(p.x))/3)
        dark:=ease(0.58-0.79*n.z+0.38*n.y+0.73*noise+ease((11-y)/6))
        coat=mix(coat,mix(tan,coal,dark),tail)
    }
    return coat*(0.97+0.22*noise+0.16*scatter)
}

shepherd_face :: proc(m:^Builder,p,h:V,k:f32)->V {
    pal:=m.plan.palette
    noise:=mottle(p*0.49,u32(m.dna.seed))
    grain:=noise3(p*1.84,u32(m.dna.seed)+54)
    x,y,z:=h.x,h.y,h.z
    line:=noise*1.01+grain*0.44
    cheek:=mix(pal[0],pal[2],ease((5.9-y+line)/6.1)*0.47)
    cheek=mix(cheek,pal[1],ease((y-6.7+1.6*line)/4.9)*0.98)
    cheek=mix(cheek,pal[1],ease((y-4+line)/3.2)*ease((3.6-z)/5)*0.58)
    orbit:=norm((h-V{4.17,8.15,13.01})/V{3.91,2.89,6.01})
    blaze:=x-0.82-0.29*(13-y)
    snout:=ease((z-11+line)/4.6)*ease((6.38-x+line)/2.6)
    mask:=max(snout,ease((1.4-orbit+line*0.176)*2.11),ease(1.03-blaze+line)*ease((z-7)/4))
    cheek=mix(cheek,pal[1],mask*(0.86+0.32*k))
    brow:=norm((h-V{4.26,10.92,12.34})/V{2.07,1.56,2.32})
    cheek=mix(cheek,mix(pal[0],pal[2],0.17),ease(1.5-brow+line*0.32)*0.78)
    band:=y-4.84+0.24*(z-15)+0.93*line
    cheek=mix(cheek,pal[0]*0.92,0.71*ease(1.47-abs(band)*0.52)*ease((20.4-z)/5)*ease((x-2.64)/2.4))
    cheek=mix(cheek,pal[0],0.35*ease(1.46-abs(x-1.62+line*0.5))*ease((y-9.1)/4)*ease((z-6.2)/6))
    cheek=mix(cheek,DARK*0.58,ease((z-10+line)/4.1)*ease((5.7-y+line)/2.2))
    cheek=mix(cheek,DARK*0.29,ease((z-8.74+line)/3.1)*ease((1.37-y)/1.5))
    wart:=norm((h-V{6.22,2.87,11.06})/V{1.1,0.87,1.14})
    cheek=mix(cheek,pal[1],ease(1.72-wart))
    return cheek*(1+0.25*noise+0.24*grain)
}

// Turn the ear slightly outwards. The concha is recessed between a dark
// rolled margin and a paler antihelix, with guard hairs along both edges.
pinna :: proc(m:^Builder,f:Feature) {
    side:=f32(1) if f.p.x>0 else f32(-1)
    along:=unit(f.q-f.p)
    front:=unit(cross(V{1,0,-0.43*side},along))
    width:=unit(cross(along,front))
    steps:=u32(24+8*m.detail)
    count:=u32(56+8*m.detail)
    state:=u32(4561+m.dna.seed%10000)
    k:=m.dna.traits["head_size"]
    tone:=m.plan.palette[0]
    pole:=vertex(m,f.p,tone,f.joint)
    for i in 1..<steps {
        a:=math.PI*f32(i)/f32(steps)
        t:=0.5-0.5*math.cos(a)
        base:=mix(f.p,f.q,t)
        open:=math.sin(a)*(1.12-0.7*t)
        row:=u32(len(m.points))
        for j in 0..<count {
            b:=2*math.PI*f32(j)/f32(count)
            x,y:=math.cos(b),-math.sin(b)
            outer:=x*side
            edge:=ease((abs(x)-0.74)*4.13)
            inner:=math.exp(-27*(outer+0.52)*(outer+0.52))*ease((0.77-t)*3)
            point:=base+width*(f.r.x*open*(x+side*0.18*(1-t)))
            point+=front*(f.r.y*open*(1.36*x*x+0.38*y-0.63+0.3*inner+0.23*edge))
            point.z-=k*1.47*math.sin(t*math.PI)
            c:=mix(tone,DARK,0.74+0.28*t-0.35*ease((0.32-t)*6))
            if y>0 {
                inside:=mix(V{0.054,0.021,0.014},V{0.37,0.171,0.083},ease(2.33*t-0.25))
                inside=mix(inside,V{0.49,0.342,0.247},inner*0.56)
                c=mix(inside,DARK,max(edge,ease(t*9-7.5)))
            }
            c=mix(c,tone*0.57,ease((0.115-abs(y))*12)*ease((1-t)*5))
            c*=1+0.34*noise3(point*1.54,state)
            idx:=vertex(m,point,c,f.joint)
            next:=row+(j+1)%count
            if i==1 {append(&m.trim,pole,next,idx)}
            else {quad(&m.trim,idx-count,next-count,next,idx)}
        }
    }
    last:=vertex(m,f.q,DARK,f.joint)
    for j in 0..<count {append(&m.trim,last-count+j,last-count+(j+1)%count,last)}
    if m.clay || m.plan.coat!="fur" || m.dna.traits["cover"]==0 {return}
    // Denser pale hair growing inside the cupped opening.
    for i in u32(2)..<steps-2 {
        for j in 0..<count {
            b:=2*math.PI*f32(j)/f32(count)
            x,y:=math.cos(b),-math.sin(b)
            if random_unit(&state)>0.91*m.dna.traits["cover"] {continue}
            v:=pole+1+(i-1)*count+j
            p:=m.points[v]
            n:=unit(width*(x*0.54)+front*(y-0.13))
            flow:=along+width*(-x*0.77)
            hair:=m.colors[v]*1.49
            if y>0 && x*side<0.44 {hair=mix(hair,V{0.53,0.36,0.23},0.31+0.37*random_unit(&state))}
            h:=(0.91+0.81*random_unit(&state)+0.56*y)*k
            bundle(m,p,n,flow,hair,0.119*k,h,0.17*k,0.028*k,int(j%16),m.ids[v],m.weights[v],false)
        }
    }
}
