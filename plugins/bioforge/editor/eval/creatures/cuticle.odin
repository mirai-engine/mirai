package creatures

import "core:math"

// The contour is authored on one side, including teeth, notches and
// scallops. Reflect the neighbouring samples at the two midline seams.
border :: proc(edges:[]V,t:f32) -> V {
    end:=len(edges)-1
    u:=min(1,t)*f32(end)
    j:=min(end-1,int(u))
    a,b:=edges[j],edges[j+1]
    prev,next:=b*V{-1,1,1},a*V{-1,1,1}
    if j>0 {prev=edges[j-1]}
    if j+2<=end {next=edges[j+2]}
    return interpolate(prev,a,b,next,u-f32(j))
}

crab_pigment :: proc(m:^Builder,p:V) -> V {
    seed:=u32(m.dna.seed)
    k:=m.dna.traits["pattern"]
    patch:=mottle(p*0.27,seed)
    grit:=noise3(p*2.03,seed+41)
    worn:=noise3(p*0.71,seed+13)*0.69+grit*0.31
    // The dark central patches break up into warm spots on the side lobes.
    amber:=V{0.458,0.263,0.047}
    olive:=V{0.197,0.164,0.044}
    umber:=V{0.043,0.027,0.011}
    marks:=patch*1.18+0.49*worn+0.29*ease((abs(p.x)-5)/8)-0.43*ease((p.z+9)/17)
    c:=mix(olive,umber,ease((0.36-marks)*2.31)*k)
    c=mix(c,amber,ease((marks-0.06)*2.83)*k)
    spots:=ease((worn+patch*0.36-0.34)*5.94)
    c=mix(c,amber*1.51,spots*k)
    c=mix(c,umber*0.47,ease((-worn-0.38)*5.14)*k)
    return c*(1+0.19*grit)
}

plate_point :: proc(m:^Builder,f:Feature,p:V,ring,rise:f32) -> (V,V) {
    q:=p
    top:=ease(rise*5)
    x,z:=abs(q.x)/m.dna.traits["breadth"],(q.z-f.p.z)/m.dna.traits["length"]
    if f.kind=="head_plate" {
        x=abs(q.x)/m.dna.traits["head_size"]
        z=(q.z-f.p.z)/m.dna.traits["head_size"]
    }
    seed:=u32(m.dna.seed)
    d:=mottle(q*0.86,seed)
    grain:=noise3(q*2.74,seed+13)
    lip:=math.exp(-251*(ring-0.97)*(ring-0.97))*top
    c:=V{0.012,0.01,0.009}
    scale:=ease((1.02-ring)*6)*top
    switch f.kind {
    case "elytra":
        groove:=math.exp(-x*x*11.9)
        flare:=math.exp(-0.81*(x-4.8)*(x-4.8))*0.39
        ridge:=0.44+0.39*math.cos(4.09*x-0.062*z+0.13*d)
        q.y+=scale*(flare-0.83*groove+0.073*ridge+0.054*d)
        c=mix(V{0.042,0.013,0.009},m.plan.palette[0],0.68+0.26*d+0.11*grain)
        c*=0.86+0.16*ridge
        c=mix(c,V{0.011,0.005,0.004},ease((0.46-x)*3.2)+ease((ring-0.94)*19.2)*0.54)
    case "pronotum","head_plate":
        cranium:=f.kind=="head_plate"
        seam:=math.exp(-0.87*x*x)
        q.y+=top*(0.19*lip+0.069*d+(0.071*math.cos(0.71*x)-0.12*seam)*scale)
        if cranium {
            q.y+=scale*(0.66*ease((x-5.66)/3.1)-0.78*ease((z-1.23)/2.83))
        }
        c=mix(m.plan.palette[1],V{0.073,0.06,0.046},0.16+0.23*d+0.12*grain+0.17*lip)
        c=mix(c,m.plan.palette[2],0.17*ease((ring-0.983)*53)*top)
    case "carapace":
        // Raised cardiac, gastric and branchial lobes with a shallow
        // cervical furrow and an undercut at the dentate margin.
        cleft:=z+3.87-0.053*x*x
        branch:=x-6.11-0.22*z+1.23*math.sin(0.49*z)
        groove:=math.exp(-0.73*cleft*cleft)+0.65*math.exp(-0.65*branch*branch)
        q.y+=scale*(0.37*math.cos(x*0.56+0.13*z)-0.56*groove+0.084*d+0.06*grain)
        q.y+=0.43*lip
        c=crab_pigment(m,q)*(1-0.29*groove*scale+0.21*lip)
        c=mix(V{0.31,0.141,0.039},c,ease((rise+0.44)*2.57))
    }
    return q,c*(0.72+0.31*top+0.085*grain)
}

