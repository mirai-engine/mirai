package geom

import "core:math"
import "core:testing"

// A primitive welded by position: a closed surface with one vertex per point.
@(private) welded :: proc(out:^Mesh_Buffer,build:proc(out:^Mesh_Buffer)) {
    raw:Mesh_Buffer
    mesh_buffer_init(&raw)
    defer mesh_buffer_destroy(&raw)
    build(&raw)
    mesh_weld({positions=raw.positions[:],indices=raw.indices[:]},0,out)
}

// Simplifies into a slice of the temporary allocator.
@(private="file")
simplified :: proc(indices:[]u32,positions:[]Vec3,target_triangles:int,target_error:f32,options:Simplify_Options={},attributes:[]f32=nil,weights:[]f32=nil,vertex_lock:[]Simplify_Vertex=nil) -> (out:[]u32,error:f32,failed:Simplify_Error) {
    destination:=make([]u32,len(indices),context.temp_allocator)
    result:Simplify_Result
    result,failed=simplify(destination,indices,positions,target_triangles*3,target_error,options,attributes,weights,vertex_lock)
    return destination[:result.index_count],result.result_error,failed
}

@(private="file")
references :: proc(indices:[]u32,v:u32) -> bool {
    for index in indices {if index==v {return true}}
    return false
}

@(test)
simplify_empties_a_flat_sheet_and_keeps_its_outline :: proc(t:^testing.T) {
    sheet:Mesh_Buffer
    mesh_buffer_init(&sheet)
    defer mesh_buffer_destroy(&sheet)
    plane_build(&sheet,{4,2},16,8)
    testing.expect_value(t,len(sheet.indices)/3,256)
    // Within an error far below a cell, which nothing flat costs: the inside goes and the outline stays.
    out,error,failed:=simplified(sheet.indices[:],sheet.positions[:],0,1e-3,{.Error_Absolute})
    testing.expect_value(t,failed,Simplify_Error.None)
    testing.expectf(t,len(out)/3>=2 && len(out)/3<=8,"%d triangles are left of a flat sheet",len(out)/3)
    testing.expect(t,error<=1e-3)
    testing.expect(t,abs(mesh_area(sheet.positions[:],out)-8)<1e-5,"the sheet covers what it covered")
    lo,hi:=Vec3{max(f32),max(f32),max(f32)},Vec3{-max(f32),-max(f32),-max(f32)}
    for index in out {
        p:=sheet.positions[index]
        lo,hi={min(lo.x,p.x),min(lo.y,p.y),min(lo.z,p.z)},{max(hi.x,p.x),max(hi.y,p.y),max(hi.z,p.z)}
    }
    source_lo,source_hi:=mesh_bounds(sheet.positions[:])
    testing.expect(t,lo==source_lo && hi==source_hi)
    // The relative error is a share of the extent of the sheet, 4.
    relative,relative_error,_:=simplified(sheet.indices[:],sheet.positions[:],0,1e-3/4)
    testing.expect(t,len(relative)==len(out) && relative_error<=1e-3/4)
    testing.expect_value(t,simplify_scale(sheet.positions[:]),4)
}

@(test)
simplify_keeps_a_closed_surface_closed_and_close_to_its_shape :: proc(t:^testing.T) {
    ball:Mesh_Buffer
    mesh_buffer_init(&ball)
    defer mesh_buffer_destroy(&ball)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)})
    positions:=ball.positions[:]
    testing.expect_value(t,len(ball.indices)/3,1280)
    volume:=mesh_volume(positions,ball.indices[:])
    worst:=f32(0)
    for target in ([]int{640,200,40}) {
        out,error,failed:=simplified(ball.indices[:],positions,target,max(f32))
        testing.expect_value(t,failed,Simplify_Error.None)
        testing.expectf(t,len(out)/3<=target && len(out)/3>=target*9/10,"%d triangles for a target of %d",len(out)/3,target)
        testing.expect(t,mesh_is_closed(positions,out),"the surface is still a closed two-manifold")
        kept:=mesh_volume(positions,out)
        // No vertex moves, so the surface only loses what its flatter faces cut off.
        testing.expectf(t,kept<=volume && kept>volume*(target>=200?0.9:0.5),"%d triangles hold %v of %v",target,kept,volume)
        testing.expect(t,error>worst,"fewer triangles cost more")
        worst=error
    }
    // The error asked for bounds how far the surface moves: nothing collapses under the first cost.
    still,_,_:=simplified(ball.indices[:],positions,0,1e-4,{.Error_Absolute})
    testing.expect_value(t,len(still)/3,1280)
    some,some_error,_:=simplified(ball.indices[:],positions,0,0.05,{.Error_Absolute})
    testing.expect(t,len(some)/3<1280 && len(some)/3>40 && some_error<=0.05,"a small error allows some collapses")
    testing.expect(t,mesh_is_closed(positions,some))
}

@(test)
simplify_reduces_a_tessellated_box_to_its_faces_without_moving_them :: proc(t:^testing.T) {
    // A box of 6 x 6 x 6 cells: flat faces, straight edges, eight corners.
    N :: 6
    grid:Mesh_Buffer
    mesh_buffer_init(&grid)
    defer mesh_buffer_destroy(&grid)
    index:=make(map[[3]int]u32,context.temp_allocator)
    vertex :: proc(grid:^Mesh_Buffer,index:^map[[3]int]u32,p:[3]int) -> u32 {
        if found,ok:=index[p];ok {return found}
        index[p]=u32(len(grid.positions))
        append(&grid.positions,Vec3{f32(p.x),f32(p.y),f32(p.z)}/N)
        return index[p]
    }
    for axis in 0..<3 {
        u,v:=(axis+1)%3,(axis+2)%3
        for side in 0..<2 {
            for i in 0..<N {
                for j in 0..<N {
                    corner:[4][3]int
                    for k in 0..<4 {
                        corner[k][axis]=side*N
                        corner[k][u]=i+(k==1||k==2?1:0)
                        corner[k][v]=j+(k>=2?1:0)
                    }
                    a,b,c,d:=vertex(&grid,&index,corner[0]),vertex(&grid,&index,corner[1]),vertex(&grid,&index,corner[2]),vertex(&grid,&index,corner[3])
                    if side==1 {append(&grid.indices,a,b,c,a,c,d)} else {append(&grid.indices,a,c,b,a,d,c)}
                }
            }
        }
    }
    positions:=grid.positions[:]
    testing.expect(t,mesh_is_closed(positions,grid.indices[:]))
    out,error,_:=simplified(grid.indices[:],positions,0,1e-3,{.Error_Absolute})
    testing.expectf(t,len(out)/3<=16 && len(out)/3>=12,"%d of %d triangles are left",len(out)/3,len(grid.indices)/3)
    testing.expect(t,error<=1e-3)
    testing.expect(t,mesh_is_closed(positions,out))
    testing.expect(t,abs(mesh_volume(positions,out)-1)<1e-5,"no collapse moved a face")
}

