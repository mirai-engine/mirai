package migrate

import "core:mem"
import "mirai:asset"

// Version 16 judged the cards of a level by how far their islands moved on
// average where a mask cut them and by the farthest elsewhere, joined leaves
// across a crown and grew cards past the leaves they stood for, and its box
// held the finest levels alone. Decode the finest levels and let the current
// cooker make the levels again: a mesh of one level a chain stays so.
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
    info:=asset.asset_row(&file,&types,"mesh",asset.Mesh_Info,whole=true) or_return
    g:=asset.Mesh_Geometry{flags=info.flags,position_step=info.position_step,morph_step=info.morph_step}
    g.chains=asset.asset_rows(&file,&types,"chains","",asset.Mesh_Chain,whole=true) or_return
    g.levels=asset.asset_rows(&file,&types,"levels","",asset.Mesh_Level,whole=true) or_return
    g.runs=asset.asset_rows(&file,&types,"runs","",asset.Mesh_Run,whole=true) or_return
    g.level_data=asset.asset_rows(&file,&types,"level_data","",u8) or_return
    if len(g.chains)==0 {return nil,.Corrupt}
    levels:=false
    for c in g.chains {
        if c.level_count<2 || u64(c.first_level)+u64(c.level_count)>u64(len(g.levels)) {return nil,.Corrupt}
        levels||=c.level_count>2
    }
    vertices:=make([dynamic]asset.Vertex)
    indices:=make([dynamic]u32)
    if !asset.mesh_decode(g,&vertices,&indices) || len(indices)==0 {return nil,.Corrupt}
    finest:=len(vertices)
    // The surfaces of a far mesh, in the order mesh_decode gives its vertices.
    surfaces:=make([dynamic]asset.Surface_Vertex)
    if .Has_Surface in info.flags {
        decoder:asset.Stream_Decoder
        if asset.stream_decoder_init(&decoder)!=.None {return nil,.Out_Of_Memory}
        defer asset.stream_decoder_destroy(&decoder)
        block:=make([dynamic]u8)
        for c in g.chains {
            l:=g.levels[c.first_level]
            layout:=asset.mesh_level_layout(g.flags,l.vertex_count,l.index_count)
            if resize(&block,int(l.block_bytes))!=nil {return nil,.Out_Of_Memory}
            if layout.size>len(block) || !asset.mesh_level_block(g,int(c.first_level),block[:],&decoder) {return nil,.Corrupt}
            held:=mem.slice_data_cast([]asset.Surface_Vertex,block[layout.surfaces:layout.indices])
            if len(held)!=int(l.vertex_count) {return nil,.Corrupt}
            if _,fail:=append(&surfaces,..held);fail!=nil {return nil,.Out_Of_Memory}
        }
        if len(surfaces)!=finest {return nil,.Corrupt}
    }
    skin:=optional(&file,&types,"vertices",asset.Skin_Vertex,"skin") or_return
    if len(skin)>0 && len(skin)<finest {return nil,.Corrupt}
    targets:=optional(&file,&types,"morphs",asset.Morph_Target) or_return
    packed:=optional(&file,&types,"morph_deltas",asset.Morph_Cluster_Delta) or_return
    deltas:=make([dynamic]asset.Morph_Delta)
    morphs,alloc:=make([]asset.Morph_Target,len(targets))
    if alloc!=nil {return nil,.Out_Of_Memory}
    for target,t in targets {
        if u64(target.first)+u64(target.count)>u64(len(packed)) {return nil,.Corrupt}
        morphs[t]=target
        morphs[t].first=u32(len(deltas))
        // The deltas of the finest levels: the cooker moves the others with them.
        for delta in packed[target.first:][:target.count] {
            if int(delta.vertex)>=finest {continue}
            if _,fail:=append(&deltas,asset.morph_decode(delta,info.morph_step));fail!=nil {return nil,.Out_Of_Memory}
        }
        morphs[t].count=u32(len(deltas))-morphs[t].first
    }
    source:=asset.Mesh_Source{vertices=vertices[:],surfaces=surfaces[:],morphs=morphs,morph_deltas=deltas[:]}
    if len(skin)>0 {source.skin=skin[:finest]}
    source.flags=info.flags&{.Has_Colors,.Has_Uv1}
    desc:=asset.Mesh_Desc{id=old.header.id,owner=old.header.owner,skeleton=info.skeleton}
    desc.slots=optional(&file,&types,"slots",asset.Material_Slot) or_return
    desc.joints=optional(&file,&types,"joints",asset.Rig_Joint) or_return
    desc.colliders=optional(&file,&types,"colliders",asset.Collider) or_return
    desc.collision_points=optional(&file,&types,"collision_points",[3]f32) or_return
    desc.collision_indices=optional(&file,&types,"collision_indices",u32) or_return
    desc.piece_points=optional(&file,&types,"piece_points",[3]f32) or_return
    desc.piece_sizes=optional(&file,&types,"piece_sizes",u32) or_return
    desc.source=asset.import_info(&file,&types) or_return
    if !asset.mesh_chains_make(source,indices[:],levels,&desc.geometry) {return nil,.Invalid}
    doc:asset.Document
    asset.mesh_document(&doc,&types,desc) or_return
    defer asset.document_destroy(&doc)
    doc.flags=old.header.flags
    return asset.document_bytes(&doc)
}
