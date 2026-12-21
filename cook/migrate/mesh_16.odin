package migrate

import "core:mem"
import "mirai:asset"
import mm "mirai:std/math"

// Version 15 stored the same vertex repeatedly at cluster boundaries, with
// copies for every coarser level as well. Decode only the finest cut and let
// the current cooker derive all contractions and error bounds afresh, as
// version 16 for the steps after it.
@(private)
mesh_16 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_for_migration(&file,old.data,asset.KIND_MESH,15) or_return
    defer asset.asset_close(&file)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    optional :: proc(a:^asset.Asset,types:^asset.Types,name:string,$T:typeid,column:="") -> (rows:[]T,error:asset.Error) {
        if _,found:=asset.asset_table(a,name);!found {return nil,.None}
        return asset.asset_rows(a,types,name,column,T,whole=true)
    }
    info:=asset.asset_row(&file,&types,"mesh",Mesh_Info,whole=true) or_return
    clusters:=asset.asset_rows(&file,&types,"clusters","",Cluster,whole=true) or_return
    levels:=asset.asset_rows(&file,&types,"levels","",Mesh_Level,whole=true) or_return
    pages:=asset.asset_rows(&file,&types,"pages","",Mesh_Page,whole=true) or_return
    data:=asset.asset_rows(&file,&types,"page_data","",u8) or_return
    if len(levels)==0 || len(pages)==0 || len(clusters)!=int(info.cluster_count) ||
       levels[0].first_cluster!=0 || levels[0].cluster_count>info.cluster_count {return nil,.Corrupt}
    skin:=optional(&file,&types,"vertices",asset.Skin_Vertex,"skin") or_return
    if len(skin)!=(int(info.vertex_count) if .Skinned in info.flags else 0) {return nil,.Corrupt}
    decoder:=asset.asset_decoder(&file) or_return
    scratch,e:=make([]u8,MESH_PAGE_SCRATCH_BYTES)
    if e!=nil {return nil,.Out_Of_Memory}
    block,e2:=make([]u32,MESH_PAGE_WORDS)
    if e2!=nil {return nil,.Out_Of_Memory}
    vertices:=make([dynamic]asset.Vertex)
    surfaces:=make([dynamic]asset.Surface_Vertex)
    indices:=make([dynamic]u32)
    first,vertex,word:u32
    for page in pages {
        if page.level!=0 {break}
        if page.first_cluster!=first || page.first_vertex!=vertex || page.first_triangle!=word ||
           u64(first)+u64(page.cluster_count)>u64(levels[0].cluster_count) ||
           u64(vertex)+u64(page.vertex_count)>u64(info.vertex_count) ||
           u64(word)+u64(page.triangle_words)>u64(max(u32)) {return nil,.Corrupt}
        mesh_page_decode(info.flags,page,data,scratch,block,&decoder.stream) or_return
        layout:=mesh_page_layout(info.flags,page.vertex_count,page.triangle_words)
        places:=mem.slice_data_cast([]Cluster_Vertex,block[:layout.uv1s])
        for c in clusters[first:][:page.cluster_count] {
            nv:=(c.counts&255)+1
            nt:=c.counts>>8&255
            words:=(3*nt+3)/4
            if c.vertex_first!=vertex || c.triangle_first!=word || nt==0 || nt>128 ||
               nv>page.vertex_count-(vertex-page.first_vertex) ||
               words>page.triangle_words-(word-page.first_triangle) {return nil,.Corrupt}
            for k in 0..<nv {
                at:=vertex-page.first_vertex+k
                p:=places[at]
                v:=asset.Vertex{normal=p.normal,color=0xffffffff,material=c.counts>>16&31}
                v.position={f32(c.position.x+i32(p.xy&65535)),f32(c.position.y+i32(p.xy>>16)),f32(c.position.z+i32(p.z_u&65535))}*info.position_step
                v.uv={f32(c.uv.x+i32(p.z_u>>16)),f32(c.uv.y+i32(p.v_tangent&65535))}*info.uv_step
                v.uv1=v.uv
                if .Has_Uv1 in info.flags {
                    uv:=block[layout.uv1s+at]
                    v.uv1={f32(c.uv1.x+i32(uv&65535)),f32(c.uv1.y+i32(uv>>16))}*info.uv1_step
                }
                tangent,sign:=mm.tangent_angle_unpack(p.normal,u16(p.v_tangent>>16))
                v.tangent=mm.tangent_pack(tangent,sign)
                if .Has_Colors in info.flags {v.color=block[layout.colors+at]}
                if .Has_Surface in info.flags {
                    start:=layout.surfaces+at*2
                    if _,fail:=append(&surfaces,asset.Surface_Vertex{block[start],block[start+1]});fail!=nil {return nil,.Out_Of_Memory}
                }
                if _,fail:=append(&vertices,v);fail!=nil {return nil,.Out_Of_Memory}
            }
            for k in 0..<nt*3 {
                index:=block[layout.triangles+(word-page.first_triangle)+k/4]>>(k%4*8)&255
                if index>=nv {return nil,.Corrupt}
                if _,fail:=append(&indices,vertex+index);fail!=nil {return nil,.Out_Of_Memory}
            }
            vertex+=nv
            word+=words
        }
        if vertex!=page.first_vertex+page.vertex_count || word!=page.first_triangle+page.triangle_words {return nil,.Corrupt}
        first+=page.cluster_count
    }
    if first!=levels[0].cluster_count || len(indices)!=int(levels[0].triangle_count)*3 || len(indices)==0 {return nil,.Corrupt}

    targets:=optional(&file,&types,"morphs",asset.Morph_Target) or_return
    packed:=optional(&file,&types,"morph_deltas",asset.Morph_Cluster_Delta) or_return
    deltas:=make([dynamic]asset.Morph_Delta)
    morphs,alloc:=make([]asset.Morph_Target,len(targets))
    if alloc!=nil {return nil,.Out_Of_Memory}
    used:=0
    for target,t in targets {
        if int(target.first)!=used || int(target.count)>len(packed)-used {return nil,.Corrupt}
        morphs[t]=target
        morphs[t].first=u32(len(deltas))
        for delta in packed[used:][:target.count] {
            if delta.vertex>=info.vertex_count {return nil,.Corrupt}
            if delta.vertex<vertex {
                if _,fail:=append(&deltas,asset.morph_decode(delta,info.morph_step));fail!=nil {return nil,.Out_Of_Memory}
            }
        }
        used+=int(target.count)
        morphs[t].count=u32(len(deltas))-morphs[t].first
    }
    if used!=len(packed) {return nil,.Corrupt}
    source:=asset.Mesh_Source{vertices=vertices[:],surfaces=surfaces[:],morphs=morphs,morph_deltas=deltas[:]}
    if len(skin)>0 {source.skin=skin[:vertex]}
    if .Has_Colors in info.flags {source.flags+={.Has_Colors}}
    if .Has_Uv1 in info.flags {source.flags+={.Has_Uv1}}
    desc:=asset.Mesh_Desc{id=old.header.id,owner=old.header.owner,skeleton=info.skeleton}
    desc.slots=optional(&file,&types,"slots",asset.Material_Slot) or_return
    desc.joints=optional(&file,&types,"joints",asset.Rig_Joint) or_return
    desc.colliders=optional(&file,&types,"colliders",asset.Collider) or_return
    desc.collision_points=optional(&file,&types,"collision_points",[3]f32) or_return
    desc.collision_indices=optional(&file,&types,"collision_indices",u32) or_return
    desc.piece_points=optional(&file,&types,"piece_points",[3]f32) or_return
    desc.piece_sizes=optional(&file,&types,"piece_sizes",u32) or_return
    desc.source=asset.import_info(&file,&types) or_return
    if !asset.mesh_chains_make(source,indices[:],true,&desc.geometry) {return nil,.Invalid}
    doc:asset.Document
    asset.mesh_document(&doc,&types,desc) or_return
    defer asset.document_destroy(&doc)
    doc.flags=old.header.flags
    doc.kind_version=16
    return asset.document_bytes(&doc)
}
