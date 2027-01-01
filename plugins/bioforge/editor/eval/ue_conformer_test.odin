package eval

// Adapted from Epic Games' SnapConformerRigidTests and WrapConformerFarFieldTests.
// Copyright Epic Games, Inc. All Rights Reserved. Unreal Engine EULA applies.
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "core:time"

ue_turn :: proc(p,axis:V3,degrees:f32) -> V3 {
    a:=unit(axis)
    angle:=degrees*(math.PI/180)
    s,c:=math.sin(angle),math.cos(angle)
    return p*c+s*linalg.cross(a,p)+(1-c)*linalg.dot(a,p)*a
}

@(test)
ue_far_field :: proc(t:^testing.T) {
    src,dst:[64]V3
    weights:[64]f32
    seed:=u32(1234)
    axis,shift:=V3{0.3,-0.5,0.8},V3{0.04,-0.025,0.07}
    for kind in 0..<3 {
        for &p,i in src {
            for &x in p {
                seed=seed*196314165+907633515
                x=f32(seed&0x7fffff)/8388608*0.2-0.1
            }
            if kind==2 {p.z=0}
            p.z+=1.6
            dst[i]=ue_turn(p,axis,35)+shift
            weights[i]=1
            if kind==1 && i%4==0 {dst[i]+=V3{0.5,-0.8,0.3};weights[i]=0}
        }
        fit,ok:=rigid_fit(src[:],dst[:],weights[:])
        testing.expect(t,ok)
        for p,i in src {
            if weights[i]>0 {testing.expect(t,linalg.length(rigid_point(&fit,p)-dst[i])<1e-5)}
        }
        off:=V3{0.01,0.02,1.7}
        testing.expect(t,linalg.length(rigid_point(&fit,off)-ue_turn(off,axis,35)-shift)<1e-5)
    }
    for i in 0..<8 {src[i]=V3{0.02,-0.01,0.005}*f32(i)+V3{0,0,1.6}}
    for n in ([]int{2,3,8}) {
        _,ok:=rigid_fit(src[:n],src[:n],weights[:n])
        testing.expect(t,!ok)
    }
    src[1],src[2]=src[0],src[0]
    _,same:=rigid_fit(src[:3],src[:3],weights[:3])
    _,mismatch:=rigid_fit(src[:],dst[:],weights[:3])
    testing.expect(t,!same && !mismatch)
}

@(test)
ue_wrap_weights_and_corners :: proc(t:^testing.T) {
    a:=context.allocator
    src:=[]V3{{0,0,0},{1,0,0},{0,1,0}}
    dst:=[]V3{{0,0,0},{2,0,0},{0,1,0}}
    tris:=[]Tri{{0,0,0},{0,1,2}}
    cloth:=[]V3{{0.2,0.3,0.01},{0.5,0.2,0.03},{0.2,0.3,0.01}}
    wrap,e:=ue_wrap_bind(src,tris,cloth,a)
    if !testing.expect(t,e==.None) {return}
    defer ue_wrap_destroy(&wrap)
    out:[3]V3
    corners:[5]V3
    ids:=[]u32{0,1,2,1,0}
    for d in ([]f32{0,0.01,0.03,0.1}) {
        testing.expect(t,ue_wrap_eval(&wrap,src,dst,cloth,out[:],d,d)==.None)
        testing.expect(t,out[0]==out[2])
        testing.expect(t,ue_corners(out[:],corners[:],ids,false)==.None)
        testing.expect(t,corners[0]==corners[4] && corners[1]==corners[3])
        testing.expect(t,ue_corners(out[:],corners[:],ids,true)==.None)
    }
    testing.expect(t,ue_wrap_eval(&wrap,src,dst,cloth,out[:],0.02,0.02)==.None)
    fit,ok:=rigid_fit(src,dst,wrap.weights)
    testing.expect(t,ok && out[1]==rigid_point(&fit,cloth[1]))
    testing.expect(t,linalg.length(out[0]-V3{0.4,0.3,0.01})<1e-6)
    previous:=f32(1)
    for i in 0..=40 {
        b:=Wrap_Binding{tri={0,1,2},bary={0,1,0},distance=f32(i)/10}
        weight:=wrap_point(b,src,{},1,3).x
        testing.expect(t,weight<=previous)
        if i<=10 {testing.expect(t,weight==1)}
        if i==20 {testing.expect(t,abs(weight-0.5)<1e-5)}
        if i>=30 {testing.expect(t,weight==0)}
        previous=weight
    }
    testing.expect(t,ue_corners(out[:],corners[:],[]u32{0,1,2,3,4},false)==.Invalid_Geometry)
    cloth[0].z=-0.01
    hidden:[1]bool
    testing.expect(t,ue_clearance(src,tris[1:],cloth,[]bool{true,true,true},hidden[:],
                                  0.002,a)==.None)
    testing.expect(t,hidden[0] && cloth[0].z>=0.002)
    _,invalid:=ue_wrap_bind(src,[]Tri{{0,1,3}},cloth,a)
    testing.expect(t,invalid==.Invalid_Geometry)
    _,oom:=ue_wrap_bind(src,tris,cloth,mem.nil_allocator())
    testing.expect(t,oom==.Out_Of_Memory)
}