// A bumpy height grid of n by n cells, one unit each; the vertices with
// column below split take a copy of their own on the seam at column split,
// with another uv, for the triangles left of it (split 0: no seam).
@(private="file") bumpy_grid :: proc(out:^Mesh_Buffer,n,split:int) {
    height :: proc(x,z:int) -> f32 {return f32((x*7+z*13)%5)*0.05+f32((x*x+z)%3)*0.04+f32(x)*0.1}
    for z in 0..=n {for x in 0..=n {
        append(&out.positions,Vec3{f32(x),height(x,z),f32(z)})
        append(&out.uvs,Vec2{f32(x),f32(z)}/f32(n))
    }}
    copies:=make([]u32,n+1,context.temp_allocator)
    if split>0 {for z in 0..=n {
        copies[z]=u32(len(out.positions))
        append(&out.positions,out.positions[split+(n+1)*z])
        append(&out.uvs,Vec2{-1,f32(z)/f32(n)})
    }}
    for z in 0..<n {for x in 0..<n {
        v :: proc(x,z,n,split:int,copies:[]u32,left:bool) -> u32 {
            if split>0 && left && x==split {return copies[z]}
            return u32(x+(n+1)*z)
        }
        left:=x<split
        a,b,c,d:=v(x,z,n,split,copies,left),v(x+1,z,n,split,copies,left),v(x,z+1,n,split,copies,left),v(x+1,z+1,n,split,copies,left)
        append(&out.indices,a,c,b,b,c,d)
    }}
}

// Whether a triangle has corners on both sides of x.
@(private="file") triangles_span :: proc(positions:[]Vec3,indices:[]u32,x:int) -> bool {
    for j:=0;j<len(indices);j+=3 {
        below,above:=false,false
        for index in indices[j:j+3] {
            p:=positions[index].x
            below||=p<f32(x)
            above||=p>f32(x)
        }
        if below && above {return true}
    }
    return false
}

// The edges of a mesh by position used other than twice, outside the square of n cells.
@(private="file") inner_open_edges :: proc(positions:[]Vec3,indices:[]u32,n:int) -> (open:int) {
    weld:=make([]u32,len(positions),context.temp_allocator)
    positions_weld(positions,0,weld)
    uses:=make(map[[2]u32]int,context.temp_allocator)
    for t:=0;t<len(indices);t+=3 {for k in 0..<3 {
        a,b:=weld[indices[t+k]],weld[indices[t+(k+1)%3]]
        uses[{min(a,b),max(a,b)}]+=1
    }}
    side :: proc(p:Vec3,n:int) -> bool {return p.x==0 || p.z==0 || p.x==f32(n) || p.z==f32(n)}
    for edge,count in uses {
        if count==2 {continue}
        a,b:=positions[edge[0]],positions[edge[1]]
        if count==1 && side(a,n) && side(b,n) && (a.x==b.x || a.z==b.z) {continue}
        open+=1
    }
    return
}

@(test)
simplify_keeps_the_outline_of_a_seam_of_uvs :: proc(t:^testing.T) {
    N :: 24
    grid:Mesh_Buffer;mesh_buffer_init(&grid);defer mesh_buffer_destroy(&grid)
    bumpy_grid(&grid,N,N/2)
    positions:=grid.positions[:]
    seam_first:=u32((N+1)*(N+1))
    attributes:=make([]f32,len(grid.uvs)*2,context.temp_allocator)
    for uv,v in grid.uvs {attributes[v*2],attributes[v*2+1]=uv.x,uv.y}
    weights:=[]f32{1,1}
    target:=len(grid.indices)/3/6
    // Permissive moves the vertices of the seam along it, each with the wedges of its side.
    for options in ([]Simplify_Options{{},{.Permissive}}) {
        out,_,failed:=simplified(grid.indices[:],positions,target,max(f32),options,attributes,weights)
        testing.expect_value(t,failed,Simplify_Error.None)
        testing.expect(t,len(out)/3<=target)
        // The copies on the seam belong to the left triangles, the vertices at the seam column to the right ones.
        for j:=0;j<len(out);j+=3 {
            left:=positions[out[j]].x+positions[out[j+1]].x+positions[out[j+2]].x<3*N/2
            for index in out[j:j+3] {
                on_left:=index>=seam_first || positions[index].x<N/2
                on_right:=index<seam_first && positions[index].x>=N/2
                testing.expectf(t,left?on_left:on_right,"%v: a corner of a %s triangle takes a vertex of the other side",options,left?"left":"right")
            }
        }
        testing.expect_value(t,inner_open_edges(positions,out,N),0)
        testing.expectf(t,!triangles_span(positions,out,N/2),"%v: a triangle crosses the seam of uvs",options)
    }
}

@(test)
simplify_stops_at_places_of_many_wedges_that_permissive_moves_unless_protected :: proc(t:^testing.T) {
    // A flat grid whose cells have vertices of their own, with a uv each: every inner place has four wedges.
    N :: 16
    positions:=make([dynamic]Vec3,context.temp_allocator)
    attributes:=make([dynamic]f32,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    for z in 0..<N {for x in 0..<N {
        first:=u32(len(positions))
        for corner in ([4][2]int{{0,0},{1,0},{0,1},{1,1}}) {
            append(&positions,Vec3{f32(x+corner.x),0,f32(z+corner.y)})
            append(&attributes,f32(x*N+z),f32(corner.x))
        }
        append(&indices,first,first+2,first+1,first+1,first+2,first+3)
    }}
    weights:=[]f32{0.01,0.01}
    target:=len(indices)/3/8
    stuck,_,_:=simplified(indices[:],positions[:],target,max(f32),{},attributes[:],weights)
    testing.expectf(t,len(stuck)/3>len(indices)/3/2,"seams that meet stop the regular simplifier: %d of %d",len(stuck)/3,len(indices)/3)
    crossed,_,_:=simplified(indices[:],positions[:],target,max(f32),{.Permissive},attributes[:],weights)
    testing.expectf(t,len(crossed)/3<=target,"Permissive reaches the target: %d for %d",len(crossed)/3,target)
    testing.expect(t,abs(mesh_area(positions[:],crossed)-N*N)<1e-3,"and still covers the grid")
    protect:=make([]Simplify_Vertex,len(positions),context.temp_allocator)
    for &p in protect {p={.Protect}}
    protected,_,_:=simplified(indices[:],positions[:],target,max(f32),{.Permissive},attributes[:],weights,protect)
    testing.expect_value(t,len(protected),len(stuck))
}

@(test)
simplify_with_a_locked_border_keeps_the_edges_parts_share_at_any_level :: proc(t:^testing.T) {
    N :: 32
    parts:[2]Mesh_Buffer
    for &part in parts {mesh_buffer_init(&part)}
    defer for &part in parts {mesh_buffer_destroy(&part)}
    whole:Mesh_Buffer;mesh_buffer_init(&whole);defer mesh_buffer_destroy(&whole)
    bumpy_grid(&whole,N,0)
    // Two parts by the triangles of each half, each with its own vertices.
    for t:=0;t<len(whole.indices);t+=3 {
        center:=(whole.positions[whole.indices[t]]+whole.positions[whole.indices[t+1]]+whole.positions[whole.indices[t+2]])/3
        part:=&parts[center.x<N/2 ? 0 : 1]
        for k in 0..<3 {
            append(&part.indices,u32(len(part.positions)))
            append(&part.positions,whole.positions[whole.indices[t+k]])
        }
    }
    welded_parts:[2]Mesh_Buffer
    for &part in welded_parts {mesh_buffer_init(&part)}
    defer for &part in welded_parts {mesh_buffer_destroy(&part)}
    for &part,which in parts {mesh_weld(mesh_buffer_view(&part),0,&welded_parts[which])}
    for shares in ([?][2]int{{1,1},{8,2},{2,64},{64,64}}) {
        all:Mesh_Buffer;mesh_buffer_init(&all,context.temp_allocator)
        for which in 0..<2 {
            source:=&welded_parts[which]
            out,_,failed:=simplified(source.indices[:],source.positions[:],len(source.indices)/3/shares[which],max(f32),{.Lock_Border})
            testing.expect_value(t,failed,Simplify_Error.None)
            if shares[which]>2 {testing.expectf(t,len(out)/3<len(source.indices)/3/2,"a part with a locked border still simplifies: %d",len(out)/3)}
            // Every vertex of the border of the part is still used.
            border,kept:=0,0
            for p,v in source.positions {
                if p.x!=0 && p.z!=0 && p.z!=N && p.x!=N && p.x!=N/2 {continue}
                border+=1
                if references(out,u32(v)) {kept+=1}
            }
            testing.expect_value(t,kept,border)
            first:=u32(len(all.positions))
            append(&all.positions,..source.positions[:])
            for index in out {append(&all.indices,index+first)}
        }
        testing.expectf(t,inner_open_edges(all.positions[:],all.indices[:],N)==0,"parts simplified to 1/%v open an edge between them",shares)
    }
}

@(test)
simplify_keeps_locked_vertices_and_prunes_small_pieces :: proc(t:^testing.T) {
    ball:Mesh_Buffer
    mesh_buffer_init(&ball)
    defer mesh_buffer_destroy(&ball)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)})
    lock:=make([]Simplify_Vertex,len(ball.positions),context.temp_allocator)
    for v in 0..<len(lock) {if v%7==0 {lock[v]={.Lock}}}
    out,_,_:=simplified(ball.indices[:],ball.positions[:],40,max(f32),{},nil,nil,lock)
    for v in 0..<len(lock) {
        if v%7==0 && !references(out,u32(v)) {testing.expectf(t,false,"locked vertex %d went away",v);break}
    }
    // A small ball beside a large one: Prune takes it away whole.
    pair:Mesh_Buffer
    mesh_buffer_init(&pair,context.temp_allocator)
    append(&pair.positions,..ball.positions[:])
    append(&pair.indices,..ball.indices[:])
    first:=u32(len(pair.positions))
    for p in ball.positions {append(&pair.positions,p*0.01+Vec3{3,0,0})}
    for index in ball.indices {append(&pair.indices,index+first)}
    target:=len(ball.indices)/3/4
    pruned,_,_:=simplified(pair.indices[:],pair.positions[:],target,max(f32),{.Prune})
    small:=0
    for index in pruned {if index>=first {small+=1}}
    testing.expect_value(t,small,0)
    testing.expect(t,len(pruned)/3<=target && len(pruned)/3>target/2)
    kept,_,_:=simplified(pair.indices[:],pair.positions[:],target,max(f32))
    small=0
    for index in kept {if index>=first {small+=1}}
    testing.expect(t,small>0,"without Prune each piece keeps its own triangles")
}

