package mirai_physics

import cmath "core:math"
import "core:testing"
import "mirai:std/base"
import "mirai:std/geom"

@(private) Sdf_Field :: #type proc(p:Vec3) -> f32 // the distance at a sample, in cells

@(private="file") field_layer :: proc(p:Vec3) -> f32 {return p.y-8}
@(private="file") field_slope :: proc(p:Vec3) -> f32 {return (p.y-9.3-0.31*p.x+0.17*p.z)*0.9}
@(private="file") field_ball :: proc(p:Vec3) -> f32 {return length(p-{17.2,15.9,16.1})-11.7}
@(private="file") field_waves :: proc(p:Vec3) -> f32 {return 2*(cmath.sin(p.x*0.5)*cmath.cos(p.y*0.45)+cmath.sin(p.y*0.5)*cmath.cos(p.z*0.4)+cmath.sin(p.z*0.55)*cmath.cos(p.x*0.35))}
// Of no distance at all, with samples on the surface.
@(private="file") field_noise :: proc(p:Vec3) -> f32 {
    h:=base.hash_u64(u64(int(p.x)+100)|u64(int(p.y)+100)<<16|u64(int(p.z)+100)<<32)
    return h%5==0?0:f32(h>>8%1000)/125-4
}

// A grid of cells from cell from of a field, with a sample past each side.
@(private)
test_sdf :: proc(g:^Sdf_Grid,cells:[3]int,field:Sdf_Field,from:=[3]int{},cell:=Vec3{1,1,1}) -> bool {
    extent:=cells+3
    values:=make([]f32,extent.x*extent.y*extent.z,context.temp_allocator)
    for &value,k in values {
        p:=from-1+{k%extent.x,k/extent.x%extent.y,k/(extent.x*extent.y)}
        value=clamp(field({f32(p.x),f32(p.y),f32(p.z)}),-SDF_BAND,SDF_BAND)
    }
    return sdf_build(g,{cells=cells,first={-1,-1,-1},extent=extent,values=values,unit=1,cell=cell},context.allocator)
}

@(private)
test_volume :: proc(w:^World,cells:[3]int,field:Sdf_Field,cell:=Vec3{1,1,1}) -> (Volume_Handle,bool) {
    g:Sdf_Grid
    if !test_sdf(&g,cells,field,cell=cell) {return {},false}
    defer sdf_release(&g,context.allocator)
    return volume_create_held(w,&g,{1,1,1})
}

@(private="file") Test_Sdf_Triangle :: struct {points:[3]Vec3,flags:u8,index:u32}

@(private="file")
test_sdf_triangles :: proc(g:^Sdf_Grid) -> [dynamic]Test_Sdf_Triangle {
    out:=make([dynamic]Test_Sdf_Triangle,context.temp_allocator)
    reach:=f32(1)
    sdf_visit(g,g.aabb,{},&reach,&out,proc(data:rawptr,t:^Sdf_Triangle) -> bool {append((^[dynamic]Test_Sdf_Triangle)(data),Test_Sdf_Triangle{t.points,sdf_edges(t),t.index});return true})
    return out
}