UE_Lid :: struct {
    face:[231]V3,tri:[400]Tri,
    lash:[60]V3,quads:[84]Tri,
    starts:[16]int,
    vertices,faces,cards:int,
}

ue_lid :: proc(strip:bool) -> (s:UE_Lid) {
    for &p,i in s.face {
        x,z:=f32(i%21-10)*0.2,f32(i/21-5)*0.2
        p=V3{x,0.4*math.cos(x*0.6)*math.cos(z*0.8),z}*0.01
        if i%21<20 && i/21<10 {
            j,k:=u32(i),2*(i/21*20+i%21)
            s.tri[k],s.tri[k+1]={j,j+1,j+22},{j,j+22,j+21}
        }
    }
    offsets:=[4]V3{{},{0,0.0025,0.0005},{0,0.005,0.002},{0,0.0065,0.0045}}
    s.cards=strip ? 15 : 7
    for card in 0..<s.cards {
        s.starts[card]=s.vertices
        col:=strip ? 3+card : 4+2*card
        for delta,row in offsets {
            first:=u32(s.vertices)
            for k in 0..<(strip ? 1 : 2) {
                p:=s.face[105+col+k]+delta
                if !strip && card==6 {p+=V3{0,0.0005,0.0002}}
                s.lash[s.vertices]=p
                s.vertices+=1
            }
            if strip && card>0 && row>0 {
                s.quads[s.faces]={first-5,first-1,first}
                s.quads[s.faces+1]={first-5,first,first-4}
                s.faces+=2
            } else if !strip && row>0 {
                s.quads[s.faces]={first-2,first-1,first+1}
                s.quads[s.faces+1]={first-2,first+1,first}
                s.faces+=2
                if card==2 && row==2 {
                    s.lash[first+2],s.lash[first+3]=s.lash[first],s.lash[first+1]
                    s.vertices+=2
                }
            }
        }
    }
    s.starts[s.cards]=s.vertices
    return
}

ue_lid_edit :: proc(p:V3,kind:int) -> V3 {
    pivot,shift:=V3{0.005,-0.01,0.02},V3{0.015,-0.02,0.03}
    switch kind {
    case 1:return p+shift
    case 2:return ue_turn(p-pivot,{0.3,1,0.2},35)+pivot+shift
    case 3:
        axis:=V3{0,0,-0.006}
        if p.z>=-0.006001 {return ue_turn(p-axis,{1,0,0},25)+axis}
    case 4:return ue_turn(p,{1,0,0},1200*p.x)+V3{0,0,15*p.z*p.z}
    case 5:return p*V3{1.45,0.6,1.2}
    }
    return p
}

