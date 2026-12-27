package mirai_physics

import "core:testing"
import cmath "core:math"
import sysinfo "core:sys/info"
import "core:math/rand"

@(private)
expect_near :: proc(t:^testing.T,value,expected:f32,tolerance:f32=1e-4,loc:=#caller_location) {
    testing.expectf(t,abs(value-expected)<=tolerance,"got %v, expected %v",value,expected,loc=loc)
}
@(private)
expect_near3 :: proc(t:^testing.T,value,expected:Vec3,tolerance:f32=1e-4,loc:=#caller_location) {
    testing.expectf(t,length(value-expected)<=tolerance,"got %v, expected %v",value,expected,loc=loc)
}

@(test)
spheres_touch_within_the_speculative_distance :: proc(t:^testing.T) {
    m:Local_Manifold
    collide_spheres(&m,{0,0,0},1,{0,2.5,0},1,0.02)
    testing.expect_value(t,m.count,0)
    collide_spheres(&m,{0,0,0},1,{0,2.01,0},1,0.02)
    testing.expect_value(t,m.count,1)
    expect_near(t,m.points[0].separation,0.01)
    collide_spheres(&m,{0,0,0},1,{1.5,0,0},1,0.02)
    expect_near3(t,m.normal,{1,0,0})
    expect_near(t,m.points[0].separation,-0.5)
    expect_near3(t,m.points[0].point,{0.75,0,0})
}

@(test)
parallel_capsules_rest_on_two_points :: proc(t:^testing.T) {
    m:Local_Manifold
    collide_capsules(&m,{-1,0,0},{1,0,0},0.5,{-0.5,0.9,0},{2,0.9,0},0.5,0.02)
    testing.expect_value(t,m.count,2)
    expect_near3(t,m.normal,{0,1,0})
    expect_near(t,m.points[0].separation,-0.1)
    expect_near(t,m.points[1].separation,-0.1)
    expect_near(t,abs(m.points[0].point.x-m.points[1].point.x),1.5)
    collide_capsules(&m,{-1,0,0},{1,0,0},0.5,{0,0.9,-1},{0,0.9,1},0.5,0.02)
    testing.expect_value(t,m.count,1)
    expect_near3(t,m.points[0].point,{0,0.45,0})
}

@(test)
stacked_boxes_touch_on_four_corners :: proc(t:^testing.T) {
    storage_a,storage_b:Box_Hull
    a:=box_hull(&storage_a,{0.5,0.5,0.5})
    b:=box_hull(&storage_b,{0.5,0.5,0.5})
    m:Local_Manifold
    collide_hulls(&m,&a,&b,{{0,0.99,0},QUAT_IDENTITY},0.02)
    testing.expect_value(t,m.count,4)
    expect_near3(t,m.normal,{0,1,0})
    ids:[4]u32
    for point,i in m.points[:m.count] {
        expect_near(t,point.separation,-0.01)
        expect_near(t,abs(point.point.x),0.5)
        expect_near(t,abs(point.point.z),0.5)
        expect_near(t,point.point.y,0.495)
        ids[i]=point.id
        for j in 0..<i {testing.expect(t,ids[j]!=ids[i])}
    }
    collide_hulls(&m,&a,&b,{{0,1.03,0},QUAT_IDENTITY},0.02)
    testing.expect_value(t,m.count,0)
    collide_hulls(&m,&a,&b,{{0,1.01,0},QUAT_IDENTITY},0.02)
    testing.expect_value(t,m.count,4)
    expect_near(t,m.points[0].separation,0.01)
}

@(test)
translating_a_contact_patch_keeps_its_four_corners :: proc(t:^testing.T) {
    for z in ([3]f32{-62,2,62}) {
        points:[6]Local_Point
        for p,i in ([6]Vec3{{0,0,-1},{-1,0,-1},{1,0,-1},{-1,0,1},{1,0,1},{}}) {
            points[i].point=p+{0,0,z}
        }
        m:=Local_Manifold{normal={0,1,0}}
        manifold_reduce(&m,points[:],len(points),SPECULATIVE_DISTANCE)
        testing.expect_value(t,m.count,4)
        for p in m.points[:m.count] {
            testing.expect(t,abs(p.point.x)==1 && abs(p.point.z-z)==1)
        }
    }
}