@(test)
simplify_of_a_sparse_part_is_that_of_the_part_alone :: proc(t:^testing.T) {
    torus:Mesh_Buffer
    mesh_buffer_init(&torus)
    defer mesh_buffer_destroy(&torus)
    welded(&torus,proc(out:^Mesh_Buffer) {torus_build(out,1,0.35,48,24)})
    // The triangles of one side of the torus, and that part with its own vertices in the order of first use.
    part:=make([dynamic]u32,context.temp_allocator)
    for j:=0;j<len(torus.indices);j+=3 {
        if torus.positions[torus.indices[j]].x>0.2 {append(&part,..torus.indices[j:j+3])}
    }
    alone:=make([dynamic]Vec3,context.temp_allocator)
    local:=make([dynamic]u32,context.temp_allocator)
    number:=make(map[u32]u32,context.temp_allocator)
    order:=make([dynamic]u32,context.temp_allocator)
    for index in part {
        at,found:=number[index]
        if !found {
            at=u32(len(alone))
            number[index]=at
            append(&alone,torus.positions[index])
            append(&order,index)
        }
        append(&local,at)
    }
    target:=len(part)/3/4
    sparse,sparse_error,_:=simplified(part[:],torus.positions[:],target,max(f32),{.Sparse,.Error_Absolute,.Lock_Border})
    dense,dense_error,_:=simplified(local[:],alone[:],target,max(f32),{.Error_Absolute,.Lock_Border})
    testing.expect(t,len(sparse)==len(dense) && sparse_error==dense_error)
    for index,at in dense {
        if order[index]!=sparse[at] {testing.expect(t,false,"the sparse result names other vertices");break}
    }
}

@(test)
simplify_refuses_broken_input_and_survives_degenerate_input :: proc(t:^testing.T) {
    out,_,failed:=simplified(nil,nil,4,0)
    testing.expect(t,failed==.None && len(out)==0)
    points:=[]Vec3{{0,0,0},{1,0,0},{0,1,0},{1,1,0},{0.5,0.5,1}}
    destination:[16]u32
    _,failed=simplify(destination[:],{0,1,9},points,0,0)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    _,failed=simplify(destination[:],{0,1},points,0,0)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    _,failed=simplify(destination[:],{0,1,2},points,-3,0)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    nan:=f32(0h7fc00000)
    _,failed=simplify(destination[:],{0,1,2},points,0,nan)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    _,failed=simplify(destination[:2],{0,1,2},points,0,0)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    _,failed=simplify(destination[:],{0,1,2},points,0,0,vertex_lock=make([]Simplify_Vertex,2,context.temp_allocator))
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    broken:=[]Vec3{{0,0,0},{1,0,0},{nan,0,0}}
    _,failed=simplify(destination[:],{0,1,2},broken,0,0)
    testing.expect_value(t,failed,Simplify_Error.Invalid_Mesh)
    _,failed=simplify(destination[:],{0,1,2},points,0,0,{},make([]f32,4,context.temp_allocator),[]f32{1})
    testing.expect_value(t,failed,Simplify_Error.Invalid_Attributes)
    _,failed=simplify(destination[:],{0,1,2},points,0,0,{},make([]f32,5,context.temp_allocator),[]f32{-1})
    testing.expect_value(t,failed,Simplify_Error.Invalid_Attributes)
    _,failed=simplify(destination[:],{0,1,2},points,0,0,{},make([]f32,5*33,context.temp_allocator),make([]f32,33,context.temp_allocator))
    testing.expect_value(t,failed,Simplify_Error.Invalid_Attributes)
    values:=[]f32{0,0,nan,0,0}
    _,failed=simplify(destination[:],{0,1,2},points,0,0,{},values,[]f32{1})
    testing.expect_value(t,failed,Simplify_Error.Invalid_Attributes)

    pose_points,pose_normals:=make([]Vec3,10,context.temp_allocator),make([]Vec3,10,context.temp_allocator)
    skin:=make([]Simplify_Skin,5,context.temp_allocator)
    wild:=make([]Vec3,10,context.temp_allocator)
    wild[7].y=nan
    for poses in ([]Simplify_Poses{
        {positions=pose_points[:4]},{normals=pose_normals},{skin=skin},{positions=pose_points,normals=pose_normals[:5]},
        {positions=pose_points,skin=skin[:4]},{positions=wild},{positions=pose_points,normals=wild},
    }) {
        _,failed=simplify(destination[:],{0,1,2},points,0,0,poses=poses)
        testing.expect_value(t,failed,Simplify_Error.Invalid_Poses)
    }
    _,failed=simplify(destination[:],{0,1,2},points,0,0,poses={positions=pose_points},out_positions=make([]Vec3,5,context.temp_allocator))
    testing.expect_value(t,failed,Simplify_Error.Invalid_Poses)
    for costs in ([][]f32{{1,1},{1,1,nan,1,1},{1,1,-1,1,1},{1,1,f32(0h7f800000),1,1}}) {
        _,failed=simplify(destination[:],{0,1,2},points,0,0,vertex_costs=costs)
        testing.expect_value(t,failed,Simplify_Error.Invalid_Attributes)
    }

    // Repeated corners, three triangles on one edge and every point in one place give valid indices.
    for indices in ([][]u32{{0,0,1,2,2,2,0,1,2},{0,1,2,1,0,3,0,1,4},{0,1,2,0,2,3,0,3,1,1,3,2}}) {
        result,_,shape_failed:=simplified(indices,points,0,max(f32),{.Permissive,.Prune})
        testing.expect(t,shape_failed==.None && len(result)%3==0)
        for index in result {testing.expect(t,int(index)<len(points))}
    }
    same:=[]Vec3{{1,1,1},{1,1,1},{1,1,1},{1,1,1}}
    for options in ([]Simplify_Options{{},{.Error_Absolute},{.Sparse,.Prune}}) {
        result,error,same_failed:=simplified({0,1,2,0,2,3,0,3,1,1,3,2},same,0,1,options)
        testing.expect(t,same_failed==.None && len(result)%3==0 && error==0)
    }
}

