package importer

import "core:testing"
import "mirai:asset"

@(test)
oversized_material_parts_keep_source_ids_and_local_triangles :: proc(t:^testing.T) {
    mesh:=Imported_Mesh{
        vertices=make([]asset.Vertex,69*3,context.temp_allocator),
        indices=make([]u32,69*3,context.temp_allocator),
        slots=make([]Imported_Slot,69,context.temp_allocator),
        submeshes=make([]Submesh,69,context.temp_allocator),
        skin=make([]asset.Skin_Vertex,69*3,context.temp_allocator),
        morphs=[]asset.Morph_Target{{count=2}},
        morph_deltas=[]asset.Morph_Delta{{vertex=0},{vertex=69*3-1}},
    }
    for &slot,i in mesh.slots {
        slot.id=u32(100+i)
        mesh.submeshes[i]={first_index=u32(i*3),index_count=3,slot=u32(i)}
        for j in 0..<3 {
            at:=i*3+j
            mesh.indices[at]=u32(at)
            mesh.vertices[at]={position={f32(i),f32(j),f32(j&1)},material=u32(i)}
        }
    }
    for first:=0;first<len(mesh.slots);first+=asset.MESH_MAX_SLOTS {
        end:=min(first+asset.MESH_MAX_SLOTS,len(mesh.slots))
        part,ok,error:=mesh_material_part(mesh,first,end,context.temp_allocator)
        if !testing.expect(t,ok && error==nil) {return}
        testing.expect_value(t,part.slots[0].id,mesh.slots[first].id)
        testing.expect_value(t,len(part.vertices),3*(end-first))
        testing.expect_value(t,len(part.skin),len(part.vertices))
        testing.expect_value(t,part.bounds_min.x,f32(first))
        testing.expect_value(t,part.bounds_max.x,f32(end-1))
        for sub,i in part.submeshes {
            testing.expect_value(t,sub.slot,u32(i))
            testing.expect_value(t,part.vertices[part.indices[sub.first_index]].material,u32(i))
        }
        testing.expect_value(t,part.morphs[0].count,u32(first==0 || end==69))
        geometry:asset.Mesh_Geometry
        made:=asset.mesh_chains_make({vertices=part.vertices,skin=part.skin,flags=part.flags,morphs=part.morphs,morph_deltas=part.morph_deltas},part.indices,true,&geometry,context.temp_allocator)
        testing.expect(t,made && len(geometry.chains)>0 && geometry.triangle_count==u32(end-first))
        for run in geometry.runs {testing.expect(t,int(run.slot)<end-first)}
        if end==69 {testing.expect_value(t,part.morph_deltas[0].vertex,u32(len(part.vertices)-1))}
    }
    mesh.indices[0]=max(u32)
    _,ok,error:=mesh_material_part(mesh,0,32,context.temp_allocator)
    testing.expect(t,!ok && error==nil)
}
