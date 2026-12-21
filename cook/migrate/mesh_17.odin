package migrate

import "core:mem"
import "mirai:asset"
import mm "mirai:std/math"

// Version 16 kept a DAG of clusters in pages; version 17 keeps chains of
// levels. Decode level 0, the first pages, and let the current cooker make
// the chains: a mesh of level 0 alone stays one finest level.
@(private)
mesh_17 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    #assert(asset.MESH_VERSION==17)
    file:asset.Asset
    asset.asset_for_migration(&file,old.data,asset.KIND_MESH,16) or_return
    defer asset.asset_close(&file)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    optional :: proc(a:^asset.Asset,types:^asset.Types,name:string,$T:typeid,column:="") -> (rows:[]T,error:asset.Error) {
        if _,found:=asset.asset_table(a,name);!found {return nil,.None}
        return asset.asset_rows(a,types,name,column,T,whole=true)
    }
    info:=asset.asset_row(&file,&types,"mesh",Mesh_Info_16,whole=true) or_return
    clusters:=asset.asset_rows(&file,&types,"clusters","",Cluster_16,whole=true) or_return
    levels:=asset.asset_rows(&file,&types,"levels","",Mesh_Level_16,whole=true) or_return
    pages:=asset.asset_rows(&file,&types,"pages","",Mesh_Page_16,whole=true) or_return
    data:=asset.asset_rows(&file,&types,"page_data","",u8) or_return
    if len(levels)==0 || len(pages)==0 || len(clusters)!=int(info.cluster_count) ||
       levels[0].first_cluster!=0 || levels[0].cluster_count>info.cluster_count {return nil,.Corrupt}
    skin:=optional(&file,&types,"vertices",asset.Skin_Vertex,"skin") or_return
    if len(skin)!=(int(info.vertex_count) if .Skinned in info.flags else 0) {return nil,.Corrupt}
    decoder:=asset.asset_decoder(&file) or_return
    scratch,e:=make([]u8,SCRATCH_BYTES_16)
    block,e2:=make([]u32,MESH_PAGE_WORDS_16)
    if e!=nil || e2!=nil {return nil,.Out_Of_Memory}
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
        page_decode_16(info.flags,page,data,scratch,block,&decoder.stream) or_return
        l:=page_layout_16(info.flags,page.vertex_count,page.triangle_words)
        places:=mem.slice_data_cast([]Cluster_Vertex_16,mem.slice_to_bytes(block[:l.uv1s])[:page.vertex_count*size_of(Cluster_Vertex_16)])
        for c in clusters[first:][:page.cluster_count] {
            nv:=(c.counts&255)+1
            nt:=c.counts>>8&255
            words:=(3*nt+3)/4
            if c.vertex_first!=vertex || c.triangle_first!=word || nt==0 ||
               nv>page.vertex_count-(vertex-page.first_vertex) ||
               words>page.triangle_words-(word-page.first_triangle) {return nil,.Corrupt}
            for k in 0..<nv {
                at:=vertex-page.first_vertex+k
                p:=places[at]
                normal,tangent,sign:=mm.frame_unpack(p.frame)
                v:=asset.Vertex{normal=mm.normal_pack(normal),tangent=mm.tangent_pack(tangent,sign),color=0xffffffff,material=c.counts>>16&31}
                v.position={f32(c.position.x+i32(p.xy&65535)),f32(c.position.y+i32(p.xy>>16)),f32(c.position.z+i32(p.z_u&65535))}*info.position_step
                v.uv={f32(c.uv.x+i32(p.z_u>>16)),f32(c.uv.y+i32(p.v))}*info.uv_step
                v.uv1=v.uv
                if .Has_Uv1 in info.flags {
                    uv:=block[l.uv1s+at]
                    v.uv1={f32(c.uv1.x+i32(uv&65535)),f32(c.uv1.y+i32(uv>>16))}*info.uv1_step
                }
                if .Has_Colors in info.flags {v.color=block[l.colors+at]}
                if .Has_Surface in info.flags {
                    start:=l.surfaces+at*2
                    if _,fail:=append(&surfaces,asset.Surface_Vertex{block[start],block[start+1]});fail!=nil {return nil,.Out_Of_Memory}
                }
                if _,fail:=append(&vertices,v);fail!=nil {return nil,.Out_Of_Memory}
            }
            for k in 0..<nt*3 {
                index:=block[l.triangles+(word-page.first_triangle)+k/4]>>(k%4*8)&255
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
    for target,t in targets {
        if u64(target.first)+u64(target.count)>u64(len(packed)) {return nil,.Corrupt}
        morphs[t]=target
        morphs[t].first=u32(len(deltas))
        // The deltas of level 0: the cooker moves the other levels with them.
        for delta in packed[target.first:][:target.count] {
            if delta.vertex>=info.vertex_count {return nil,.Corrupt}
            if delta.vertex>=vertex {continue}
            if _,fail:=append(&deltas,asset.morph_decode(delta,info.morph_step));fail!=nil {return nil,.Out_Of_Memory}
        }
        morphs[t].count=u32(len(deltas))-morphs[t].first
    }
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
    if !asset.mesh_chains_make(source,indices[:],len(levels)>1,&desc.geometry) {return nil,.Invalid}
    doc:asset.Document
    asset.mesh_document(&doc,&types,desc) or_return
    defer asset.document_destroy(&doc)
    doc.flags=old.header.flags
    return asset.document_bytes(&doc)
}