shell_plate :: proc(m:^Builder,f:Feature) {
    crab:=f.kind=="carapace"
    count:=u32((len(f.rim)-1)*(7+2*m.detail)*2)
    rings:=48+20*m.detail
    if crab {rings*=2}
    // Parameterize the interior by an ellipse, expanding into the actual
    // outline near the edge. Otherwise the teeth and the corners of the
    // pronotum continue as spurious straight ridges across the whole plate.
    width,depth:=f32(0),f32(0)
    for e in f.rim {
        width=max(width,abs(e.x))
        depth=max(depth,abs(e.z-f.p.z))
    }
    width*=0.93
    depth*=0.92
    base:=vertex(m,f.p-V{0,f.r.z,0},m.plan.palette[1],f.joint)
    m.uv[base]={f.p.x/13,f.p.z/18}
    for i in 1..<rings {
        theta:=math.PI*f32(i)/f32(rings)
        r:=math.sin(theta)
        a:= -math.cos(theta)
        row:=u32(len(m.points))
        for j in 0..<count {
            t:=2*f32(j)/f32(count)
            edge:=border(f.rim,t if t<=1 else 2-t)
            if t>1 {edge.x= -edge.x}
            delta:=edge-f.p
            lateral,along:=delta.x/width,delta.z/depth
            ratio:=min(1.085,1/math.sqrt(lateral*lateral+along*along))
            u:=r*(ratio+(1-ratio)*ease((r-0.43)/0.57))
            p:=mix(f.p,edge,u)
            p.y=f.p.y+delta.y*(r*r*r*r*r*r*r*r)+a*(f.r.y if a>=0 else f.r.z)
            pos,c:=plate_point(m,f,p,r,a)
            idx:=vertex(m,pos,c,f.joint)
            m.uv[idx]={p.x/13,p.z/18}
            next:=row+(j+1)%count
            if i==1 {append(&m.armour,base,next,idx)}
            else {quad(&m.armour,idx-count,next-count,next,idx)}
        }
    }
    pos,c:=plate_point(m,f,f.p+V{0,f.r.y,0},0,1)
    pole:=vertex(m,pos,c,f.joint)
    m.uv[pole]={pos.x/13,pos.z/18}
    for j in 0..<count {append(&m.armour,pole-count+j,pole-count+(j+1)%count,pole)}
}

// Distance to the visible sutures on the underside, in body coordinates.
// The crab's folded triangular abdomen covers the middle of the sternum.
// On the beetle, transverse sternites curve around the rear of the abdomen.
ventral_suture :: proc(id:string,x,z:f32)->f32 {
    if id=="beetle" {
        basal:=min(abs(z-14.91+0.023*x*x),abs(z-5.04-0.052*x*x),abs(z+1.73-0.071*x*x))
        if z>0 {return basal}
        edge:=abs(x-8.64+0.019*(z+10)*(z+10))
        gap:=min(basal,edge)
        u:=z-0.034*x*x
        for line in ([?]f32{-7.1,-11.22,-15.27,-19.36,-23.21}) {gap=min(gap,abs(u-line))}
        return gap
    }
    edge:=x-1.21+0.411*(z-4.7)
    notch:=z-4.64+0.54*x*x
    d:=abs(max(edge,notch))
    if edge<0 && notch<0 {
        u:=z-0.021*x*x
        return min(d,abs(u-1.27),abs(u+2.49),abs(u+9.17),abs(u+12.71))
    }
    front:=abs(z-9.47-0.39*x)
    d=min(d,front,abs(z-13.32-0.13*x),abs(x-12.42+0.021*z*z))
    return min(d,abs(z+0.67-0.44*x),abs(z+5.34-0.28*x),abs(z+11.41-0.41*x))
}

ventral_tint :: proc(m:^Builder,p,n,c:V)->V {
    x:=abs(p.x)/m.dna.traits["breadth"]
    z:=p.z/m.dna.traits["length"]
    amount:=ease(-1.7*n.y)*ease((11.54-p.y)/3.6)
    if amount==0 {return c}
    joint:=ventral_suture(m.plan.id,x,z)
    grain:=noise3(p*1.41,u32(m.dna.seed))
    dark:=V{0.029,0.014,0.006}
    base:=V{0.593,0.403,0.163}
    if m.plan.id=="beetle" {
        base=mix(V{0.027,0.014,0.008},DARK*0.68,ease((z+6)/7))
        dark=DARK*0.16
    }
    base*=0.91+0.13*grain+0.16*mottle(p*0.61,37)
    seam:=ease((0.72-joint+0.19*grain)*1.63)
    return mix(c,mix(base,dark,seam*0.93),amount)
}
