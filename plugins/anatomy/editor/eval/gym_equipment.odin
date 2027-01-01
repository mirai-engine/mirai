package eval

import "core:math/linalg"
import "mirai:std/geom"
import mm "mirai:std/math"

Gym_Finish :: enum {Leather, Steel, Chrome, Rubber, Seam, Pin, Floor}
Gym_Rig :: struct {
    bar,stack,cable: V3,
    cable_length: f32,
    parts: int,
}

// The bar and stack share one inextensible cable over two fixed sheaves.
gym_rig :: proc(f,top: ^Gym_Frame) -> Gym_Rig {
    height:=top.bar.y+.23
    return {
        bar=f.bar,stack={0,.11+top.bar.y-f.bar.y,-.91},
        cable={0,(height+f.bar.y)*.5,f.bar.z},cable_length=height-f.bar.y,
    }
}

@(private)
gym_piece :: proc(b: ^geom.Mesh_Buffer,rig: ^Gym_Rig,finish: Gym_Finish,
                  center,size: V3,segments:=0,axis:=V3{0,1,0}) -> bool {
    first,idx:=len(b.positions),len(b.indices)
    if segments==0 {
        geom.cube_build(b,size) or_return
    } else {
        geom.cylinder_build(b,size.x,size.y,segments) or_return
    }
    q:=mm.quat_between({0,1,0},axis)
    for &p,k in b.positions[first:] {
        p=center+mm.quat_rotate(q,p)
        b.normals[first+k]=mm.quat_rotate(q,b.normals[first+k])
    }
    for i:=idx;i<len(b.indices);i+=3 {
        if _,e:=append(&b.materials,u32(finish));e!=nil {return false}
    }
    rig.parts+=1
    return true
}

@(private)
gym_rod :: proc(b: ^geom.Mesh_Buffer,r: ^Gym_Rig,finish: Gym_Finish,
                a,c: V3,radius: f32,sides:=24) -> bool {
    return gym_piece(b,r,finish,(a+c)*.5,{radius,linalg.length(c-a),0},sides,unit(c-a))
}