@(test)
simplify_is_deterministic_and_works_in_place :: proc(t:^testing.T) {
    torus:Mesh_Buffer
    mesh_buffer_init(&torus)
    defer mesh_buffer_destroy(&torus)
    welded(&torus,proc(out:^Mesh_Buffer) {torus_build(out,1,0.35,24,12)})
    first,first_error,_:=simplified(torus.indices[:],torus.positions[:],150,max(f32))
    second,second_error,_:=simplified(torus.indices[:],torus.positions[:],150,max(f32))
    in_place:=make([]u32,len(torus.indices),context.temp_allocator)
    copy(in_place,torus.indices[:])
    in_place_result,_:=simplify(in_place,in_place,torus.positions[:],150*3,max(f32))
    count,in_place_error:=in_place_result.index_count,in_place_result.result_error
    testing.expect(t,first_error==second_error && first_error==in_place_error && len(first)/3<=150)
    testing.expect(t,bytes_equal(first,second) && bytes_equal(first,in_place[:count]))
    testing.expect(t,mesh_is_closed(torus.positions[:],first),"a torus keeps its hole and stays closed")
}

// Exact squared distance from point p to triangle (a, b, c) in f64.
@(private="file")
point_triangle_dist_sq :: proc(p,a,b,c:Vec3) -> f64 {
    P:=[3]f64{f64(p.x),f64(p.y),f64(p.z)}
    A:=[3]f64{f64(a.x),f64(a.y),f64(a.z)}
    B:=[3]f64{f64(b.x),f64(b.y),f64(b.z)}
    C:=[3]f64{f64(c.x),f64(c.y),f64(c.z)}
    dot :: #force_inline proc(u,v:[3]f64) -> f64 {return u.x*v.x+u.y*v.y+u.z*v.z}
    ab,ac,ap:=B-A,C-A,P-A
    d1,d2:=dot(ab,ap),dot(ac,ap)
    if d1<=0 && d2<=0 {return dot(ap,ap)}
    bp:=P-B
    d3,d4:=dot(ab,bp),dot(ac,bp)
    if d3>=0 && d4<=d3 {return dot(bp,bp)}
    vc:=d1*d4-d3*d2
    if vc<=0 && d1>=0 && d3<=0 {
        v:=d1/(d1-d3)
        q:=A+ab*v-P
        return dot(q,q)
    }
    cp:=P-C
    d5,d6:=dot(ab,cp),dot(ac,cp)
    if d6>=0 && d5<=d6 {return dot(cp,cp)}
    vb:=d5*d2-d1*d6
    if vb<=0 && d2>=0 && d6<=0 {
        w:=d2/(d2-d6)
        q:=A+ac*w-P
        return dot(q,q)
    }
    va:=d3*d6-d5*d4
    if va<=0 && (d4-d3)>=0 && (d5-d6)>=0 {
        w:=(d4-d3)/((d4-d3)+(d5-d6))
        q:=B+(C-B)*w-P
        return dot(q,q)
    }
    denom:=1/(va+vb+vc)
    v:=vb*denom;w:=vc*denom
    q:=A+ab*v+ac*w-P
    return dot(q,q)
}

// Root-mean-square distance from triangle centroids of a simplified mesh to the
// dense reference triangle surface.
@(private="file")
surface_rms_error :: proc(ref_positions:[]Vec3,ref_indices:[]u32,positions:[]Vec3,indices:[]u32) -> f64 {
    if len(indices)==0 || len(ref_indices)==0 {return 0}
    sum_sq:f64
    samples:=0
    for t:=0;t<len(indices);t+=3 {
        a,b,c:=positions[indices[t]],positions[indices[t+1]],positions[indices[t+2]]
        centroid:=Vec3{(a.x+b.x+c.x)/3,(a.y+b.y+c.y)/3,(a.z+b.z+c.z)/3}
        best:=max(f64)
        for rt:=0;rt<len(ref_indices);rt+=3 {
            d:=point_triangle_dist_sq(centroid,ref_positions[ref_indices[rt]],ref_positions[ref_indices[rt+1]],ref_positions[ref_indices[rt+2]])
            if d<best {best=d}
        }
        sum_sq+=best
        samples+=1
    }
    return math.sqrt(sum_sq/f64(samples))
}

@(test)
simplify_optimal_placement_reduces_geometric_and_volume_error_on_curved_meshes :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        build:proc(out:^Mesh_Buffer),
        targets:[]int,
        max_volume_drift:f64,
    }
    cases:=[]Case{
        {
            name="icosphere",
            build=proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)},
            targets={320,120,40},
            max_volume_drift=0.02,
        },
        {
            name="torus",
            build=proc(out:^Mesh_Buffer) {torus_build(out,1,0.35,32,16)},
            targets={256,128},
            max_volume_drift=0.025,
        },
        {
            name="capsule",
            build=proc(out:^Mesh_Buffer) {capsule_build(out,0.4,1.2,24,12)},
            targets={160,64},
            max_volume_drift=0.02,
        },
        {
            name="organic_blob",
            build=proc(out:^Mesh_Buffer) {blob_build(out,{1.0,0.8,0.9},3,0.3,42)},
            targets={320,120},
            max_volume_drift=0.03,
        },
    }
    for tc in cases {
        mesh:Mesh_Buffer
        mesh_buffer_init(&mesh)
        defer mesh_buffer_destroy(&mesh)
        welded(&mesh,tc.build)
        positions:=mesh.positions[:]
        indices:=mesh.indices[:]
        orig_vol:=f64(mesh_volume(positions,indices))
        testing.expect(t,orig_vol>0)

        for target in tc.targets {
            sub_dst:=make([]u32,len(indices),context.temp_allocator)
            sub_res,sub_err:=simplify(sub_dst,indices,positions,target*3,max(f32),{.Error_Absolute})
            testing.expect_value(t,sub_err,Simplify_Error.None)

            opt_dst:=make([]u32,len(indices),context.temp_allocator)
            opt_pos:=make([]Vec3,len(positions),context.temp_allocator)
            opt_res,opt_err:=simplify(opt_dst,indices,positions,target*3,max(f32),{.Error_Absolute},out_positions=opt_pos)
            testing.expect_value(t,opt_err,Simplify_Error.None)

            // Determinism and in-place parity.
            ip_dst:=make([]u32,len(indices),context.temp_allocator)
            ip_pos:=make([]Vec3,len(positions),context.temp_allocator)
            copy(ip_dst,indices)
            copy(ip_pos,positions)
            ip_res,ip_err:=simplify(ip_dst,ip_dst,ip_pos,target*3,max(f32),{.Error_Absolute},out_positions=ip_pos)
            testing.expect_value(t,ip_err,Simplify_Error.None)
            testing.expect_value(t,ip_res,opt_res)
            testing.expect(t,bytes_equal(opt_dst[:opt_res.index_count],ip_dst[:ip_res.index_count]))
            testing.expect(t,bytes_equal(opt_pos,ip_pos))

            sub_idx:=sub_dst[:sub_res.index_count]
            opt_idx:=opt_dst[:opt_res.index_count]
            testing.expectf(t,len(opt_idx)/3<=target,"%s target %d: got %d tris",tc.name,target,len(opt_idx)/3)
            testing.expectf(t,mesh_is_closed(opt_pos,opt_idx),"%s target %d: placed mesh must stay closed",tc.name,target)
            for p in opt_pos {testing.expect(t,finite3(p))}

            sub_vol_err:=abs(f64(mesh_volume(positions,sub_idx))-orig_vol)/orig_vol
            opt_vol_err:=abs(f64(mesh_volume(opt_pos,opt_idx))-orig_vol)/orig_vol
            testing.expectf(t,opt_vol_err<sub_vol_err && opt_vol_err<=tc.max_volume_drift,
                "%s target %d: volume drift placed=%.5f vs subset=%.5f (limit %.3f)",tc.name,target,opt_vol_err,sub_vol_err,tc.max_volume_drift)

            sub_geom_err:=surface_rms_error(positions,indices,positions,sub_idx)
            opt_geom_err:=surface_rms_error(positions,indices,opt_pos,opt_idx)
            testing.expectf(t,opt_geom_err<sub_geom_err,
                "%s target %d: geometric RMS error placed=%.5f vs subset=%.5f",tc.name,target,opt_geom_err,sub_geom_err)
            testing.expectf(t,opt_res.position_error<=sub_res.position_error,
                "%s target %d: quadric position_error placed=%.5f vs subset=%.5f",tc.name,target,opt_res.position_error,sub_res.position_error)
        }
    }
}

