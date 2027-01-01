package creatures

import "core:math"

// Fair the centerline, chord and thickness independently through authored
// cross sections. End tangents follow the first and last segment.
section :: proc(rows:[]Section,t:f32) -> Section {
    x:=clamp(t,0,1)*f32(len(rows)-1)
    i:=min(int(x),len(rows)-2)
    u:=x-f32(i)
    a,b:=rows[i],rows[i+1]
    prev,next:=a*2-b,b*2-a
    if i>0 {prev=rows[i-1]}
    if i+2<len(rows) {next=rows[i+2]}
    return a+(b-prev+(prev*2-a*5+b*4-next+(a*3-prev-b*3+next)*u)*u)*(0.5*u)
}

center_of :: proc(s:Section)->V {return {s[0],s[1],s[2]}}

fin :: proc(m:^Builder,f:Feature,color:V) {
    rings:=68+32*m.detail
    count:=u32(24+8*m.detail)
    first:=vertex(m,center_of(f.sections[0]),color,f.joint)
    for i in 0..=rings {
        t:=f32(i)/f32(rings)
        s:=section(f.sections,t)
        center:=center_of(s)
        chord:=V{s[3],s[4],s[5]}
        axis:=center_of(section(f.sections,t+0.006))-center_of(section(f.sections,t-0.006))
        normal:=unit(cross(axis,chord))
        row:=u32(len(m.points))
        for j in 0..<count {
            theta:=2*math.PI*f32(j)/f32(count)
            x,y:=math.cos(theta),math.sin(theta)
            thickness:=max(s[6],0.018)*y*(1+0.33*x)
            c:=color
            p:=center+chord*x
            wave:=0.61*math.sin(63.1*t)+0.27*math.sin(101*t+0.56)+0.16*math.sin(171*t)
            if f.kind=="flipper" {
                // The leading edge is scalloped. Both the pigment and
                // thickness grade from a dark shoulder toward a pale tip.
                rib:=math.pow(max(0,x),3)*wave*ease((t-0.134)*5.31)
                p+=unit(chord)*(rib*0.93)
                thickness*=1+0.18*wave*x*x
                patches:=mottle(p*0.52,u32(m.dna.seed))
                light:=ease((t-0.216)*2.66+0.33*x+0.09*wave+0.59*patches-0.29*normal.y*y)*ease((t-0.12)*4.04)
                c=mix(mix(m.plan.palette[1],m.plan.palette[0],0.21+0.21*patches),m.plan.palette[2],light)
                c=mix(c,m.plan.palette[1],0.43*ease((-patches-0.31)*3.61))
            } else if f.kind=="fluke" {
                notch:=math.pow(max(0,-x),5)
                p+=unit(chord)*(notch*wave*0.54)
                under:=max(0,-y*normal.y)
                freckles:=mottle(p*0.47,u32(m.dna.seed)+19)
                white_patch:=ease((0.91-t)*2.94+0.61*wave+1.64*freckles)
                c=mix(c,m.plan.palette[2],under*white_patch)
                c=mix(c,m.plan.palette[3],0.14*ease((freckles-0.23)*4.7))
            }
            c*=0.86+0.12*x+0.091*wave
            p+=normal*thickness
            idx:=vertex(m,p,c,f.joint)
            next:=row+(j+1)%count
            if i==0 {append(&m.trim,first,next,idx)}
            else {quad(&m.trim,idx-count,next-count,next,idx)}
        }
    }
    last:=vertex(m,center_of(f.sections[len(f.sections)-1]),color,f.joint)
    for j in 0..<count {append(&m.trim,last-count+j,last-count+(j+1)%count,last)}
}