gym_equipment :: proc(b: ^geom.Mesh_Buffer,exercise: Gym_Exercise,f,top: ^Gym_Frame) ->
    (r: Gym_Rig,ok: bool) {
    if b==nil || f==nil || top==nil || (exercise!=.Pullover && exercise!=.Dorsalera) {return}
    r=gym_rig(f,top)
    if !(r.cable_length>0) {return}
    x:=V3{1,0,0}
    hip:=f.position[15].y
    bench:=exercise==.Pullover
    pad:=hip-.125
    length:=bench ? f.position[7].z+.45 : .38
    z:=bench ? length*.5-.22 : -.045
    if !gym_piece(b,&r,.Floor,{0,-.035,0},{24,.07,24}) ||
       !gym_piece(b,&r,.Leather,{0,pad,z},{.31,.075,length}) ||
       !gym_piece(b,&r,.Steel,{0,pad-.075,z},{.085,.075,length-.04}) {return}
    for side in ([2]f32{-1,1}) {
        seam:=V3{side*.155,pad+.021,z}
        for i in 0..<int(length/.014) {
            at:=seam+V3{0,0,f32(i)*.014-length*.5+.007}
            if !gym_piece(b,&r,.Seam,at,{.002,.002,.009}) {return}
        }
        leg:=z+side*(length*.5-.11)
        if !gym_piece(b,&r,.Steel,{0,pad*.5,leg},{.074,pad-.08,.075}) ||
           !gym_piece(b,&r,.Steel,{0,.046,leg},{.52,.064,.07}) {return}
        for end in ([2]f32{-1,1}) {
            if !gym_piece(b,&r,.Rubber,{end*.246,.041,leg},{.074,.082,.082}) {return}
        }
    }
    if bench {
        if !gym_rod(b,&r,.Chrome,r.bar-x*.133,r.bar+x*.133,.016) {return}
        for i in -16..=16 {
            c:=r.bar+x*(f32(i)*.005)
            if !gym_rod(b,&r,.Steel,c-x*.001,c+x*.001,.0166,16) {return}
        }
        for side in ([2]f32{-1,1}) {
            d:=x*side
            if !gym_rod(b,&r,.Rubber,r.bar+d*.093,r.bar+d*.196,.105,6) ||
               !gym_rod(b,&r,.Steel,r.bar+d*.196,r.bar+d*.2,.074,6) ||
               !gym_rod(b,&r,.Chrome,r.bar+d*.199,r.bar+d*.203,.026) {return}
        }
        return r,true
    }
    height:=top.bar.y+.23
    tower:=r.stack.z
    if !gym_piece(b,&r,.Steel,{0,.048,-.5},{.084,.072,1.18}) ||
       !gym_piece(b,&r,.Steel,{0,.055,tower},{.69,.09,.36}) ||
       !gym_piece(b,&r,.Steel,{0,height+.105,tower},{.62,.085,.1}) ||
       !gym_piece(b,&r,.Steel,{0,height+.105,(tower+r.bar.z)*.5},
                   {.084,.085,r.bar.z-tower+.08}) {return}
    knee:=f.position[17]
    roller:=V3{0,knee.y+.116,knee.z+.085}
    if !gym_piece(b,&r,.Steel,{0,roller.y*.5,roller.z},{.041,roller.y,.04}) ||
       !gym_rod(b,&r,.Chrome,roller-x*.28,roller+x*.28,.021) {return}
    for i in 0..<5 {
        p:=roller-V3{0,.05+f32(i)*.04,0}
        if !gym_rod(b,&r,i==2 ? .Pin : .Rubber,p-x*.027,p+x*.027,.008) {return}
    }
    for side in ([2]f32{-1,1}) {
        d:=x*side
        if !gym_rod(b,&r,.Rubber,roller+d*.036,roller+d*.266,.074) ||
           !gym_piece(b,&r,.Steel,{side*.27,height*.5,tower},{.062,height+.16,.1}) ||
           !gym_rod(b,&r,.Chrome,{side*.142,.09,tower},{side*.142,height+.1,tower},.013) {return}
        bend:=r.bar+d*(abs(f.grip[0].x)-.065)+V3{0,.02,0}
        tip:=bend+d*.19-V3{0,.05846,0}
        if !gym_rod(b,&r,.Chrome,r.bar+V3{0,.02,0},bend,.016) ||
           !gym_rod(b,&r,.Chrome,bend,tip,.016) ||
           !gym_rod(b,&r,.Rubber,bend+(tip-bend)*.04,tip,.021) ||
           !gym_rod(b,&r,.Chrome,tip,tip+d*.015,.026) {return}
    }
    for zc in ([2]f32{tower+.055,r.bar.z-.055}) {
        c:=V3{0,height,zc}
        if !gym_rod(b,&r,.Rubber,c-x*.02,c+x*.02,.055,40) ||
           !gym_rod(b,&r,.Chrome,c-x*.043,c+x*.043,.013) {return}
        for side in ([2]f32{-1,1}) {
            if !gym_piece(b,&r,.Steel,c+V3{side*.031,.047,0},{.012,.14,.046}) {return}
        }
    }
    for i in 0..<11 {
        c:=r.stack+V3{0,.02+f32(i)*.042,0}
        if !gym_piece(b,&r,.Rubber,c,{.412,.039,.177}) ||
           !gym_piece(b,&r,i==7 ? .Pin : .Steel,c+V3{0,0,.092},{.025,.018,.012}) {return}
    }
    if !gym_rod(b,&r,.Chrome,r.bar,{0,height,r.bar.z},.004) ||
       !gym_rod(b,&r,.Chrome,{0,height+.055,r.bar.z-.055},{0,height+.055,tower+.055},.004) ||
       !gym_rod(b,&r,.Chrome,r.stack+V3{0,.45,0},{0,height,tower},.004) ||
       !gym_rod(b,&r,.Rubber,r.bar,r.bar+V3{0,.07,0},.027) {return}
    return r,true
}