@(test)
rotated_box_on_a_box_reduces_to_four_points :: proc(t:^testing.T) {
    storage_a,storage_b:Box_Hull
    a:=box_hull(&storage_a,{1,0.5,1})
    b:=box_hull(&storage_b,{1,0.5,1})
    m:Local_Manifold
    collide_hulls(&m,&a,&b,{{0,0.98,0},q_axis_angle({0,1,0},cmath.PI/4)},0.02)
    testing.expect_value(t,m.count,4)
    expect_near3(t,m.normal,{0,1,0})
    for point in m.points[:m.count] {expect_near(t,point.separation,-0.02)}
}

@(test)
crossed_box_edges_give_one_edge_point :: proc(t:^testing.T) {
    storage_a,storage_b:Box_Hull
    a:=box_hull(&storage_a,{0.5,0.5,0.5})
    b:=box_hull(&storage_b,{0.5,0.5,0.5})
    // A is rotated 45 degrees about z so an edge points up; B is rotated 45 degrees about x so an edge points down.
    qa:=q_axis_angle({0,0,1},cmath.PI/4)
    qb:=q_axis_angle({1,0,0},cmath.PI/4)
    xf:=xf_inv_mul({{0,0,0},qa},{{0,2*0.70710678-0.01,0},qb})
    m:Local_Manifold
    collide_hulls(&m,&a,&b,xf,0.02)
    testing.expect_value(t,m.count,1)
    expect_near3(t,q_rotate(qa,m.normal),{0,1,0})
    expect_near(t,m.points[0].separation,-0.01,1e-3)
    testing.expect(t,m.points[0].id&ID_EDGE_PAIR!=0)
}

@(test)
reference_face_swap_keeps_the_contact_geometry :: proc(t:^testing.T) {
    storage_a,storage_b:Box_Hull
    a:=box_hull(&storage_a,{2,0.5,2})
    b:=box_hull(&storage_b,{0.5,0.5,0.5})
    xf:=Transform{{0.3,0.99,-0.2},q_axis_angle({0,1,0},0.3)}
    m,n:Local_Manifold
    collide_hulls(&m,&a,&b,xf,0.02)
    collide_hulls(&n,&b,&a,xf_inv(xf),0.02)
    testing.expect_value(t,m.count,4)
    testing.expect_value(t,n.count,4)
    expect_near3(t,m.normal,-q_rotate(xf.q,n.normal))
    for point in m.points[:m.count] {
        found:=false
        for other in n.points[:n.count] {
            if length(point.point-xf_point(xf,other.point))<1e-4 {found=true}
        }
        testing.expect(t,found)
    }
}

@(test)
the_box_path_agrees_with_the_hull_path :: proc(t:^testing.T) {
    state:=rand.create(11)
    context.random_generator=rand.default_random_generator(&state)
    touching,edges:=0,0
    for round in 0..<4000 {
        half_a:=Vec3{rand.float32_range(0.2,1.5),rand.float32_range(0.2,1.5),rand.float32_range(0.2,1.5)}
        half_b:=Vec3{rand.float32_range(0.2,1.5),rand.float32_range(0.2,1.5),rand.float32_range(0.2,1.5)}
        axis:=normalize(Vec3{rand.float32_range(-1,1),rand.float32_range(-1,1),rand.float32_range(-1,1)+0.01})
        direction:=normalize(Vec3{rand.float32_range(-1,1),rand.float32_range(-1,1),rand.float32_range(-1,1)+0.01})
        // Some pairs rest face to face, where the choice of feature is most delicate.
        angle:=round%3==0?f32(0):rand.float32_range(0,6.28)
        if round%3==0 {direction=Vec3{0,1,0}}
        reach:=abs(direction.x)*(half_a.x+half_b.x)+abs(direction.y)*(half_a.y+half_b.y)+abs(direction.z)*(half_a.z+half_b.z)
        xf:=Transform{direction*reach*rand.float32_range(0.5,1.05),q_axis_angle(axis,angle)}
        storage_a,storage_b:Box_Hull
        a:=box_hull(&storage_a,half_a)
        b:=box_hull(&storage_b,half_b)
        fast,slow:Local_Manifold
        collide_boxes(&fast,half_a,half_b,xf,0.02)
        collide_hulls(&slow,&a,&b,xf,0.02)
        if fast.count!=slow.count {
            testing.expectf(t,false,"round %v: %v points against %v",round,fast.count,slow.count)
            continue
        }
        if fast.count==0 {continue}
        touching+=1
        if fast.points[0].id&ID_EDGE_PAIR!=0 {edges+=1}
        testing.expectf(t,length(fast.normal-slow.normal)<1e-3,"round %v: normal %v against %v",round,fast.normal,slow.normal)
        for i in 0..<int(fast.count) {
            testing.expect_value(t,fast.points[i].id,slow.points[i].id)
            testing.expectf(t,length(fast.points[i].point-slow.points[i].point)<1e-3,"round %v: point %v against %v",round,fast.points[i].point,slow.points[i].point)
            expect_near(t,fast.points[i].separation,slow.points[i].separation,1e-3)
        }
    }
    testing.expect(t,touching>1000)
    testing.expect(t,edges>50)
}