@(test)
simplify_f64_quadrics_stay_accurate_on_large_offset_and_thin_meshes :: proc(t:^testing.T) {
    // 1) Large coordinate offset: translated unit icosphere far from origin.
    ball:Mesh_Buffer
    mesh_buffer_init(&ball)
    defer mesh_buffer_destroy(&ball)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)})
    offset:=Vec3{100000,-200000,300000}
    shifted:=make([]Vec3,len(ball.positions),context.temp_allocator)
    for p,i in ball.positions {shifted[i]=p+offset}
    orig_vol:=f64(mesh_volume(ball.positions[:],ball.indices[:]))

    opt_dst:=make([]u32,len(ball.indices),context.temp_allocator)
    opt_pos:=make([]Vec3,len(shifted),context.temp_allocator)
    res,err:=simplify(opt_dst,ball.indices[:],shifted,120*3,max(f32),{.Error_Absolute},out_positions=opt_pos)
    testing.expect_value(t,err,Simplify_Error.None)
    testing.expect(t,res.index_count/3<=120)
    testing.expect(t,mesh_is_closed(opt_pos,opt_dst[:res.index_count]))
    recentered:=make([]Vec3,len(opt_pos),context.temp_allocator)
    for p,i in opt_pos {recentered[i]=p-offset}
    vol_drift:=abs(f64(mesh_volume(recentered,opt_dst[:res.index_count]))-orig_vol)/orig_vol
    testing.expectf(t,vol_drift<0.02,"large-offset sphere volume drift %.5f",vol_drift)

    // 2) High-aspect thin curved sheet (1000 x 0.02 x 1000) with smooth UVs:
    // subtle height variation (2e-5 of extent) falls below f32 squared cancellation floor.
    N :: 16
    thin_pos:=make([dynamic]Vec3,context.temp_allocator)
    thin_uv:=make([dynamic]f32,context.temp_allocator)
    thin_idx:=make([dynamic]u32,context.temp_allocator)
    for z in 0..=N {for x in 0..=N {
        fx,fz:=f32(x)/N,f32(z)/N
        // Gentle parabolic dome of height 0.02 over a 1000-unit span.
        dx,dz:=fx-0.5,fz-0.5
        y:=0.02*(1-4*(dx*dx+dz*dz))
        append(&thin_pos,Vec3{fx*1000,y,fz*1000})
        append(&thin_uv,fx,fz)
    }}
    for z in 0..<N {for x in 0..<N {
        a:=u32(x+(N+1)*z);b:=a+1;c:=a+u32(N+1);d:=c+1
        append(&thin_idx,a,c,b,b,c,d)
    }}
    weights:=[]f32{1,1}
    thin_dst:=make([]u32,len(thin_idx),context.temp_allocator)
    thin_out_pos:=make([]Vec3,len(thin_pos),context.temp_allocator)
    thin_out_uv:=make([]f32,len(thin_uv),context.temp_allocator)
    // Error bound 1e-4 (smaller than the 0.02 dome height): must not flatten dome into 2 triangles.
    thin_res,thin_err:=simplify(thin_dst,thin_idx[:],thin_pos[:],2*3,1e-4,{.Error_Absolute,.Lock_Border},thin_uv[:],weights,nil,thin_out_pos,thin_out_uv)
    testing.expect_value(t,thin_err,Simplify_Error.None)
    testing.expectf(t,thin_res.index_count/3>8,"thin curved dome must not collapse flat under tight absolute error: got %d tris",thin_res.index_count/3)
    testing.expect(t,thin_res.position_error<=1e-4)
    for p in thin_out_pos {testing.expect(t,finite3(p))}
    for uv in thin_out_uv {testing.expect(t,uv-uv==0)}
}

