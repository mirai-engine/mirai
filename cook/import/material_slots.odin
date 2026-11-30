package importer

import "core:mem"
import "mirai:asset"

// One contiguous range of an imported mesh's material slots. Vertex and delta
// indices are local to the part. Slot ids still name the source materials.
mesh_material_part :: proc(mesh:Imported_Mesh,first,end:int,allocator:=context.allocator) -> (
    part:Imported_Mesh,valid:bool,error:mem.Allocator_Error,
) {
    if first<0 || end<=first || end>len(mesh.slots) || end-first>asset.MESH_MAX_SLOTS ||
       len(mesh.skin)>0 && len(mesh.skin)!=len(mesh.vertices) {return {},false,nil}
    remap:=make([]u32,len(mesh.vertices),context.temp_allocator) or_return
    vertices:=make([dynamic]asset.Vertex,allocator) or_return
    defer if !valid {delete(vertices)}
    skin:=make([dynamic]asset.Skin_Vertex,allocator) or_return
    defer if !valid {delete(skin)}
    indices:=make([dynamic]u32,allocator) or_return
    defer if !valid {delete(indices)}
    submeshes:=make([dynamic]Submesh,allocator) or_return
    defer if !valid {delete(submeshes)}
    for vertex,i in mesh.vertices {
        if int(vertex.material)<first || int(vertex.material)>=end {continue}
        remap[i]=u32(len(vertices))
        v:=vertex
        v.material-=u32(first)
        append(&vertices,v) or_return
        if len(mesh.skin)>0 {append(&skin,mesh.skin[i]) or_return}
    }
    for sub in mesh.submeshes {
        if int(sub.slot)<first || int(sub.slot)>=end {continue}
        if u64(sub.first_index)+u64(sub.index_count)>u64(len(mesh.indices)) {return {},false,nil}
        next:=sub
        next.slot-=u32(first)
        next.first_index=u32(len(indices))
        for index in mesh.indices[sub.first_index:][:sub.index_count] {
            if int(index)>=len(mesh.vertices) || mesh.vertices[index].material!=sub.slot {
                return {},false,nil
            }
            append(&indices,remap[index]) or_return
        }
        append(&submeshes,next) or_return
    }
    morphs:=make([dynamic]asset.Morph_Target,0,len(mesh.morphs),allocator) or_return
    defer if !valid {delete(morphs)}
    deltas:=make([dynamic]asset.Morph_Delta,allocator) or_return
    defer if !valid {delete(deltas)}
    if len(indices)==0 {return {},false,nil}
    for target in mesh.morphs {
        if u64(target.first)+u64(target.count)>u64(len(mesh.morph_deltas)) {return {},false,nil}
        next:=target
        next.first=u32(len(deltas))
        for delta in mesh.morph_deltas[target.first:][:target.count] {
            if int(delta.vertex)>=len(mesh.vertices) {return {},false,nil}
            slot:=int(mesh.vertices[delta.vertex].material)
            if slot<first || slot>=end {continue}
            d:=delta
            d.vertex=remap[d.vertex]
            append(&deltas,d) or_return
        }
        next.count=u32(len(deltas))-next.first
        append(&morphs,next) or_return
    }
    part=mesh
    part.vertices,part.skin,part.indices=vertices[:],skin[:],indices[:]
    part.submeshes,part.slots=submeshes[:],mesh.slots[first:end]
    part.morphs,part.morph_deltas=morphs[:],deltas[:]
    part.bounds_min,part.bounds_max=asset.mesh_bounds(part.vertices)
    part.collision,part.outlines,part.cooked={},{},nil
    return part,true,nil
}