// The surface of a grid is the one geom.isosurface extracts from the same distances: closed but on its
// sides, as large and turned to the air, with the edges that can be hit that a mesh of its own triangles
// finds pairing them, across blocks and through samples on the surface.
@(test)
the_triangles_of_a_volume_close_as_a_mesh_and_know_which_edges_can_be_hit :: proc(t:^testing.T) {
    for field,which in ([?]Sdf_Field{field_layer,field_slope,field_ball,field_waves,field_noise}) {
        cells:=[3]int{34,33,32}
        g:Sdf_Grid
        if !testing.expect(t,test_sdf(&g,cells,field)) {return}
        defer sdf_release(&g,context.allocator)
        triangles:=test_sdf_triangles(&g)
        // The same points are one: the bits of each are the same in every cell.
        ids:=make(map[Vec3]u32,context.temp_allocator)
        points:=make([dynamic]Vec3,context.temp_allocator)
        indices:=make([dynamic]u32,context.temp_allocator)
        area,volume:=f64(0),f64(0)
        for triangle in triangles {
            p:=triangle.points
            for point in p {
                if point not_in ids {ids[point]=u32(len(points));append(&points,point)}
                append(&indices,ids[point])
            }
            area+=0.5*f64(length(cross(p[1]-p[0],p[2]-p[0])))
            volume+=f64(dot(p[0],cross(p[1],p[2])))/6
        }
        edges:=make(map[[2]u32]int,context.temp_allocator)
        for i:=0;i<len(indices);i+=3 {for e in 0..<3 {edges[{indices[i+e],indices[i+(e+1)%3]}]+=1}}
        open:=0
        for edge,count in edges {
            a,b:=points[edge[0]],points[edge[1]]
            side:=false
            for axis in 0..<3 {side||=a[axis]==b[axis] && (a[axis]==0 || a[axis]==f32(cells[axis]))}
            if !side && edges[{edge[1],edge[0]}]!=count {open+=1}
        }
        testing.expectf(t,open==0,"field %d: %d edges of %d are open",which,open,len(edges))
        // The reference, from the distances as the grid holds them.
        extent:=cells+1
        values:=make([]f32,extent.x*extent.y*extent.z,context.temp_allocator)
        for &value,k in values {value=f32(sdf_sample(&g,{k%extent.x,k/extent.x%extent.y,k/(extent.x*extent.y)}))}
        surface:geom.Mesh_Buffer
        geom.mesh_buffer_init(&surface,context.temp_allocator)
        testing.expect_value(t,geom.isosurface({samples=extent,cell=1,values=values},{},cells,&surface),geom.Iso_Error.None)
        area_expected,volume_expected:=f64(0),f64(0)
        for i:=0;i<len(surface.indices);i+=3 {
            p:=[3]Vec3{surface.positions[surface.indices[i]],surface.positions[surface.indices[i+1]],surface.positions[surface.indices[i+2]]}
            area_expected+=0.5*f64(length(cross(p[1]-p[0],p[2]-p[0])))
            volume_expected+=f64(dot(p[0],cross(p[1],p[2])))/6
        }
        testing.expectf(t,abs(area-area_expected)<1e-4*area_expected && abs(volume-volume_expected)<1e-4*max(abs(volume_expected),area_expected),"field %d: area %v of %v, volume %v of %v",which,area,area_expected,volume,volume_expected)
        // The edges, against those a mesh finds. One two triangles share alone; where more meet, both can be hit.
        mesh:Mesh
        if !testing.expect(t,mesh_build(&mesh,{vertices=points[:],indices=indices[:]},context.allocator)) {return}
        defer mesh_release(&mesh,context.allocator)
        found:=make(map[[3]u32]u8,context.temp_allocator)
        for triangle,i in mesh.triangles {found[triangle]=mesh.flags[i]}
        differ,compared,hittable:=0,0,0
        for triangle,i in triangles {
            corners:=[3]u32{indices[3*i],indices[3*i+1],indices[3*i+2]}
            flags,known:=found[corners]
            if !known {continue}
            for e in 0..<3 {
                a,b:=corners[e],corners[(e+1)%3]
                pa,pb:=points[a],points[b]
                side:=false
                for axis in 0..<3 {side||=pa[axis]==pb[axis] && (pa[axis]==0 || pa[axis]==f32(cells[axis]))}
                if side || edges[{a,b}]!=1 || edges[{b,a}]!=1 {continue}
                compared+=1
                hittable+=int(flags>>uint(e)&1)
                differ+=int(flags>>uint(e)&1!=triangle.flags>>uint(e)&1)
            }
        }
        // A fold of about the sine that tells them apart may fall either way by rounding.
        testing.expectf(t,compared>1000 && differ*2000<=compared,"field %d: %d edges of %d differ",which,differ,compared)
        testing.expectf(t,which<2?hittable==0:hittable>100,"field %d: %d edges can be hit",which,hittable)
    }
}