@(test)
simplify_optimal_placement_preserves_locked_border_seam_and_sparse_constraints :: proc(t:^testing.T) {
    // 1) Locked vertices never move even when surrounding interior manifold vertices optimize.
    ball:Mesh_Buffer
    mesh_buffer_init(&ball)
    defer mesh_buffer_destroy(&ball)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)})
    lock:=make([]Simplify_Vertex,len(ball.positions),context.temp_allocator)
    for v in 0..<len(lock) {if v%9==0 {lock[v]={.Lock}}}
    ball_dst:=make([]u32,len(ball.indices),context.temp_allocator)
    ball_pos:=make([]Vec3,len(ball.positions),context.temp_allocator)
    ball_res,ball_err:=simplify(ball_dst,ball.indices[:],ball.positions[:],120*3,max(f32),{.Error_Absolute},nil,nil,lock,ball_pos)
    testing.expect_value(t,ball_err,Simplify_Error.None)
    moved_unlocked:=0
    for p,v in ball.positions {
        if .Lock in lock[v] {
            testing.expect(t,ball_pos[v]==p,"locked vertex moved")
            testing.expect(t,references(ball_dst[:ball_res.index_count],u32(v)),"locked vertex disappeared")
        } else if ball_pos[v]!=p {
            moved_unlocked+=1
        }
    }
    testing.expect(t,moved_unlocked>0,"interior unlocked vertices should move with optimal placement")

    // 2) Seam and border vertices keep exact positions while interior vertices optimize.
    // With Permissive, Protect keeps the UV seam from collapsing onto locked border corners.
    N :: 24
    grid:Mesh_Buffer;mesh_buffer_init(&grid);defer mesh_buffer_destroy(&grid)
    bumpy_grid(&grid,N,N/2)
    uvs:=make([]f32,len(grid.uvs)*2,context.temp_allocator)
    for uv,v in grid.uvs {uvs[v*2],uvs[v*2+1]=uv.x,uv.y}
    seam_protect:=make([]Simplify_Vertex,len(grid.positions),context.temp_allocator)
    for p,v in grid.positions {if p.x==f32(N/2) {seam_protect[v]={.Protect}}}
    weights:=[]f32{1,1}
    target:=len(grid.indices)/3/4
    for options in ([]Simplify_Options{{.Lock_Border},{.Lock_Border,.Permissive}}) {
        g_dst:=make([]u32,len(grid.indices),context.temp_allocator)
        g_pos:=make([]Vec3,len(grid.positions),context.temp_allocator)
        g_uv:=make([]f32,len(uvs),context.temp_allocator)
        locks:=.Permissive in options?seam_protect:nil
        g_res,g_err:=simplify(g_dst,grid.indices[:],grid.positions[:],target*3,max(f32),options,uvs,weights,locks,g_pos,g_uv)
        testing.expect_value(t,g_err,Simplify_Error.None)
        testing.expect(t,g_res.index_count/3<=target)
        out:=g_dst[:g_res.index_count]
        for p,v in grid.positions {
            on_border:=p.x==0 || p.z==0 || p.x==f32(N) || p.z==f32(N)
            on_seam:=p.x==f32(N/2)
            if on_border || on_seam {
                testing.expectf(t,g_pos[v]==p,"%v: border/seam vertex %d moved",options,v)
                testing.expectf(t,g_uv[v*2]==uvs[v*2] && g_uv[v*2+1]==uvs[v*2+1],"%v: border/seam uv %d changed",options,v)
            }
        }
        testing.expect_value(t,inner_open_edges(g_pos,out,N),0)
        testing.expectf(t,!triangles_span(g_pos,out,N/2),"%v: a triangle crosses the seam of uvs",options)
    }

    // 3) Sparse mode with out_positions matches dense placement and leaves untouched vertices exact.
    torus:Mesh_Buffer
    mesh_buffer_init(&torus)
    defer mesh_buffer_destroy(&torus)
    welded(&torus,proc(out:^Mesh_Buffer) {torus_build(out,1,0.35,32,16)})
    part:=make([dynamic]u32,context.temp_allocator)
    in_part:=make([]bool,len(torus.positions),context.temp_allocator)
    for j:=0;j<len(torus.indices);j+=3 {
        if torus.positions[torus.indices[j]].x>0.2 {
            for k in 0..<3 {
                idx:=torus.indices[j+k]
                append(&part,idx)
                in_part[idx]=true
            }
        }
    }
    alone:=make([dynamic]Vec3,context.temp_allocator)
    local:=make([dynamic]u32,context.temp_allocator)
    number:=make(map[u32]u32,context.temp_allocator)
    order:=make([dynamic]u32,context.temp_allocator)
    for idx in part {
        at,found:=number[idx]
        if !found {
            at=u32(len(alone))
            number[idx]=at
            append(&alone,torus.positions[idx])
            append(&order,idx)
        }
        append(&local,at)
    }
    sp_target:=len(part)/3/3
    sp_dst:=make([]u32,len(part),context.temp_allocator)
    sp_pos:=make([]Vec3,len(torus.positions),context.temp_allocator)
    sp_res,sp_err:=simplify(sp_dst,part[:],torus.positions[:],sp_target*3,max(f32),{.Sparse,.Error_Absolute,.Lock_Border},out_positions=sp_pos)
    testing.expect_value(t,sp_err,Simplify_Error.None)

    dn_dst:=make([]u32,len(local),context.temp_allocator)
    dn_pos:=make([]Vec3,len(alone),context.temp_allocator)
    dn_res,dn_err:=simplify(dn_dst,local[:],alone[:],sp_target*3,max(f32),{.Error_Absolute,.Lock_Border},out_positions=dn_pos)
    testing.expect_value(t,dn_err,Simplify_Error.None)
    testing.expect_value(t,sp_res,dn_res)
    for idx,at in dn_dst[:dn_res.index_count] {
        testing.expect_value(t,order[idx],sp_dst[at])
    }
    for orig,local_i in order {
        testing.expect_value(t,sp_pos[orig],dn_pos[local_i])
    }
    for p,v in torus.positions {
        if !in_part[v] {testing.expect_value(t,sp_pos[v],p)}
    }

    // 4) Validation of out_positions and out_attributes.
    points:=[]Vec3{{0,0,0},{1,0,0},{0,1,0}}
    dst:[3]u32
    short_pos:[2]Vec3
    attrs:=[]f32{0,1,2}
    short_attrs:[2]f32
    _,err1:=simplify(dst[:],{0,1,2},points,0,0,out_positions=short_pos[:])
    testing.expect_value(t,err1,Simplify_Error.Invalid_Mesh)
    _,err2:=simplify(dst[:],{0,1,2},points,0,0,{},attrs,[]f32{1},nil,nil,attrs)
    testing.expect_value(t,err2,Simplify_Error.Invalid_Attributes)
    full_pos:[3]Vec3
    _,err3:=simplify(dst[:],{0,1,2},points,0,0,{},attrs,[]f32{1},nil,full_pos[:],short_attrs[:])
    testing.expect_value(t,err3,Simplify_Error.Invalid_Attributes)
}

