package creatures

import "core:math"

// Sweep oval sections along a curve. The supplied transverse direction
// fixes the roll, so the jaw, a hooked claw or a spine has a predictable
// dorsal surface even when the centreline changes direction.
Station :: [5]f32 // centre and two radii

interpolate :: proc(a,b,c,d:$T,t:f32) -> T {
    return b+((c-a)+((2*a-5*b+4*c-d)+(3*(b-c)+d-a)*t)*t)*(0.5*t)
}

path_point :: proc(path:[]Station,t:f32) -> Station {
    last:=len(path)-1
    x:=clamp(t,0,1)*f32(last)
    j:=min(int(x),last-1)
    return interpolate(path[max(0,j-1)],path[j],path[j+1],path[min(last,j+2)],x-f32(j))
}

xyz :: proc(a:Station) -> V {return {a[0],a[1],a[2]}}

sweep :: proc(m:^Builder,path:[]Station,origin,scale,axis,color:V,joint:int,kind:string,precision:=1) {
    sides:=u32((8+4*m.detail)*precision)
    steps:=(len(path)-1)*(3+m.detail)*precision
    first:=vertex(m,origin+xyz(path[0])*scale,color,joint)
    for i in 0..=steps {
        t:=f32(i)/f32(steps)
        r:=path_point(path,t)
        along:=unit(xyz(path_point(path,t+0.002))-xyz(path_point(path,t-0.002)))
        v:=unit(cross(along,axis))
        if norm(v)<0.9 {v=unit(cross(along,V{0,0,1}))}
        u:=cross(v,along)
        row:=u32(len(m.points))
        for j in 0..<sides {
            a:=2*math.PI*f32(j)/f32(sides)
            x,y:=math.cos(a),math.sin(a)
            if scale.x*scale.y*scale.z<0 {x= -x}
            w,h:=x*max(0.009,r[3]),y*max(0.009,r[4])
            c:=color
            switch kind {
            case "chin":
                c=mix(V{0.011,0.008,0.008},V{0.068,0.061,0.05},ease(-y*1.3)*ease(t*2.7))
                c=mix(c,V{0.072,0.021,0.026},ease((y-0.21)*2.7))
                c*=0.64+0.36*ease((t-0.08)*2.3)
                h+=0.09*math.sin(11*t)*x*x
            case "flew":
                // A changing section produces cheek pads and an inner fold
                // without placing a cylindrical strip along the jawline.
                fold:=math.exp(-47*(y+0.71)*(y+0.71))*ease((0.91-t)*5.7)
                h-=(0.49*x*x+0.16*fold)*ease(-y*2.6)
                w*=1-0.051*fold
                ripple:=noise3((xyz(r)+u*w+v*h)*2.73,67)
                c=mix(V{0.013,0.009,0.011},DARK*0.19,ease(0.24-y))
                c=mix(c,V{0.051,0.019,0.021},ease((-y-0.73)*3)*ease(1-t))
                c*=0.91+0.37*ripple+0.24*fold
            case "gum":
                c=mix(V{0.008,0.006,0.007},V{0.119,0.037,0.042},ease(-y-0.22)*ease(1.4-t))
                c*=0.64+0.22*math.sin(t*33)+0.11*math.sin(t*79)
            case "tongue":
                furrow:=math.exp(-44*x*x)
                h+=0.14*math.sin(math.PI*t)*(2.4*x*x-0.95)*ease(y*3)
                h-=0.112*furrow*ease(y*4)*ease((1-t)*5)
                c=mix(V{0.12,0.016,0.026},V{0.72,0.222,0.269},ease((t-0.11)*1.69))
                c*=0.73+0.28*y+0.09*noise3((xyz(r)+u*w+v*h)*2.87,94)-0.17*furrow
            case "tarsus":
                ankle:=math.sin(4*math.PI*t+0.43)
                w*=1.09+0.22*ankle
                h*=1.19+0.26*ankle
                c*=0.82+0.35*ankle+0.25*x
            case "limb":
                band:=math.exp(-671*(t-0.762)*(t-0.762))
                flutes:=math.cos(5*a+0.39*math.sin(6.23*t))
                c*=0.67+0.22*x+0.19*flutes+0.41*band
                if m.dna.parts["limbs"]=="crab" {
                    point:=xyz(r)+u*w+v*h
                    speckle:=mottle(point*0.68,27)
                    mark:=noise3(point*0.73,72)
                    c=mix(c,m.plan.palette[1],ease((speckle-0.18)*6.19)*0.87)
                    c=mix(c,V{0.014,0.012,0.009},ease((mark-0.46)*4.91))
                    c=mix(c,V{0.177,0.113,0.019},ease((abs(t-0.49)-0.237)*8.56)*0.65)
                    c=mix(c,V{0.73,0.54,0.261},ease(-x*1.31)*0.72)
                    c*=0.92+0.32*math.sin(3.14*t)+0.17*speckle
                }
                w*=1+0.094*band+0.039*flutes
            case "chitin":
                groove:=math.exp(-54*(x-0.47)*(x-0.47))*ease((t-0.14)*3.14)
                c*=0.73+0.44*x+0.13*math.cos(5*a)+0.09*math.sin(22*t+9*a)-0.23*groove
                w*=1-0.15*groove
                c=mix(c,DARK,0.72*ease((t-0.63)*2.83))
            case "chela","dactyl":
                point:=xyz(r)+u*w+v*h
                fleck:=mottle(point*0.77,14)
                c*=1.04+0.53*fleck+0.14*math.cos(3*a)
                c=mix(c,V{0.042,0.051,0.026},ease((x-0.26)*1.71)*0.76)
                c=mix(c,V{0.72,0.491,0.184},ease(-x)*0.78)
                c=mix(c,DARK*0.43,ease((noise3(point*0.92,73)-0.41)*6.76))
                finger:=ease((t-0.463+0.068*fleck)*7.94)
                if kind=="dactyl" {finger=1}
                grey:=mix(V{0.062,0.116,0.119},V{0.49,0.47,0.358},ease(-x+0.41))
                if kind=="chela" {grey=mix(grey,V{0.511,0.432,0.311},ease(x+0.32))}
                c=mix(c,grey*(0.81+0.14*math.cos(6*a)+0.12*fleck),finger)
                c=mix(c,V{0.079,0.026,0.011},ease((t-0.811+0.071*fleck)*5.67))
            case "scale":
                ridge:=math.sin(24*t-0.38*x*x)
                h*=1+0.072*ridge
                c*=0.83+0.19*y-0.27*ease(-ridge*2-0.65)
            case "talon":
                c=mix(color,DARK,ease(1.7*t)*0.84)
                c*=1.16+0.24*math.cos(a*6)-0.44*ease((1-t*6))
            case "enamel":
                c=mix(V{0.236,0.144,0.06},V{0.84,0.71,0.51},ease(t*2.11))
            }
            p:=origin+(xyz(r)+u*w+v*h)*scale
            idx:=vertex(m,p,c,joint)
            next:=row+(j+1)%sides
            if i==0 {append(&m.trim,first,next,idx)}
            else {quad(&m.trim,idx-sides,next-sides,next,idx)}
        }
    }
    pole:=vertex(m,origin+xyz(path[len(path)-1])*scale,color,joint)
    for j in 0..<sides {append(&m.trim,pole-sides+j,pole-sides+(j+1)%sides,pole)}
}