// Two grids side by side hold what one over both holds: the same triangles, edges that can be hit across
// the side they share included, wherever the side falls among the blocks. Mirrored it still faces the air.
@(test)
grids_side_by_side_meet_as_one_and_a_mirrored_one_faces_out :: proc(t:^testing.T) {
    for field,which in ([?]Sdf_Field{field_layer,field_slope,field_ball,field_waves,field_noise}) {
        for cut in ([3]int{5,15,16}) {
            whole,low,high:Sdf_Grid
            defer {sdf_release(&whole,context.allocator);sdf_release(&low,context.allocator);sdf_release(&high,context.allocator)}
            if !testing.expect(t,test_sdf(&whole,{32,24,20},field) && test_sdf(&low,{cut,24,20},field) && test_sdf(&high,{32-cut,24,20},field,{cut,0,0})) {return}
            all:=make(map[u32]Test_Sdf_Triangle,context.temp_allocator)
            for triangle in test_sdf_triangles(&whole) {all[triangle.index]=triangle}
            count:=0
            for part,k in ([2]^Sdf_Grid{&low,&high}) {
                if len(part.blocks)==0 {continue}
                for triangle in test_sdf_triangles(part) {
                    cell:=int(triangle.index)/12
                    c:=[3]int{cell%part.cells.x+(k==1?cut:0),cell/part.cells.x%24,cell/(part.cells.x*24)}
                    same,found:=all[u32(12*(c.x+32*(c.y+24*c.z)))+triangle.index%12]
                    if !testing.expectf(t,found && same.flags==triangle.flags,"field %d cut at %d, part %d: cell %v, %v and %v",which,cut,k,c,triangle,same) {return}
                    for point,i in triangle.points {expect_near3(t,point+{k==1?f32(cut):0,0,0},same.points[i],1e-5)}
                    count+=1
                }
            }
            testing.expectf(t,count==len(all) && count>100,"field %d cut at %d: %d triangles of %d",which,cut,count,len(all))
        }
    }
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    g:Sdf_Grid
    if !testing.expect(t,test_sdf(&g,{32,32,32},field_ball)) {return}
    defer sdf_release(&g,context.allocator)
    for scale in ([3]Vec3{{1,1,1},{-1,2,1},{-0.5,-1,-3}}) {
        volume,ok:=volume_create_held(&w,&g,scale)
        if !testing.expect(t,ok) {return}
        body:=test_static_shape(&w,volume)
        center:=Vec3{17.2,15.9,16.1}*scale
        for d in ([4]Vec3{{1,0,0},{0,-1,0},{0,0,1},{0.6,0.8,0}}) {
            to:=d*scale
            hit,found:=ray_cast_closest(&w,center+to*20,to*-20)
            testing.expect(t,found && dot(hit.normal,to)>0)
            expect_near3(t,hit.point,center+to*11.7,0.2*length(scale))
        }
        body_destroy(&w,body)
        testing.expect(t,volume_destroy(&w,volume))
    }
}