@(test)
simplify_optimal_placement_falls_back_safely_on_sharp_and_degenerate_geometry :: proc(t:^testing.T) {
    // 1) Tessellated box: sharp corners and flat faces stay exact under optimal placement.
    N :: 6
    grid:Mesh_Buffer
    mesh_buffer_init(&grid)
    defer mesh_buffer_destroy(&grid)
    index:=make(map[[3]int]u32,context.temp_allocator)
    vertex :: proc(grid:^Mesh_Buffer,index:^map[[3]int]u32,p:[3]int) -> u32 {
        if found,ok:=index[p];ok {return found}
        index[p]=u32(len(grid.positions))
        append(&grid.positions,Vec3{f32(p.x),f32(p.y),f32(p.z)}/N)
        return index[p]
    }
    for axis in 0..<3 {
        u,v:=(axis+1)%3,(axis+2)%3
        for side in 0..<2 {
            for i in 0..<N {for j in 0..<N {
                corner:[4][3]int
                for k in 0..<4 {
                    corner[k][axis]=side*N
                    corner[k][u]=i+(k==1||k==2?1:0)
                    corner[k][v]=j+(k>=2?1:0)
                }
                a,b,c,d:=vertex(&grid,&index,corner[0]),vertex(&grid,&index,corner[1]),vertex(&grid,&index,corner[2]),vertex(&grid,&index,corner[3])
                if side==1 {append(&grid.indices,a,b,c,a,c,d)} else {append(&grid.indices,a,c,b,a,d,c)}
            }}
        }
    }
    box_dst:=make([]u32,len(grid.indices),context.temp_allocator)
    box_pos:=make([]Vec3,len(grid.positions),context.temp_allocator)
    box_res,box_err:=simplify(box_dst,grid.indices[:],grid.positions[:],0,1e-3,{.Error_Absolute},out_positions=box_pos)
    testing.expect_value(t,box_err,Simplify_Error.None)
    testing.expectf(t,box_res.index_count/3>=12 && box_res.index_count/3<=16,"box left %d tris",box_res.index_count/3)
    testing.expect(t,mesh_is_closed(box_pos,box_dst[:box_res.index_count]))
    testing.expect(t,abs(mesh_volume(box_pos,box_dst[:box_res.index_count])-1)<1e-4)

    // 2) Coplanar flat sheet with optimal placement keeps area and outline.
    sheet:Mesh_Buffer
    mesh_buffer_init(&sheet)
    defer mesh_buffer_destroy(&sheet)
    plane_build(&sheet,{4,2},16,8)
    s_dst:=make([]u32,len(sheet.indices),context.temp_allocator)
    s_pos:=make([]Vec3,len(sheet.positions),context.temp_allocator)
    s_res,s_err:=simplify(s_dst,sheet.indices[:],sheet.positions[:],0,1e-3,{.Error_Absolute},out_positions=s_pos)
    testing.expect_value(t,s_err,Simplify_Error.None)
    testing.expect(t,s_res.index_count/3>=2 && s_res.index_count/3<=8)
    testing.expect(t,abs(mesh_area(s_pos,s_dst[:s_res.index_count])-8)<1e-4)

    // 3) Degenerate coincident points and non-manifold fan never produce NaN/Inf.
    same:=[]Vec3{{1,1,1},{1,1,1},{1,1,1},{1,1,1}}
    d_dst:[12]u32
    d_pos:[4]Vec3
    d_res,d_err:=simplify(d_dst[:],{0,1,2,0,2,3,0,3,1,1,3,2},same,0,1,{.Error_Absolute},out_positions=d_pos[:])
    testing.expect_value(t,d_err,Simplify_Error.None)
    testing.expect_value(t,d_res.result_error,0)
    for p in d_pos {testing.expect(t,finite3(p))}

    // 4) Thin double-sided sheet (opposing normals cancel nv) falls back cleanly.
    shell_pos:=make([dynamic]Vec3,context.temp_allocator)
    shell_idx:=make([dynamic]u32,context.temp_allocator)
    M :: 8
    for layer in 0..<2 {
        y:=f32(layer)*1e-4
        for z in 0..=M {for x in 0..=M {append(&shell_pos,Vec3{f32(x),y,f32(z)})}}
    }
    ring:=(M+1)*(M+1)
    for z in 0..<M {for x in 0..<M {
        a:=u32(x+(M+1)*z);b:=a+1;c:=a+u32(M+1);d:=c+1
        append(&shell_idx,a,c,b,b,c,d)
        a2,b2,c2,d2:=a+u32(ring),b+u32(ring),c+u32(ring),d+u32(ring)
        append(&shell_idx,a2,b2,c2,b2,d2,c2)
    }}
    sh_dst:=make([]u32,len(shell_idx),context.temp_allocator)
    sh_pos:=make([]Vec3,len(shell_pos),context.temp_allocator)
    sh_res,sh_err:=simplify(sh_dst,shell_idx[:],shell_pos[:],16*3,max(f32),{.Error_Absolute,.Lock_Border},out_positions=sh_pos)
    testing.expect_value(t,sh_err,Simplify_Error.None)
    testing.expect(t,sh_res.index_count%3==0 && sh_res.index_count>0)
    for p in sh_pos {
        testing.expect(t,finite3(p))
        testing.expect(t,p.x>=-1 && p.x<=f32(M)+1 && p.y>=-1 && p.y<=1 && p.z>=-1 && p.z<=f32(M)+1)
    }

    // 5) Extreme finite coordinates (near +-max(f32)) stay finite without overflow.
    big:=f32(1e37)
    extreme:=[]Vec3{{-big,-big,0},{big,-big,0},{0,big,0},{0,0,big}}
    e_dst:[12]u32
    e_pos:[4]Vec3
    _,e_err:=simplify(e_dst[:],{0,1,2,0,2,3,0,3,1,1,3,2},extreme,6,max(f32),{.Error_Absolute},out_positions=e_pos[:])
    testing.expect_value(t,e_err,Simplify_Error.None)
    for p in e_pos {testing.expect(t,finite3(p))}
}

// The edges by position more than two triangles share, and the triangles with the corners of another.
@(private="file")
manifold_defects :: proc(positions:[]Vec3,indices:[]u32) -> (branches,twins:int) {
    weld:=make([]u32,len(positions),context.temp_allocator)
    positions_weld(positions,0,weld)
    edges:=make(map[[2]u32]int,context.temp_allocator)
    faces:=make(map[[3]u32]int,context.temp_allocator)
    for j:=0;j<len(indices);j+=3 {
        a,b,c:=weld[indices[j]],weld[indices[j+1]],weld[indices[j+2]]
        low,high:=min(a,b,c),max(a,b,c)
        middle:=a~b~c~low~high
        faces[{low,middle,high}]+=1
        for edge in ([3][2]u32{{low,middle},{middle,high},{low,high}}) {edges[edge]+=1}
    }
    for _,count in edges {if count>2 {branches+=1}}
    for _,count in faces {if count>1 {twins+=1}}
    return
}

@(test)
simplify_keeps_a_surface_manifold_when_asked :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        build:proc(out:^Mesh_Buffer),
        target:int,
        options:Simplify_Options,
        closed:bool,
    }
    cases:=[]Case{
        // A small closed piece (a tooth, a stud) folds flat onto itself.
        {"ball",proc(out:^Mesh_Buffer) {icosphere_build(out,1,2)},2,{},true},
        {"box",proc(out:^Mesh_Buffer) {cube_build(out)},2,{},true},
        // The rings across a thin tube or its hole meet: a branch, which is no fold.
        {"ring",proc(out:^Mesh_Buffer) {torus_build(out,1,0.1,24,6)},12,{},true},
        {"ring by parts",proc(out:^Mesh_Buffer) {torus_build(out,1,0.35,24,12)},2,{.Sparse,.Permissive},true},
        {"strip",proc(out:^Mesh_Buffer) {plane_build(out,{4,0.5},16,2)},0,{.Permissive},false},
    }
    broken:=0
    for c in cases {
        mesh:Mesh_Buffer
        mesh_buffer_init(&mesh)
        defer mesh_buffer_destroy(&mesh)
        welded(&mesh,c.build)
        positions:=mesh.positions[:]
        free,_,_:=simplified(mesh.indices[:],positions,c.target,max(f32),c.options)
        branches,twins:=manifold_defects(positions,free)
        if branches+twins>0 {broken+=1}
        kept,_,failed:=simplified(mesh.indices[:],positions,c.target,max(f32),c.options+{.Keep_Manifold})
        testing.expect_value(t,failed,Simplify_Error.None)
        branches,twins=manifold_defects(positions,kept)
        testing.expectf(t,branches==0 && twins==0,"%s: %d edges of more than two triangles and %d triangles twice",c.name,branches,twins)
        testing.expectf(t,len(kept)>0 && len(kept)<len(mesh.indices),"%s: %d of %d triangles",c.name,len(kept)/3,len(mesh.indices)/3)
        if c.closed {testing.expectf(t,mesh_is_closed(positions,kept),"%s stays closed with %d triangles",c.name,len(kept)/3)}
    }
    testing.expectf(t,broken>=3,"without the option %d of the cases break",broken)
}

// A straight limb of rings along X with a joint at the middle, and it bent there by some angles.
@(private="file")
Limb :: struct {
    positions,normals:[]Vec3,
    indices:[]u32,
    skin:[]Simplify_Skin,
    posed,posed_normals:[]Vec3,
}

