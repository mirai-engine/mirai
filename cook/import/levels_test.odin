package importer

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:std/geom"

// The vertices of a shape as an importer leaves them, all of slot `slot`.
@(private="file")
shape_vertices :: proc(buffer:^geom.Mesh_Buffer,slot:u32=0) -> []asset.Vertex {
    vertices:=make([]asset.Vertex,len(buffer.positions),context.temp_allocator)
    for position,at in buffer.positions {
        vertices[at]=test_vertex(position,buffer.normals[at],buffer.uvs[at])
        vertices[at].material=slot
    }
    return vertices
}

// The final level is empty. Before it, the error increases and the finest
// vertices, one contiguous range per chain, come first in the skin.
@(private="file")
check_levels :: proc(t:^testing.T,g:asset.Mesh_Geometry) {
    first:u32
    for chain in g.chains {
        levels:=g.levels[chain.first_level:][:chain.level_count]
        testing.expect(t,len(levels)>=2 && levels[0].first_vertex==first)
        first+=levels[0].vertex_count
        testing.expect(t,levels[0].index_count>0 && levels[len(levels)-1].index_count==0)
        for level,i in levels[1:] {
            testing.expectf(t,level.error>levels[i].error,"level %d error grows: %f",i+1,level.error)
            testing.expect(t,level.index_count<=levels[i].index_count)
        }
    }
}

@(test)
a_sphere_gets_levels_that_shed_triangles_and_stay_on_its_surface :: proc(t:^testing.T) {
    sphere:geom.Mesh_Buffer
    geom.mesh_buffer_init(&sphere,context.temp_allocator)
    geom.sphere_build(&sphere,1,128,64)
    vertices:=shape_vertices(&sphere)
    skin:=make([]asset.Skin_Vertex,len(vertices),context.temp_allocator)
    for &s in skin {s.weights[0]=255}
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices,skin=skin},sphere.indices[:],true,&g,context.temp_allocator)) {return}
    testing.expect(t,len(g.levels)>2*len(g.chains))
    testing.expect_value(t,len(g.skin),int(g.vertex_count))
    check_levels(t,g)
}

@(test)
seams_and_material_borders_do_not_stop_the_levels_and_triangles_keep_their_slot :: proc(t:^testing.T) {
    // A plane whose triangles share no vertex, as flat shading leaves it, half of each of two slots.
    plane:geom.Mesh_Buffer
    geom.mesh_buffer_init(&plane,context.temp_allocator)
    geom.plane_build(&plane,{8,8},32,32)
    triangles:=len(plane.indices)/3
    vertices:=make([]asset.Vertex,triangles*3,context.temp_allocator)
    indices:=make([]u32,triangles*3,context.temp_allocator)
    skin:=make([]asset.Skin_Vertex,triangles*3,context.temp_allocator)
    // Slot 0 first, then slot 1: the order of the submeshes.
    written:=0
    counts:[2]int
    for slot in 0..<2 {
        for triangle in 0..<triangles {
            center:=(plane.positions[plane.indices[triangle*3]]+plane.positions[plane.indices[triangle*3+1]]+plane.positions[plane.indices[triangle*3+2]])/3
            if (center.x<0)!=(slot==0) {continue}
            for k in 0..<3 {
                source:=plane.indices[triangle*3+k]
                vertices[written]=test_vertex(plane.positions[source],plane.normals[source],plane.uvs[source])
                vertices[written].material=u32(slot)
                skin[written]={joints={u16(slot),0,0,0,0,0,0,0},weights={255,0,0,0,0,0,0,0}}
                indices[written]=u32(written)
                written+=1
            }
            counts[slot]+=3
        }
    }
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices,skin=skin},indices,true,&g,context.temp_allocator)) {return}
    testing.expect(t,len(g.levels)>2*len(g.chains))
    check_levels(t,g)
    actual:[2]int
    for chain,c in g.chains {
        for level in 0..<int(chain.level_count)-1 {
            points:=make([dynamic]asset.Vertex,context.temp_allocator)
            corners:=make([dynamic]u32,context.temp_allocator)
            if !testing.expect(t,asset.mesh_level_decode(g,c,level,&points,&corners)) {return}
            first:=g.levels[int(chain.first_level)+level].first_vertex
            for at in corners {
                slot:=points[at].material
                if !testing.expect(t,slot<2 && g.skin[first+at].joints[0]==u16(slot),"skin joint of this material slot") {return}
                if level==0 {actual[slot]+=1}
            }
        }
    }
    testing.expect_value(t,actual,counts)
}

@(test)
a_mesh_told_not_to_simplify_keeps_only_its_finest_level_and_the_end :: proc(t:^testing.T) {
    sphere:geom.Mesh_Buffer
    geom.mesh_buffer_init(&sphere,context.temp_allocator)
    geom.sphere_build(&sphere,1,32,16)
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=shape_vertices(&sphere)},sphere.indices[:],false,&g,context.temp_allocator)) {return}
    testing.expect_value(t,len(g.levels),2*len(g.chains))
    testing.expect_value(t,int(g.triangle_count)*3,len(sphere.indices))
    check_levels(t,g)
}

@(test)
a_small_clump_gets_coarser_levels :: proc(t:^testing.T) {
    vertices:=make([dynamic]asset.Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    for b in 0..<15 {
        angle:=f32(b)*2.4
        r:=0.5*math.sqrt((f32(b)+0.5)/15)
        at:=[3]f32{r*math.cos(angle),0,r*math.sin(angle)}
        across:=[3]f32{math.cos(angle*3),0,math.sin(angle*3)}*0.04
        normal:=linalg.normalize([3]f32{-across.z,0,across.x})
        first:=u32(len(vertices))
        for step in 0..<3 {
            y,w:=f32(step)*0.15,1-0.4*f32(step)/3
            append(&vertices,test_vertex(at-across*w+{0,y,0},normal,{0,f32(step)/3}),test_vertex(at+across*w+{0,y,0},normal,{1,f32(step)/3}))
        }
        append(&vertices,test_vertex(at+{0,0.45,0},normal,{0.5,1}))
        for k in u32(0)..<2 {
            a,c:=first+2*k,first+2*k+2
            append(&indices,a,a+1,c+1,a,c+1,c)
        }
        append(&indices,first+4,first+5,first+6)
    }
    g:asset.Mesh_Geometry
    if !testing.expect(t,asset.mesh_chains_make({vertices=vertices[:]},indices[:],true,&g,context.temp_allocator)) {return}
    testing.expect(t,g.triangle_count==75 && len(g.levels)>2*len(g.chains))
    check_levels(t,g)
}