@(test)
the_cached_axis_gives_what_the_full_search_gives_while_it_holds :: proc(t:^testing.T) {
    storage_a,storage_b:Box_Hull
    a:=box_hull(&storage_a,{0.5,0.5,0.5})
    b:=box_hull(&storage_b,{0.4,0.3,0.6})
    cache:Sat_Cache
    hits:=0
    for step in 0..<400 {
        // Rests, slides and turns on the top face, tips over an edge of it and leaves.
        s:=f32(step)
        tilt:=0.02*cmath.sin(s*0.07) if step<250 else f32(step-250)*0.006
        lift:=0.79+0.004*cmath.sin(s*0.13) if step<330 else 0.79+f32(step-330)*0.01
        xf:=Transform{{0.2*cmath.sin(s*0.02),lift,0.1*cmath.cos(s*0.03)},q_normalize(q_axis_angle({1,0,0},tilt)*q_axis_angle({0,1,0},s*0.01))}
        before:=cache
        cached,full:Local_Manifold
        collide_hulls(&cached,&a,&b,xf,0.02,&cache)
        collide_hulls(&full,&a,&b,xf,0.02)
        if before.kind!=.None && before==cache {hits+=1}
        testing.expectf(t,(cached.count>0)==(full.count>0),"step %d: %d points with the cache, %d without",step,cached.count,full.count)
        if cached.count>0 && full.count>0 {
            deepest_cached,deepest_full:=max(f32),max(f32)
            for p in cached.points[:cached.count] {deepest_cached=min(deepest_cached,p.separation)}
            for p in full.points[:full.count] {deepest_full=min(deepest_full,p.separation)}
            testing.expectf(t,abs(deepest_cached-deepest_full)<2*LINEAR_SLOP,"step %d: deepest %v with the cache, %v without",step,deepest_cached,deepest_full)
        }
    }
    testing.expectf(t,hits>250,"the cache decided %d of 400 steps",hits)
    // Apart along the cached axis: no contact and no search.
    cache={}
    m:Local_Manifold
    collide_hulls(&m,&a,&b,{{0,3,0},QUAT_IDENTITY},0.02,&cache)
    testing.expect(t,m.count==0 && cache.kind!=.None && abs(cache.separation-2.2)<1e-4)
    kept:=cache
    collide_hulls(&m,&a,&b,{{0,2.5,0},QUAT_IDENTITY},0.02,&cache)
    testing.expect(t,m.count==0 && cache==kept)
}

// A frustum of a few uneven sides, sheared: faces of three to eight corners and edges in all directions.
@(private="file")
random_frustum :: proc(allocator:=context.temp_allocator) -> (hull:Hull,ok:bool) {
    sides:=3+int(rand.int31_max(6))
    vertices:[16]Vec3
    counts:[10]u8
    indices:[48]u8
    size:=Vec3{rand.float32_range(0.3,1.5),rand.float32_range(0.2,1.5),rand.float32_range(0.3,1.5)}
    top:=rand.float32_range(0.3,1.2)
    shear:=Vec3{rand.float32_range(-0.4,0.4),0,rand.float32_range(-0.4,0.4)}
    for i in 0..<sides {
        angle:=(f32(i)+rand.float32_range(-0.3,0.3))*2*cmath.PI/f32(sides)
        ring:=Vec3{cmath.cos(angle)*size.x,0,cmath.sin(angle)*size.z}
        vertices[i]=ring-{0,size.y,0}
        vertices[sides+i]=ring*top+shear+{0,size.y,0}
    }
    counts[0],counts[1]=u8(sides),u8(sides)
    for i in 0..<sides {
        next:=(i+1)%sides
        indices[i],indices[sides+i]=u8(i),u8(2*sides-1-i)
        counts[2+i]=4
        for corner,k in ([4]int{i,sides+i,sides+next,next}) {indices[2*sides+4*i+k]=u8(corner)}
    }
    ok=hull_init(&hull,{vertices[:2*sides],counts[:2+sides],indices[:6*sides]},allocator)
    return
}