@(private="file")
limb_make :: proc(rings,sides:int,angles:[]f32) -> (limb:Limb) {
    count:=rings*sides
    limb.positions,limb.normals=make([]Vec3,count,context.temp_allocator),make([]Vec3,count,context.temp_allocator)
    limb.skin=make([]Simplify_Skin,count,context.temp_allocator)
    limb.posed,limb.posed_normals=make([]Vec3,count*len(angles),context.temp_allocator),make([]Vec3,count*len(angles),context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    for i in 0..<count {
        ring,side:=i/sides,i%sides
        x:=f32(ring)/f32(rings-1)*2-1
        a:=f32(side)/f32(sides)*math.TAU
        n:=Vec3{0,math.cos(a),math.sin(a)}
        limb.positions[i],limb.normals[i]=Vec3{x,0,0}+n*0.2,n
        w:=clamp(x*2+0.5,0,1)
        second:=u8(math.round(w*255))
        limb.skin[i]={joints={3,7,0,0,0,0,0,0},weights={255-second,second,0,0,0,0,0,0}}
        for angle,k in angles {
            turned :: proc(v:Vec3,angle,w:f32) -> Vec3 {
                c,s:=math.cos(angle),math.sin(angle)
                return v*(1-w)+Vec3{v.x*c-v.y*s,v.x*s+v.y*c,v.z}*w
            }
            limb.posed[k*count+i]=turned(limb.positions[i],angle,w)
            bent:=turned(n,angle,w)
            limb.posed_normals[k*count+i]=bent/math.sqrt(bent.x*bent.x+bent.y*bent.y+bent.z*bent.z)
        }
    }
    for ring in 0..<rings-1 {
        for side in 0..<sides {
            a,b:=u32(ring*sides+side),u32(ring*sides+(side+1)%sides)
            append(&indices,a,b,a+u32(sides),b,b+u32(sides),a+u32(sides))
        }
    }
    limb.indices=indices[:]
    return
}

// The error of a surface against another both ways, at the centers of their triangles.
@(private="file")
surfaces_apart :: proc(positions:[]Vec3,a,b:[]u32) -> f64 {
    return max(surface_rms_error(positions,a,positions,b),surface_rms_error(positions,b,positions,a))
}

@(test)
simplify_by_poses_keeps_the_bend_the_mesh_at_rest_hides :: proc(t:^testing.T) {
    limb:=limb_make(33,16,{-1.9,1.2})
    count:=len(limb.positions)
    held_out:=limb_make(33,16,{-1.5,0.8,1.6})
    Case :: struct {
        name:string,
        poses:Simplify_Poses,
        gain:f64, // the error in poses is at most this share of that without them
    }
    cases:=[]Case{
        {"positions",{positions=limb.posed},0.5},
        {"positions and normals",{positions=limb.posed,normals=limb.posed_normals},0.5},
        {"all",{positions=limb.posed,normals=limb.posed_normals,skin=limb.skin},0.5},
    }
    for target in ([]int{160,96}) {
        rest,_,_:=simplified(limb.indices,limb.positions,target,max(f32))
        for c in cases {
            destination:=make([]u32,len(limb.indices),context.temp_allocator)
            result,failed:=simplify(destination,limb.indices,limb.positions,target*3,max(f32),poses=c.poses)
            testing.expect_value(t,failed,Simplify_Error.None)
            by_poses:=destination[:result.index_count]
            testing.expectf(t,len(by_poses)<=target*3 && len(by_poses)>=len(rest)*9/10,"%s: as many triangles, %d and %d",c.name,len(by_poses)/3,len(rest)/3)
            for given,seen in ([2]Limb{limb,held_out}) {
                before,after:f64
                for first:=0;first<len(given.posed);first+=count {
                    pose:=given.posed[first:][:count]
                    before=max(before,surfaces_apart(pose,limb.indices,rest))
                    after=max(after,surfaces_apart(pose,limb.indices,by_poses))
                }
                testing.expectf(t,after<before*c.gain,"%s at %d triangles, poses %s: an error of %.5f against %.5f",c.name,target,seen==0?"given":"held out",after,before)
            }
            testing.expectf(t,result.position_error<=result.result_error && surfaces_apart(limb.positions,limb.indices,by_poses)<0.04,"%s: at rest it stays close, %v",c.name,result)
        }
    }
    // Of a part of a mesh and by the pose at rest alone, the poses are those of the vertices it names.
    shifted:=make([]Vec3,count+5,context.temp_allocator)
    shifted_posed:=make([]Vec3,2*(count+5),context.temp_allocator)
    skin:=make([]Simplify_Skin,count+5,context.temp_allocator)
    indices:=make([]u32,len(limb.indices),context.temp_allocator)
    copy(shifted[5:],limb.positions);copy(skin[5:],limb.skin)
    for k in 0..<2 {copy(shifted_posed[k*(count+5)+5:],limb.posed[k*count:][:count])}
    for index,i in limb.indices {indices[i]=index+5}
    whole,part:=make([]u32,len(indices),context.temp_allocator),make([]u32,len(indices),context.temp_allocator)
    a,_:=simplify(whole,limb.indices,limb.positions,300,max(f32),poses={positions=limb.posed,skin=limb.skin})
    b,_:=simplify(part,indices,shifted,300,max(f32),{.Sparse},poses={positions=shifted_posed,skin=skin})
    testing.expect(t,a==b)
    for index,i in whole[:a.index_count] {testing.expect(t,part[i]==index+5)}
}

@(test)
simplify_leaves_more_where_vertices_cost_more :: proc(t:^testing.T) {
    ball:Mesh_Buffer
    mesh_buffer_init(&ball)
    defer mesh_buffer_destroy(&ball)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,3)})
    positions:=ball.positions[:]
    costs,ones:=make([]f32,len(positions),context.temp_allocator),make([]f32,len(positions),context.temp_allocator)
    for p,v in positions {costs[v],ones[v]=p.x>0?5:1,1}
    right :: proc(positions:[]Vec3,indices:[]u32) -> (count:int) {
        for j:=0;j<len(indices);j+=3 {if positions[indices[j]].x+positions[indices[j+1]].x+positions[indices[j+2]].x>0 {count+=1}}
        return
    }
    TARGET :: 300
    even,even_error,_:=simplified(ball.indices[:],positions,TARGET,max(f32))
    destination:=make([]u32,len(ball.indices),context.temp_allocator)
    result,failed:=simplify(destination,ball.indices[:],positions,TARGET*3,max(f32),vertex_costs=ones)
    testing.expect(t,failed==.None && bytes_equal(destination[:result.index_count],even) && result.result_error==even_error,"costs of 1 change nothing")
    result,failed=simplify(destination,ball.indices[:],positions,TARGET*3,max(f32),vertex_costs=costs)
    testing.expect_value(t,failed,Simplify_Error.None)
    kept:=destination[:result.index_count]
    testing.expectf(t,right(positions,kept)*10>len(kept)/3*7,"the dear half keeps %d of %d triangles",right(positions,kept),len(kept)/3)
    testing.expect(t,result.position_error<result.result_error,"the distance moved has no cost in it")
    // Placed at the best points the costs weigh the same.
    placed:=make([]Vec3,len(positions),context.temp_allocator)
    result,failed=simplify(destination,ball.indices[:],positions,TARGET*3,max(f32),out_positions=placed,vertex_costs=costs)
    kept=destination[:result.index_count]
    testing.expectf(t,failed==.None && right(placed,kept)*10>len(kept)/3*7,"placed, it keeps %d of %d",right(placed,kept),len(kept)/3)
}

@(test)
simplify_by_poses_holds_vertices_other_joints_move :: proc(t:^testing.T) {
    sheet:Mesh_Buffer
    mesh_buffer_init(&sheet)
    defer mesh_buffer_destroy(&sheet)
    plane_build(&sheet,{4,4},8,8)
    count:=len(sheet.positions)
    skin:=make([]Simplify_Skin,count,context.temp_allocator)
    Case :: struct {name:string,joint:proc(v:int) -> u16,held:bool}
    for c in ([]Case{
        {"one joint, in any slot",proc(v:int) -> u16 {return 5},false},
        {"a joint each",proc(v:int) -> u16 {return u16(v)},true},
    }) {
        for &s,v in skin {
            s={}
            s.joints[v%8],s.weights[v%8]=c.joint(v),255
        }
        destination:=make([]u32,len(sheet.indices),context.temp_allocator)
        // Flat in every pose: only the joints cost.
        result,failed:=simplify(destination,sheet.indices[:],sheet.positions[:],0,0.005,poses={positions=sheet.positions[:],skin=skin})
        testing.expect_value(t,failed,Simplify_Error.None)
        testing.expectf(t,c.held?result.index_count==len(sheet.indices):result.index_count<=8*3,"%s: %d triangles",c.name,result.index_count/3)
    }
}