// What a query, a sweep, the overlap and the triangles of a volume find is what they find in a mesh of the
// same triangles, however long and slanted the way is. A long one looks at the cells on it alone.
@(test)
queries_find_in_a_volume_what_they_find_in_a_mesh_of_it :: proc(t:^testing.T) {
    worlds:[2]World
    defer for &w in worlds {world_destroy(&w)}
    for &w in worlds {testing.expect(t,test_world(&w))}
    CELL :: Vec3{0.5,0.5,0.5}
    volume,ok:=test_volume(&worlds[0],{48,40,48},field_waves,CELL)
    if !testing.expect(t,ok) {return}
    g:=volume_geometry(&worlds[0],volume)
    triangles:=test_sdf_triangles(g)
    points:=make([dynamic]Vec3,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    disabled:=make([dynamic]u8,context.temp_allocator)
    for triangle in triangles {
        for p in triangle.points {append(&indices,u32(len(points)));append(&points,p)}
        append(&disabled,~triangle.flags&7)
    }
    mesh,made:=mesh_create(&worlds[1],{vertices=points[:],indices=indices[:],disabled_edges=disabled[:]})
    if !testing.expect(t,made) {return}
    turn,at:=q_axis_angle({0,1,0},0.7),Vec3{3,-2,5}
    test_static_shape(&worlds[0],volume,at,turn)
    test_static_shape(&worlds[1],mesh,at,turn)
    random:=base.Hostile{state=7}
    point :: proc(r:^base.Hostile) -> Vec3 {
        f :: proc(r:^base.Hostile) -> f32 {return f32(base.hostile_int(r,2001))/2000}
        return {-2+28*f(r),-2+24*f(r),-2+28*f(r)}
    }
    hits:=0
    for k in 0..<1500 {
        from,to:=xf_point({at,turn},point(&random)),xf_point({at,turn},point(&random))
        a,found_a:=ray_cast_closest(&worlds[0],from,to-from)
        b,found_b:=ray_cast_closest(&worlds[1],from,to-from)
        testing.expectf(t,found_a==found_b && abs(a.fraction-b.fraction)<1e-5,"ray %d: %v at %v, the mesh %v at %v",k,found_a,a.fraction,found_b,b.fraction)
        hits+=int(found_a)
        if k>=300 {continue}
        geometries:=[3]Geometry{Sphere{0.4},Capsule{0.3,0.5},Box{{0.3,0.5,0.2}}}
        geometry:=geometries[k%3]
        a,found_a=shape_cast_closest(&worlds[0],geometry,{from,QUAT_IDENTITY},to-from)
        b,found_b=shape_cast_closest(&worlds[1],geometry,{from,QUAT_IDENTITY},to-from)
        testing.expectf(t,found_a==found_b && abs(a.fraction-b.fraction)<1e-3,"cast %d: %v at %v, the mesh %v at %v",k,found_a,a.fraction,found_b,b.fraction)
        near_a,close_a:=closest_shape(&worlds[0],geometry,{from,QUAT_IDENTITY},3)
        near_b,close_b:=closest_shape(&worlds[1],geometry,{from,QUAT_IDENTITY},3)
        testing.expect(t,close_a==close_b && abs(near_a.distance-near_b.distance)<1e-3)
        out:[2][4]Shape_Handle
        testing.expect_value(t,overlap_shape(&worlds[0],geometry,{from,QUAT_IDENTITY},out[0][:]),overlap_shape(&worlds[1],geometry,{from,QUAT_IDENTITY},out[1][:]))
    }
    testing.expect(t,hits>900)
    // The way of a ray across it, corner to corner, meets a few of its triangles.
    seen:=0
    reach:=f32(1)
    sdf_visit(g,{g.aabb.min,g.aabb.min},g.aabb.max-g.aabb.min,&reach,&seen,proc(data:rawptr,_:^Sdf_Triangle) -> bool {(^int)(data)^+=1;return true})
    testing.expectf(t,seen>0 && seen*100<len(triangles),"a ray looks at %d triangles of %d",seen,len(triangles))
    // The navigation reads them in the same order each time, and only those a box meets.
    vertices:=make([]Vec3,3*len(triangles),context.temp_allocator)
    order:=make([]u32,3*len(triangles),context.temp_allocator)
    box:=Aabb{{4,0,2},{12,9,11}}
    count,written,complete:=shapes_triangles(&worlds[0],box,vertices,order)
    first:=base.hash64(([^]byte)(raw_data(vertices))[:count*size_of(Vec3)])
    mesh_count,_,_:=shapes_triangles(&worlds[1],box,vertices,order)
    testing.expect(t,complete && count==written && count==mesh_count && count>300 && count<len(vertices)/2)
    shapes_triangles(&worlds[0],box,vertices,order)
    testing.expect(t,base.hash64(([^]byte)(raw_data(vertices))[:count*size_of(Vec3)])==first)
    _,_,complete=shapes_triangles(&worlds[0],box,vertices[:30],order)
    testing.expect(t,!complete)
}

// Bodies rest on a volume, stay on it whether awake or asleep and slide over it with no bump at the edges
// of its cells, the sides of its blocks or those of two volumes side by side.
@(test)
bodies_rest_on_volumes_and_slide_across_them_without_bumps :: proc(t:^testing.T) {
    // On a layer of samples, and between two.
    fields:=[2]Sdf_Field{field_layer,proc(p:Vec3) -> f32 {return p.y-7.4}}
    for field,k in fields {
        w:World
        testing.expect(t,test_character_world(&w))
        defer world_destroy(&w)
        height:=k==0?f32(4):3.7
        for x in ([2]f32{-20,0}) {
            volume,ok:=test_volume(&w,{40,20,40},field,{0.5,0.5,0.5})
            if !testing.expect(t,ok) {return}
            test_static_shape(&w,volume,{x,-height,-10})
        }
        resting:=test_body(&w,Box{{0.4,0.3,0.5}},{3.3,0.31,8.1})
        box:=test_body(&w,Box{{0.3,0.3,0.3}},{-15,0.3,0.13},friction=0)
        ball:=test_body(&w,Sphere{0.3},{-15,0.3,3.21},friction=0)
        cylinder:=test_body(&w,Cylinder{0.35,0.5},{-15,0.5,-1.9},friction=0)
        walker:=test_character(&w,{-15,0.01,-5.25})
        test_steps(&w,30)
        moving:=[3]Body_Handle{box,ball,cylinder}
        for body in moving {body_set_velocity(&w,body,{6,0,0.5},{});body_set_sleep_disabled(&w,body,true)}
        for tick in 0..<240 {
            test_walk(&w,walker,{1,0,0},1)
            for body in moving {
                v:=body_linear_velocity(&w,body)
                testing.expectf(t,abs(v.y)<0.03 && abs(v.x-6)<0.03 && abs(v.z-0.5)<0.03,"field %d tick %d: an edge deflected body %v at %v: %v",k,tick,body,body_position(&w,body),v)
            }
            testing.expect(t,test_standing(&w,walker) && abs(character_velocity(&w,walker).y)<0.05)
        }
        testing.expect(t,body_position(&w,box).x>8 && character_position(&w,walker).x>2)
        expect_near(t,body_position(&w,resting).y,0.3,0.01)
        testing.expect(t,!body_is_awake(&w,resting))
    }
}

// Descriptions that hold nothing valid build nothing, one that crosses nothing has no blocks and makes no
// shape, and blocks are held for the cells the surface crosses alone.
@(test)
volumes_are_validated_and_hold_the_blocks_their_surface_crosses :: proc(t:^testing.T) {
    values:[125]f32
    for &v in values {v=1}
    good:=Sdf_Desc{cells={2,2,2},first={-1,-1,-1},extent={5,5,5},values=values[:],unit=1,cell={1,1,1}}
    nan:=transmute(f32)u32(0x7fc00000)
    bad:=[?]Sdf_Desc{good,good,good,good,good,good}
    bad[0].cells.x=0
    bad[1].extent.y=4
    bad[2].unit=0
    bad[3].cell.z=0
    bad[4].cells.y=max(int)
    bad[5].extent={max(int),max(int),5}
    g:Sdf_Grid
    for desc,k in bad {testing.expectf(t,!sdf_build(&g,desc,context.allocator) && g.directory==nil,"description %d",k)}
    values[62]=nan
    testing.expect(t,!sdf_build(&g,good,context.allocator))
    values[62]=1
    testing.expect(t,sdf_build(&g,good,context.allocator) && g.blocks==nil && g.directory==nil)
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    _,made:=volume_create_held(&w,&g,{1,1,1})
    testing.expect(t,!made)
    // Flat ground: one layer of blocks, whichever side of a block it falls on.
    grounds:=[4]Sdf_Field{proc(p:Vec3) -> f32 {return p.y-13.5},proc(p:Vec3) -> f32 {return p.y-14.5},proc(p:Vec3) -> f32 {return p.y-15},proc(p:Vec3) -> f32 {return p.y-31.5}}
    for field,k in grounds {
        testing.expect(t,test_sdf(&g,{64,64,64},field))
        testing.expectf(t,len(g.blocks)==(k==0 || k==3?25:50),"ground %d holds %d blocks of %d",k,len(g.blocks),len(g.directory))
        testing.expect(t,len(test_sdf_triangles(&g))>=64*64*2)
        sdf_release(&g,context.allocator)
    }
    // One slot after another, until none is left, and a volume a shape uses stays.
    testing.expect(t,test_sdf(&g,{8,16,8},field_layer))
    defer sdf_release(&g,context.allocator)
    handles:[2]Volume_Handle
    for &h in handles {h,made=volume_create_held(&w,&g,{1,1,1});testing.expect(t,made)}
    _,made=volume_create_held(&w,&g,{1,1,1})
    testing.expect(t,!made)
    test_static_shape(&w,handles[0])
    testing.expect(t,!volume_destroy(&w,handles[0]) && volume_destroy(&w,handles[1]) && volume_geometry(&w,handles[1])==nil)
}