// The culled search in lanes against every axis there is: the normals of the faces and all the crosses of edges.
@(test)
the_search_of_two_hulls_finds_the_axis_that_parts_them_most :: proc(t:^testing.T) {
    state:=rand.create(29)
    context.random_generator=rand.default_random_generator(&state)
    SPECULATIVE :: 0.02
    parts :: proc(a,b:^Hull,xf:Transform,axis:Vec3) -> f32 {
        near,far:=max(f32),min(f32)
        for v in a.vertices {far=max(far,dot(axis,v))}
        for v in b.vertices {near=min(near,dot(axis,xf_point(xf,v)))}
        return near-far
    }
    when ODIN_ARCH==.amd64 {avx2:=.avx2 in sysinfo.cpu_features()} else {avx2:=false}
    apart,touching,by_edges,by_edges_of_triangles:=0,0,0,0
    for round in 0..<12000 {
        free_all(context.temp_allocator)
        a,made_a:=random_frustum()
        b,made_b:=random_frustum()
        if !testing.expect(t,made_a && made_b) {return}
        // One in three is a triangle, as those of a mesh: a hull without lanes, volume or inner radius.
        face:Triangle_Hull
        if round%3==0 {a=triangle_hull(&face,a.vertices[0],a.vertices[1],a.vertices[len(a.vertices)-1])}
        way:=normalize(Vec3{rand.float32_range(-1,1),rand.float32_range(-1,1),rand.float32_range(-1,1)+0.01})
        turn:=normalize(Vec3{rand.float32_range(-1,1),rand.float32_range(-1,1),rand.float32_range(-1,1)+0.01})
        xf:=Transform{way*rand.float32_range(0.5,2.5),q_axis_angle(turn,rand.float32_range(0,6.28))}
        faces,most:=min(f32),min(f32)
        for plane in a.planes {faces=max(faces,parts(&a,&b,xf,plane.n))}
        for plane in b.planes {faces=max(faces,parts(&a,&b,xf,-q_rotate(xf.q,plane.n)))}
        most=faces
        for i:=0;i<len(a.edges);i+=2 {
            d1:=a.vertices[a.edges[i+1].origin]-a.vertices[a.edges[i].origin]
            for j:=0;j<len(b.edges);j+=2 {
                axis:=cross(d1,q_rotate(xf.q,b.vertices[b.edges[j+1].origin]-b.vertices[b.edges[j].origin]))
                if length2(axis)<1e-4 {continue}
                axis=normalize(axis)
                most=max(most,parts(&a,&b,xf,axis),parts(&a,&b,xf,-axis))
            }
        }
        m,wide:Local_Manifold
        found:=collide_hulls(&m,&a,&b,xf,SPECULATIVE,nil,false,true)
        testing.expect_value(t,collide_hulls(&wide,&a,&b,xf,SPECULATIVE,nil,avx2,true),found)
        testing.expectf(t,m.count==wide.count && m.normal==wide.normal && m.points==wide.points,"round %v: AVX2 gives another manifold",round)
        if round%3==0 && most>max(faces,SPECULATIVE)+1e-3 {by_edges_of_triangles+=1}
        testing.expectf(t,(found>SPECULATIVE)==(most>SPECULATIVE) || abs(most-SPECULATIVE)<1e-3,"round %v: %v against %v",round,found,most)
        if found>SPECULATIVE {
            apart+=1
            testing.expectf(t,m.count==0 && found<=most+1e-4,"round %v: %v apart with %v points, against %v",round,found,m.count,most)
        } else {
            touching+=1
            if most>faces+1e-3 {by_edges+=1}
            testing.expectf(t,abs(found-most)<1e-3,"round %v: %v against %v",round,found,most)
            if most< -0.01 {testing.expectf(t,m.count>0,"round %v: no points %v deep",round,-most)}
        }
    }
    testing.expectf(t,apart>300 && touching>300 && by_edges>100 && by_edges_of_triangles>100,"%v apart, %v touching, %v by edges, %v of triangles",apart,touching,by_edges,by_edges_of_triangles)
}
