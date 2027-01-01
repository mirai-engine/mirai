package creatures

import "core:math"

// Each row describes the insertion and tip of one fin ray. Interpolate
// only the tissue between neighbours. Keep the shafts as opaque geometry.
ray_position :: proc(s:Section,t:f32,bow:V)->V {
    return V{s[0],s[1],s[2]}+V{s[3],s[4],s[5]}*t+bow*math.sin(math.PI*t)
}

rayed_fin :: proc(m:^Builder,f:Feature) {
    steps:=u32(9+5*m.detail)
    count:=len(f.sections)-1
    tail:=m.joints[f.joint].name=="caudal"
    side:=f32(-1) if f.p.x<0 else f32(1)
    bow:=V{0,0,0.56}
    if tail {bow={}}
    if abs(f.sections[0][0])>0 {
        side=1 if f.sections[0][0]>0 else -1
        bow={0.93*side,0.36,-0.22}
    }
    pal:=m.plan.palette
    for ray,i in f.sections {
        tip:=ray_position(ray,1,bow)
        root:=ray_position(ray,0,bow)
        middle:=ray_position(ray,0.51,bow)
        ink:=mix(pal[1],pal[0],0.51)
        if tail {ink=mix(pal[1],pal[0],0.27)}
        if i==0 {ink=mix(ink,pal[2],0.19)}
        radius:=ray[6]
        sweep(m,[]Station{
            {root.x,root.y,root.z,radius,radius},
            {middle.x,middle.y,middle.z,radius*0.83,radius*0.84},
            {tip.x,tip.y,tip.z,radius*0.27,radius*0.27},
        },{},white,{1,0,0},ink,f.joint,"fin_ray")
        if i==count {continue}
        next:=f.sections[i+1]
        for k in 0..=steps {
            s:=f32(k)/f32(steps)
            p,q:=ray_position(ray,s,bow),ray_position(next,s,bow)
            for j in 0..=4 {
                u:=f32(j)*0.25
                bend:=math.sin(math.PI*u)
                v:=mix(p,q,u)
                v-=unit(tip-root)*(0.33*bend*s*s*s)
                v.x+=0.069*bend*side
                ink_fraction:=0.17+0.29*s+0.12*bend
                if tail {ink_fraction+=0.14}
                if f.tone==2 {ink_fraction*=0.68}
                c:=mix(mix(pal[0],pal[2],0.43),pal[1],ink_fraction)
                if tail || f.tone==0 {
                    c=mix(c,V{0.021,0.088,0.222},0.36+0.21*ease((s-0.38)*1.8))
                }
                c=mix(c,pal[2],ease((s-0.91)*11.78)*0.37)
                if tail {c=mix(c,V{0.027,0.07,0.15},0.45*ease((s-0.07)*2.18))}
                c*=0.86+0.29*bend+0.047*math.sin(s*93+4*u)
                idx:=vertex(m,v,c,f.joint)
                if k>0 && j>0 {quad(&m.membrane,idx-6,idx-5,idx,idx-1)}
            }
        }
    }
}