@(test)
ue_snap_cards_and_strip :: proc(t:^testing.T) {
    a:=context.allocator
    for strip in ([]bool{false,true}) {
        s:=ue_lid(strip)
        pos,faces:=s.lash[:s.vertices],s.quads[:s.faces]
        driver:[231]V3
        result,legacy:[60]V3
        out:=result[:s.vertices]
        for kind in 0..<6 {
            if strip && kind==5 {continue}
            for p,i in s.face {driver[i]=ue_lid_edit(p,kind)}
            frames:[15]Rigid_Fit
            stats,e:=ue_snap(s.face[:],driver[:],s.tri[:],pos,faces,out,a,kind==5,frames[:])
            if !testing.expect(t,e==.None) {return}
            if strip {
                testing.expect(t,stats==UE_Snap_Stats{1,1,1,15})
            } else {
                testing.expect(t,stats==UE_Snap_Stats{7,7,0,7})
                testing.expect(t,out[20]==out[22] && out[21]==out[23])
            }
            if kind<=3 {
                for p,i in pos {
                    tolerance:=kind==0 ? f32(1e-7) : f32(1e-5)
                    testing.expect(t,linalg.length(out[i]-ue_lid_edit(p,kind))<tolerance)
                }
            }
            if kind==3 || kind==4 {
                old,err:=ue_snap(s.face[:],driver[:],nil,pos,nil,legacy[:s.vertices],a)
                testing.expect(t,err==.None && old.rigid==0)
                for p,i in pos {
                    best:=f32(1)
                    expected:V3
                    for q in pos {
                        for v,j in s.face {
                            if q!=v {continue}
                            d:=linalg.length(p-q)
                            if d<best {best=d;expected=p+(driver[j]-q)}
                        }
                    }
                    testing.expect(t,linalg.length(legacy[i]-expected)<1e-7)
                }
                testing.expect(t,linalg.length(out[3]-legacy[3])>0.0001)
            }
            for card in 0..<s.cards {
                first,last:=s.starts[card],s.starts[card+1]
                if kind!=5 && (strip || card!=6) {
                    col:=strip ? 3+card : 4+2*card
                    testing.expect(t,out[first]==driver[105+col])
                }
                if kind==4 {
                    tip:=strip ? last-1 : last-2
                    base:=strip ? first : last-4
                    best:=f32(1e9)
                    frame:=0
                    for fit,k in frames[:stats.frames] {
                        d:=linalg.length(fit.source-pos[first])
                        if d<best {best,frame=d,k}
                    }
                    fit:=&frames[frame]
                    expected:=rigid_point(fit,pos[tip])
                    d:=unit(expected-rigid_point(fit,pos[base]))
                    actual:=unit(out[tip]-out[base])
                    tolerance:=strip ? f32(1) : f32(0.05)
                    testing.expect(t,linalg.dot(d,actual)>=math.cos(tolerance*math.PI/180))
                    if strip {testing.expect(t,linalg.length(out[tip]-expected)<0.0002)}
                }
                skip:=strip || kind==5 || card==6 ? 0 : 2
                for i in first+skip..<last {
                    for j in i+1..<last {
                        before:=linalg.length(pos[i]-pos[j])
                        after:=linalg.length(out[i]-out[j])
                        testing.expect(t,abs(before-after)<1e-6)
                    }
                }
            }
        }
        _,short:=ue_snap(s.face[:],driver[:50],s.tri[:],pos,faces,out,a)
        testing.expect(t,short==.Invalid_Model)
        _,empty:=ue_snap(s.face[:],driver[:],s.tri[:],pos[2:4],nil,out[:2],a)
        testing.expect(t,empty==.Invalid_Target)
    }
}

@(test)
ue_rig_morph_asymmetric :: proc(t:^testing.T) {
    src,dst:[98]V3
    mask:[98]f32
    count:=0
    for stride in ([]int{4,1}) {
        for z:=0;z<=4;z+=stride {
            for y:=0;y<=4;y+=stride {
                for x:=0;x<=4;x+=stride {
                    rim:=int(x%4==0)+int(y%4==0)+int(z%4==0)
                    if rim==0 || (stride==1 && rim==3) {continue}
                    src[count]=V3{f32(x-2),f32(y-2),f32(z-2)}*0.05
                    count+=1
                }
            }
        }
    }
    for p,i in src {
        dst[i]=p+V3{0.005+0.03*p.x,0.002,0.001}
        mask[i]=1
    }
    joints:=[5]UE_Joint{{rest={-0.04,0.02,0}},{rest={0.04,0.02,0}},
                         {rest={0,-0.06,0}},{rest={0,0.09,0}},{inactive=true}}
    out:[5]V3
    for grid in ([]int{2,3,4}) {
        // Eight corner samples alone underconstrain the internal nodes of finer grids.
        testing.expect(t,ue_rig_morph(src[:8],dst[:8],mask[:8],joints[:],out[:],grid,
                                       context.allocator)==.None)
        testing.expect(t,out[0].x-joints[0].rest.x<out[1].x-joints[1].rest.x)
        testing.expect(t,abs(out[2].x-0.005)<1e-6)
        testing.expect(t,ue_rig_morph(src[:],dst[:],mask[:],joints[:],out[:],grid,
                                       context.allocator)==.None)
        for j,i in joints[:4] {
            expected:=j.rest+V3{0.005+0.03*j.rest.x,0.002,0.001}
            testing.expect(t,linalg.length(out[i]-expected)<0.0005)
        }
        testing.expect(t,out[4]=={})
    }
    for &p,i in dst {p=src[i]*1.1+V3{0.01,0.02,0.03}}
    for &j in joints[:3] {j.source,j.target,j.weights=src[:],dst[:],mask[:]}
    testing.expect(t,ue_rig_morph(src[:],dst[:],mask[:],joints[:],out[:],3,
                                   context.allocator)==.None)
    for j,i in joints[:3] {
        testing.expect(t,linalg.length(out[i]-1.1*j.rest-V3{0.01,0.02,0.03})<1e-6)
    }
}

