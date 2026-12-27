package geom

import "core:testing"
import "mirai:std/base"

@(test)
alpha_polygon_inputs :: proc(t:^testing.T) {
    pixels:=[4]u8{0,1,127,255}
    for c in ([?][3]int{
        {0,1,8},{1,-1,8},{1,3,8},{2,3,8},{max(int),max(int),8},{2,2,3},{2,2,9},
    }) {
        p,ok:=alpha_polygon(pixels[:],c.x,c.y,1,c.z)
        testing.expect(t,!ok && p=={})
    }
    for cutoff,i in ([?]u8{0,1,127,128,255}) {
        p,ok:=alpha_polygon(pixels[:],2,2,cutoff)
        expected:=[5]f64{4,3.5,2,1,1}
        testing.expect(t,ok && loop_area(p.vertices[:p.count])==expected[i])
    }
}

@(test)
alpha_polygon_budget :: proc(t:^testing.T) {
    // Four empty corners, the first smaller than the other three.
    mask:=[25]u8{
        0,1,1,0,0,
        0,0,1,0,0,
        1,1,1,1,1,
        0,0,1,0,0,
        0,0,1,0,0,
    }
    for area,i in ([?]f64{25,23,21,19,18.5}) {
        p,ok:=alpha_polygon(mask[:],5,5,max_vertices=4+i)
        testing.expect(t,ok && p.count==4+i && loop_area(p.vertices[:p.count])==area)
        again,_:=alpha_polygon(mask[:],5,5,max_vertices=4+i)
        testing.expect(t,p==again)
    }
}

@(private="file")
alpha_covers :: proc(mask:[]u8,width,height,limit:int) -> bool {
    p,ok:=alpha_polygon(mask,width,height,max_vertices=limit)
    if !ok || p.count>limit {return false}
    covered:=false
    for value in mask {covered=covered || value!=0}
    if !covered {return p=={}}
    if p.count<4 {return false}
    for a,i in p.vertices[:p.count] {
        if a.x<0 || a.x>f32(width) || a.y<0 || a.y>f32(height) {return false}
        b,c:=p.vertices[(i+1)%p.count],p.vertices[(i+2)%p.count]
        edge:=b-a
        if edge.x*(c.y-a.y)<=edge.y*(c.x-a.x) {return false}
        for value,j in mask {
            if value==0 {continue}
            for offset in ([4]Vec2{{0,0},{1,0},{1,1},{0,1}}) {
                d:=Vec2{f32(j%width),f32(j/width)}+offset-a
                if edge.x*d.y<edge.y*d.x {return false}
            }
        }
    }
    return true
}

@(test)
alpha_polygon_whole_texels :: proc(t:^testing.T) {
    mask:[64]u8
    for bits in 0..<1<<9 {
        for &v,i in mask[:9] {v=u8((bits>>uint(i))&1)}
        for limit in 4..=8 {
            testing.expectf(t,alpha_covers(mask[:9],3,3,limit),"mask %d, limit %d",bits,limit)
        }
    }
    h:=base.Hostile{97}
    for _ in 0..<#config(GEOM_HOSTILE_ROUNDS,400) {
        w,height:=1+base.hostile_int(&h,8),1+base.hostile_int(&h,8)
        limit:=4+base.hostile_int(&h,5)
        for &v in mask[:w*height] {v=u8(base.hostile_int(&h,5)==0)}
        testing.expectf(t,alpha_covers(mask[:w*height],w,height,limit),
            "%dx%d, limit %d, mask %v",w,height,limit,mask[:w*height])
    }
}