@(test)
ue_nrr_patch :: proc(t:^testing.T) {
    src:[49]V3
    dst:[81]V3
    faces:[72]Tri
    tris:[128]Tri
    for n in ([]int{7,9}) {
        points:=n==7 ? src[:] : dst[:]
        triangles:=n==7 ? faces[:] : tris[:]
        for &p,i in points {
            x,y:=f32(i%n)/f32(n-1)-0.5,f32(i/n)/f32(n-1)-0.5
            p={0.1*x,0.1*y,0}
            if n==9 {p.z=0.004+0.005*(1-4*x*x)*(1-4*y*y)}
            if i%n==n-1 || i/n==n-1 {continue}
            j:=2*((i/n)*(n-1)+i%n)
            b,c,d:=u32(i+1),u32(i+n),u32(i+n+1)
            if n==7 {triangles[j],triangles[j+1]={u32(i),b,c},{b,d,c}}
            else {triangles[j],triangles[j+1]={u32(i),b,d},{u32(i),d,c}}
        }
    }
    pins:=[]UE_Pin{{0,dst[0],100},{6,dst[8],100},{42,dst[72],100},{48,dst[80],100}}
    out:[49]V3
    a:=context.allocator
    testing.expect(t,ue_nrr(src[:],faces[:],dst[:],tris[:],pins,out[:],a)==.None)
    s,e:=ue_surface(dst[:],tris[:],a)
    if !testing.expect(t,e==.None) {return}
    defer ue_release(&s,a)
    for p in out {
        b,ok:=wrap_bind(&s,p)
        testing.expect(t,ok && b.distance<0.001)
    }
    for pin in pins {testing.expect(t,linalg.length(out[pin.vertex]-pin.target)<1e-5)}
    for &f in tris {f.y,f.z=f.z,f.y}
    testing.expect(t,ue_nrr(src[:],faces[:],dst[:],tris[:],nil,out[:],a)==.Invalid_Target)
}

@(test)
ue_pca_identities :: proc(t:^testing.T) {
    a:=context.allocator
    shapes:=[3][7]V3{}
    masks:[7]UE_Mask
    for r in UE_Region {masks[int(r)][r]=1}
    masks[6][.Eyes],masks[6][.Nose]=0.25,0.75
    for &shape,i in shapes {
        for &p,k in shape {p=V3{f32(k),f32(i*i),f32(i*k)}*0.01}
    }
    samples:=[][]V3{shapes[0][:],shapes[1][:],shapes[2][:]}
    model,e:=ue_pca_build(samples,masks[:],2,a)
    if !testing.expect(t,e==.None) {return}
    defer ue_pca_destroy(&model)
    out,again:[7]V3
    input:[UE_Region][]f32
    one:[3][3]f32
    for shape,i in samples {
        one[i][i]=1
        for &w in input {w=one[i][:]}
        testing.expect(t,ue_pca_eval(&model,input,out[:])==.None)
        for p,k in shape {testing.expect(t,linalg.length(p-out[k])<1e-6)}
    }
    input[.Eyes],input[.Nose]=one[0][:],one[1][:]
    testing.expect(t,ue_pca_eval(&model,input,out[:])==.None)
    testing.expect(t,linalg.length(out[6]-0.25*shapes[0][6]-0.75*shapes[1][6])<1e-6)
    testing.expect(t,ue_pca_eval(&model,input,again[:])==.None && again==out)
}

@(test)
ue_eye_center :: proc(t:^testing.T) {
    eye:[17*32]V3
    faces:[16*32*2]Tri
    center:=V3{0.031,0.014,0.04}
    for &p,i in eye {
        u,v:=f32(i%32)*math.TAU/32,f32(i/32)*math.PI/16
        p=center+0.012*V3{math.cos(u)*math.sin(v),math.sin(u)*math.sin(v),math.cos(v)}
        if i/32==16 {continue}
        j,k:=u32(i),u32(i/32*32+(i+1)%32)
        faces[2*i],faces[2*i+1]={j,k,j+32},{k,k+32,j+32}
    }
    joints:=[]UE_Joint{
        {rest=center+V3{0.002,-0.001,0},target=eye[:],target_faces=faces[:]},
        {rest={0,0.1,0},copy_delta=true,driver=0},
    }
    out:[2]V3
    testing.expect(t,ue_rig_morph(eye[32:35],eye[32:35],[]f32{1,1,1},joints,out[:],2,
                                   context.allocator)==.None)
    testing.expect(t,linalg.length(out[0]-center)<0.0001)
    testing.expect(t,linalg.length(out[1]-joints[1].rest-out[0]+joints[0].rest)<1e-6)
}

@(test)
ue_pca_sparse_evaluation :: proc(t:^testing.T) {
    // A disjoint six-region mask with 12k vertices and seven retained modes.
    a:=context.allocator
    n :: 12000
    masks:=make([]UE_Mask,n,a)
    defer delete(masks,a)
    data:=make([]V3,8*n,a)
    defer delete(data,a)
    shapes:[8][]V3
    input:[UE_Region][]f32
    weights:=[8]f32{0.5,0.25,0,0.25,0,0,0,0}
    for &w in input {w=weights[:]}
    for &mask,k in masks {mask[UE_Region(k%6)]=1}
    for &s,i in shapes {
        s=data[i*n:][:n]
        for &p,k in s {
            p={0.001*f32(k%50),0.001*f32(k/50),0.01*math.sin(f32(k*(i+1)))}
        }
    }
    model,e:=ue_pca_build(shapes[:],masks,7,a)
    if !testing.expect(t,e==.None) {return}
    defer ue_pca_destroy(&model)
    for part in model.parts {testing.expect(t,part.rank==7)}
    out:=make([]V3,n,a)
    defer delete(out,a)
    _=ue_pca_eval(&model,input,out)
    best:=time.Duration(max(i64))
    for _ in 0..<8 {
        start:=time.tick_now()
        testing.expect(t,ue_pca_eval(&model,input,out)==.None)
        d:=time.tick_since(start)
        if d<best {best=d}
    }
    testing.expect(t,best<5*time.Millisecond)
    for p,i in out {
        expected:=0.5*shapes[0][i]+0.25*(shapes[1][i]+shapes[3][i])
        testing.expect(t,linalg.length(p-expected)<1e-6)
    }
}

@(test)
ue_invalid_inputs :: proc(t:^testing.T) {
    src:=[]V3{{0,0,0},{1,0,0},{0,1,0}}
    tris:=[]Tri{{0,1,2}}
    out:[3]V3
    a:=mem.nil_allocator()
    _,snap:=ue_snap(src,src,tris,src,tris,out[:],a)
    testing.expect(t,snap==.Out_Of_Memory)
    testing.expect(t,ue_nrr(src,tris,src,tris,nil,out[:],a)==.Out_Of_Memory)
    joint:=[]UE_Joint{{rest={0.1,0.1,0}}}
    testing.expect(t,ue_rig_morph(src,src,[]f32{1,1,1},joint,out[:1],3,a)==.Out_Of_Memory)
    masks:[3]UE_Mask
    for &mask in masks {mask[.Jaw]=1}
    samples:=[][]V3{src,src}
    for capacity in ([]int{16,64,100,128}) {
        buffer:[128]byte
        arena:mem.Arena
        mem.arena_init(&arena,buffer[:capacity])
        model,err:=ue_pca_build(samples,masks[:],1,mem.arena_allocator(&arena))
        testing.expect(t,err==.Out_Of_Memory && len(model.mean)==0)
    }
    masks[0][.Jaw]=0
    _,bad_mask:=ue_pca_build(samples,masks[:],1,context.allocator)
    testing.expect(t,bad_mask==.Invalid_Model)
    bad_pin:=[]UE_Pin{{3,{0,0,0},1}}
    testing.expect(t,ue_nrr(src,tris,src,tris,bad_pin,out[:],context.allocator)==.Invalid_Target)
    testing.expect(t,ue_nrr(src,tris,src,tris,nil,out[:],context.allocator)==.Invalid_Target)
    _,empty:=ue_wrap_bind(src,[]Tri{{0,1,1}},src,context.allocator)
    testing.expect(t,empty==.Invalid_Geometry)
}
