package asset

import "core:math"
import "core:mem"
import "mirai:std/compressor/data"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "mirai:std/serial"

// .mesh: geometry as the renderer draws it, as chains of levels, with what
// the editor, physics and animation need next to it.
//
//   mesh               Mesh_Info, one row
//   chains             Mesh_Chain: what of the mesh reduces together
//   levels             Mesh_Level: those of each chain together, the finest first
//   runs               Mesh_Run: the triangles of each slot of each level
//   level_data bulk    the block of each level (mesh_level_layout), a stream each
//   vertices   bulk    skin (Skin_Vertex) and next (u16) of each vertex, on a skinned mesh
//   slots              Material_Slot: the materials the model names
//   joints             mapping to the skeleton and this mesh's inverse binds
//   morphs             Morph_Target, with morph_deltas as bulk (morph.odin)
//   colliders          Collider, with collision_points and collision_indices as bulk
//
// A level of a chain has the vertices and triangles of its own, and each
// vertex says where it is in the next level of the chain (its place, its
// normal and its uvs there): a copy drawn at a level moves toward the next one
// as it nears it, and has its shape when it changes to it, so the levels
// follow one another without a step. The last level of a chain has no
// triangles; the one before contracts to a point. A chain is the body of a
// mesh, or its cards (islands: leaves, blades), or, of a mesh of more than
// MESH_LEVEL_VERTICES vertices, a part of either whose border the levels keep.
//
// Places are integers of one grid of the whole mesh (position_step), from the
// corner of the chain in 16 bits, so a place two chains share decodes the same
// in both. Texture coordinates are 16 bits of the box of those of the chain,
// or f32 with Wide_Uvs. A vertex has a number among those of the mesh, the
// first those of the finest levels of its chains, in their order: what a skin,
// a morph target or the colors of an instance name it by.

MESH_VERSION :: 17
MESH_MAX_SLOTS :: 32
MESH_MAX_LEVELS :: 16 // of a chain
MESH_BULK_ALIGNMENT :: 16
MESH_LEVEL_VERTICES :: 65535 // the most vertices of a level: its indices take 16 bits
MESH_GRID :: 65535 // steps of the grid of positions a chain spans at most

// The vertex importers and generators give, at full precision: what a level
// encodes, and what decoding one gives back.
Vertex :: struct {
    position:[3]f32,
    normal:u32,   // octahedral, two snorm16
    uv:[2]f32,    // origin at the top left of the image
    color:u32,    // rgba8, multiplies the base color
    material:u32, // row of slots
    uv1:[2]f32,
    tangent:u32,  // MikkTSpace, with the sign of the bitangent (math.tangent_pack)
}

// What a vertex of a far mesh (mesh_build_far) says of its surface in place
// of the maps of a material, as its color says the base color.
Surface_Vertex :: struct {
    material:u32, // roughness in bits 0-7 and metallic in 8-15, unorm8
    emission:u32, // nits, rgb9e5 (math.rgb9e5_pack)
}

// Eight influences whose weights add up to 255.
Skin_Vertex :: struct {
    joints:[8]u16, // rows of joints
    weights:[8]u8,
}

// The streams of the block of a level, one after the other, one of each a
// vertex: where it is and where it is in the next level.
Vertex_Place :: struct {place,next:[3]u16} // steps of position_step from the corner of the chain
Vertex_Attributes :: struct {
    normal:u32,       // octahedral, two snorm16 (math.normal_pack)
    next_tangent:u32, // its normal in the next level, octahedral snorm8, x in bits 0-7 and y in 8-15; its tangent in 16-31 (math.tangent_angle_pack)
    uv,next_uv:[2]u16,
}
Vertex_Attributes_Wide :: struct {normal,next_tangent:u32,uv,next_uv:[2]f32}
Vertex_Uv1 :: struct {uv,next:[2]u16}
Vertex_Uv1_Wide :: struct {uv,next:[2]f32}
#assert(size_of(Vertex_Place)==12 && size_of(Vertex_Attributes)==16 && size_of(Vertex_Attributes_Wide)==24)

Mesh_Flag :: enum u8 {
    Skinned,
    Has_Colors,  // some vertex color is not white
    Has_Uv1,     // uv1 is a set of its own, not a copy of uv
    Closed,      // its finest levels are closed: they bound a solid
    Has_Surface, // a far mesh: with its colors, its vertices carry roughness, metallic and emission (Surface_Vertex)
    Wide_Uvs,    // its uvs are f32
    Exact_Places, // mesh-space f32 pairs when quantization breaks a transition
}
Mesh_Flags :: bit_set[Mesh_Flag;u32]

Mesh_Info :: struct {
    vertex_count:u32,   // of every level
    index_count:u32,    // of every level
    triangle_count:u32, // of the finest levels
    bounds_min:[3]f32,
    bounds_max:[3]f32,
    flags:Mesh_Flags,
    skeleton:base.Asset_Id,
    position_step:f32 `mirai:"unit=m"`, // a power of two
    morph_step:f32 `mirai:"unit=m"`, // of the positions of morph_deltas, a power of two; 0 without targets
}

Mesh_Chain_Kind :: enum u32 {
    Body,
    Cards, // islands that reduce together: the triangles of each follow one another, and the first of them are spread over all
}

Mesh_Chain :: struct {
    corner:[3]i32, // the corner of its grid, steps of position_step
    kind:Mesh_Chain_Kind,
    bounds_min:[3]f32, // of every level of it
    bounds_max:[3]f32,
    uv_min,uv_size:[2]f32,
    uv1_min,uv1_size:[2]f32,
    first_level,level_count:u32,
}

Mesh_Level :: struct {
    error:f32 `mirai:"unit=m"`, // of its geometry against the finest level: of a body, a bound; of cards, how far its islands are from those that stand for them (card_levels)
    first_vertex,vertex_count:u32,
    index_count:u32,
    first_run,run_count:u32,
    data_offset:u32, // byte of level_data its block starts at
    data_bytes:u32,  // of its block
    block_bytes:u32, // of its block decoded; data_bytes when it is stored as it is
    stream:b32,      // its block is a stream (compress.odin)
}

// The triangles of a slot of a level: a range of its indices.
Mesh_Run :: struct {slot,first_index,index_count:u32}

// Where each stream of the block of a level starts, in bytes. A stream the mesh has not takes none.
Mesh_Level_Layout :: struct {places,attributes,uv1s,colors,surfaces,indices,size:int}

Material_Slot :: struct {
    id:u32, // stable inside the mesh: what an entity assigns a material to
    label:[64]u8 `mirai:"text"`,
    material:base.Asset_Id, // the one the model came with
}

Rig_Joint :: struct {
    node:u32, // row of the referenced skeleton's bones
    inverse_bind:matrix[4,4]f32,
}

Collider_Kind :: enum u8 {Box,Sphere,Capsule,Hull,Mesh}

// A collision shape in the space of the mesh. Box: size is its half extents.
// Sphere: size.x is its radius. Capsule: size.x is its radius and size.y half
// the distance between its centers, along its local Y. Hull: a range of
// collision_points. Mesh: ranges of collision_points and collision_indices.
Collider :: struct {
    kind:Collider_Kind,
    center:[3]f32,
    rotation:quaternion128,
    size:[3]f32 `mirai:"unit=m"`,
    first_point:u32,
    point_count:u32,
    first_index:u32,
    index_count:u32,
}

// The chains of a mesh and what decodes them: the tables of a file, or what
// mesh_chains_make made.
Mesh_Geometry :: struct {
    chains:[]Mesh_Chain,
    levels:[]Mesh_Level,
    runs:[]Mesh_Run,
    level_data:[]u8,
    skin:[]Skin_Vertex,
    next:[]u16, // of a skinned mesh, the vertex of its level each vertex is in the next one; NEXT_NONE for one that goes nowhere a vertex is
    morphs:[]Morph_Target,
    morph_deltas:[]Morph_Cluster_Delta,
    morph_step:f32,
    bounds_min,bounds_max:[3]f32,
    flags:Mesh_Flags,
    position_step:f32,
    vertex_count,index_count,triangle_count:u32, // as Mesh_Info
}
NEXT_NONE :: max(u16)

Mesh_Desc :: struct {
    id:base.Asset_Id,
    owner:base.Asset_Id, // the asset it is a part of: the prefab of the import that made it
    geometry:Mesh_Geometry,
    slots:[]Material_Slot,
    joints:[]Rig_Joint,
    skeleton:base.Asset_Id,
    colliders:[]Collider,
    collision_points:[][3]f32,
    collision_indices:[]u32,
    // Of a mesh without colliders that a cooked game moves with an Auto
    // collider: the convex pieces of its finest level, the points of each one
    // after another and how many each has. What a cook adds; an import, none.
    piece_points:[][3]f32,
    piece_sizes:[]u32,
    source:^Import_Info,
}

Mesh_View :: struct {
    info:^Mesh_Info,
    using geometry:Mesh_Geometry,
    slots:[]Material_Slot,
    joints:[]Rig_Joint,
    colliders:[]Collider,
    collision_points:[][3]f32,
    collision_indices:[]u32,
    piece_points:[][3]f32,
    piece_sizes:[]u32,
    source:^Import_Info,
}

mesh_level_layout :: proc "contextless" (flags:Mesh_Flags,vertex_count,index_count:u32) -> (layout:Mesh_Level_Layout) {
    n:=int(vertex_count)
    layout.attributes=n*(size_of([2][3]f32) if .Exact_Places in flags else size_of(Vertex_Place))
    layout.uv1s=layout.attributes+n*(size_of(Vertex_Attributes_Wide) if .Wide_Uvs in flags else size_of(Vertex_Attributes))
    layout.colors=layout.uv1s
    if .Has_Uv1 in flags {layout.colors+=n*(size_of(Vertex_Uv1_Wide) if .Wide_Uvs in flags else size_of(Vertex_Uv1))}
    layout.surfaces=layout.colors+(n*4 if .Has_Colors in flags else 0)
    layout.indices=layout.surfaces+(n*size_of(Surface_Vertex) if .Has_Surface in flags else 0)
    layout.size=layout.indices+int(index_count)*2
    return
}

// The block of a level, decoded into out, of block_bytes or more. False for
// a level it has not or a block that does not decode.
mesh_level_block :: proc(g:Mesh_Geometry,level:int,out:[]u8,decoder:^Stream_Decoder) -> bool {
    if level<0 || level>=len(g.levels) {return false}
    l:=g.levels[level]
    if len(out)<int(l.block_bytes) || u64(l.data_offset)+u64(l.data_bytes)>u64(len(g.level_data)) {return false}
    stored:=g.level_data[l.data_offset:][:l.data_bytes]
    if !l.stream {
        copy(out,stored)
        return true
    }
    return unpack(decoder,stored,out[:l.block_bytes])==.None
}

// A level decoded: its vertices, and its indices of them, after those the
// arrays hold. Scratch from the temporary allocator. False for a level it has
// not, one that does not decode or without memory, with the arrays as they were.
mesh_level_decode :: proc(g:Mesh_Geometry,chain,level:int,vertices:^[dynamic]Vertex,indices:^[dynamic]u32) -> bool {
    if chain<0 || chain>=len(g.chains) || level<0 || level>=int(g.chains[chain].level_count) {return false}
    c:=g.chains[chain]
    at:=int(c.first_level)+level
    l:=g.levels[at]
    if l.vertex_count==0 {return true}
    block,allocation:=make([]u8,l.block_bytes,context.temp_allocator)
    decoder:Stream_Decoder
    if allocation!=nil || stream_decoder_init(&decoder,context.temp_allocator)!=.None {return false}
    defer stream_decoder_destroy(&decoder)
    if !mesh_level_block(g,at,block,&decoder) {return false}
    layout:=mesh_level_layout(g.flags,l.vertex_count,l.index_count)
    if layout.size>len(block) {return false}
    first,first_index:=len(vertices),len(indices)
    if resize(vertices,first+int(l.vertex_count))!=nil || resize(indices,first_index+int(l.index_count))!=nil {
        base.truncate(vertices,first)
        return false
    }
    corner:=[3]f32{f32(c.corner.x),f32(c.corner.y),f32(c.corner.z)}*g.position_step
    places:=mem.slice_data_cast([]Vertex_Place,block[:layout.attributes])
    colors:=mem.slice_data_cast([]u32,block[layout.colors:layout.surfaces])
    for &v,i in vertices[first:] {
        v={color=0xffffffff}
        if .Exact_Places in g.flags {
            pair:=mem.slice_data_cast([][2][3]f32,block[:layout.attributes])[i]
            for point in pair {
                for x in point {
                    if !(abs(x)<=max(f32)) {
                        base.truncate(vertices,first)
                        base.truncate(indices,first_index)
                        return false
                    }
                }
            }
            v.position=pair[0]
        } else {
            place:=places[i].place
            v.position=corner+[3]f32{f32(place.x),f32(place.y),f32(place.z)}*g.position_step
        }
        next_tangent:u32
        if .Wide_Uvs in g.flags {
            a:=mem.slice_data_cast([]Vertex_Attributes_Wide,block[layout.attributes:layout.uv1s])[i]
            v.normal,next_tangent,v.uv=a.normal,a.next_tangent,a.uv
        } else {
            a:=mem.slice_data_cast([]Vertex_Attributes,block[layout.attributes:layout.uv1s])[i]
            v.normal,next_tangent,v.uv=a.normal,a.next_tangent,uv_place(a.uv,c.uv_min,c.uv_size)
        }
        tangent,sign:=mm.tangent_angle_unpack(v.normal,u16(next_tangent>>16))
        v.tangent=mm.tangent_pack(tangent,sign)
        v.uv1=v.uv
        if .Has_Uv1 in g.flags {
            if .Wide_Uvs in g.flags {v.uv1=mem.slice_data_cast([]Vertex_Uv1_Wide,block[layout.uv1s:layout.colors])[i].uv}
            else {v.uv1=uv_place(mem.slice_data_cast([]Vertex_Uv1,block[layout.uv1s:layout.colors])[i].uv,c.uv1_min,c.uv1_size)}
        }
        if len(colors)>0 {v.color=colors[i]}
    }
    for index,i in mem.slice_data_cast([]u16,block[layout.indices:layout.size]) {
        if u32(index)>=l.vertex_count {
            base.truncate(vertices,first)
            base.truncate(indices,first_index)
            return false
        }
        indices[first_index+i]=u32(first)+u32(index)
    }
    for run in g.runs[l.first_run:][:l.run_count] {
        for index in indices[first_index+int(run.first_index):][:run.index_count] {vertices[index].material=run.slot}
    }
    return true
}

// The finest levels of every chain, one after another: the mesh itself, its
// vertices by their numbers.
mesh_decode :: proc(g:Mesh_Geometry,vertices:^[dynamic]Vertex,indices:^[dynamic]u32) -> bool {
    first,first_index:=len(vertices),len(indices)
    for chain in 0..<len(g.chains) {
        if mesh_level_decode(g,chain,0,vertices,indices) {continue}
        base.truncate(vertices,first)
        base.truncate(indices,first_index)
        return false
    }
    return true
}

@(private="file")
uv_place :: proc "contextless" (uv:[2]u16,low,size:[2]f32) -> [2]f32 {
    return low+size*[2]f32{f32(uv.x),f32(uv.y)}/65535
}

mesh_bounds :: proc(vertices:[]Vertex) -> (low,high:[3]f32) {
    if len(vertices)==0 {return}
    low,high=vertices[0].position,vertices[0].position
    for vertex in vertices[1:] {
        for axis in 0..<3 {
            low[axis]=min(low[axis],vertex.position[axis])
            high[axis]=max(high[axis],vertex.position[axis])
        }
    }
    return
}

// Builds the document of a mesh. Fails with Invalid on a description that
// mesh_check would refuse.
mesh_document :: proc(doc:^Document,types:^Types,desc:Mesh_Desc,allocator:=context.allocator) -> Error {
    g:=desc.geometry
    info:=Mesh_Info{
        vertex_count=g.vertex_count,index_count=g.index_count,triangle_count=g.triangle_count,bounds_min=g.bounds_min,bounds_max=g.bounds_max,
        flags=g.flags,skeleton=desc.skeleton,position_step=g.position_step,morph_step=g.morph_step,
    }
    if len(desc.joints)>0 {info.flags+={.Skinned}}
    view:=Mesh_View{info=&info,geometry=g,slots=desc.slots,joints=desc.joints,colliders=desc.colliders,collision_points=desc.collision_points,collision_indices=desc.collision_indices,piece_points=desc.piece_points,piece_sizes=desc.piece_sizes}
    view.flags=info.flags
    if !mesh_check(view) || !mesh_check_indices(view) {return .Invalid}

    document_init(doc,KIND_MESH,desc.id,allocator)
    doc.owner=desc.owner
    doc.kind_version=MESH_VERSION
    error:=mesh_tables(doc,types,&info,view,desc)
    if error!=.None {document_destroy(doc)}
    return error
}

@(private="file")
mesh_tables :: proc(doc:^Document,types:^Types,info:^Mesh_Info,view:Mesh_View,desc:Mesh_Desc) -> Error {
    bulk :: proc(doc:^Document,types:^Types,name:string,values:[]$T) -> Error {
        _,error:=document_put(doc,types,name,values,{.Bulk},MESH_BULK_ALIGNMENT)
        return error
    }
    document_put_row(doc,types,"mesh",info) or_return
    document_put(doc,types,"chains",view.chains) or_return
    document_put(doc,types,"runs",view.runs) or_return
    document_put(doc,types,"slots",view.slots) or_return
    if len(view.joints)>0 {
        document_put(doc,types,"joints",view.joints) or_return
    }
    if len(view.morphs)>0 {
        document_put(doc,types,"morphs",view.morphs) or_return
        bulk(doc,types,"morph_deltas",view.morph_deltas) or_return
    }
    if len(view.colliders)>0 {
        document_put(doc,types,"colliders",view.colliders) or_return
        bulk(doc,types,"collision_points",view.collision_points) or_return
        bulk(doc,types,"collision_indices",view.collision_indices) or_return
    }
    if len(view.piece_sizes)>0 {mesh_pieces_put(doc,types,view.piece_points,view.piece_sizes) or_return}
    import_put(doc,types,desc.source) or_return
    if len(view.skin)>0 {
        vertices:=document_table_add(doc,"vertices",{.Bulk}) or_return
        document_resize(doc,vertices,len(view.skin)) or_return
        document_column_put(doc,types,vertices,"skin",view.skin,{},MESH_BULK_ALIGNMENT) or_return
        document_column_put(doc,types,vertices,"next",view.next,{},MESH_BULK_ALIGNMENT) or_return
    }
    levels,blocks:=levels_pack(view.geometry,.Fast,doc.codecs,doc.allocator) or_return
    defer {delete(levels,doc.allocator);delete(blocks)}
    document_put(doc,types,"levels",levels) or_return
    _,error:=document_put(doc,types,"level_data",blocks[:],{.Bulk},MESH_BULK_ALIGNMENT)
    return error
}

// The levels of g with the block of each, a stream of profile and codecs, one
// after the other.
@(private="file")
levels_pack :: proc(g:Mesh_Geometry,profile:data.Profile,codecs:Codecs,allocator:=context.allocator) -> (levels:[]Mesh_Level,blocks:[dynamic]u8,error:Error) {
    allocation:mem.Allocator_Error
    levels,allocation=make([]Mesh_Level,len(g.levels),allocator)
    if allocation!=nil {return nil,nil,.Out_Of_Memory}
    blocks=make([dynamic]u8,allocator)
    error=levels_pack_into(g,profile,codecs,levels,&blocks)
    if error!=.None {
        delete(levels,allocator);delete(blocks)
        levels,blocks=nil,nil
    }
    return
}

@(private="file")
levels_pack_into :: proc(g:Mesh_Geometry,profile:data.Profile,codecs:Codecs,levels:[]Mesh_Level,blocks:^[dynamic]u8) -> Error {
    decoder:Stream_Decoder
    stream_decoder_init(&decoder,context.temp_allocator) or_return
    defer stream_decoder_destroy(&decoder)
    encoder:Stream_Encoder
    stream_encoder_init(&encoder,context.temp_allocator) or_return
    defer stream_encoder_destroy(&encoder)
    largest:u32
    for l in g.levels {largest=max(largest,l.block_bytes)}
    block,allocation:=make([]u8,largest,context.temp_allocator)
    if allocation!=nil {return .Out_Of_Memory}
    for l,at in g.levels {
        levels[at]=l
        levels[at].data_offset,levels[at].data_bytes,levels[at].stream=0,0,false
        if l.block_bytes==0 {continue}
        if !mesh_level_block(g,at,block,&decoder) {return .Corrupt}
        first:=len(blocks)
        bound:=pack_bound(int(l.block_bytes))
        if first+bound>int(max(u32)) || resize(blocks,first+bound)!=nil {return .Out_Of_Memory}
        size:=pack(&encoder,profile,codecs,block[:l.block_bytes],blocks[first:]) or_return
        base.truncate(blocks,first+size)
        levels[at].data_offset,levels[at].data_bytes,levels[at].stream=u32(first),u32(size),true
    }
    return .None
}

// The levels of a mesh document with their blocks compressed again with the
// profile of what streams for profile, as the codecs of the document allow.
@(private)
mesh_levels_repack :: proc(doc:^Document,profile:data.Profile) -> Error {
    levels_table,has_levels:=document_table(doc,"levels")
    data_table,has_data:=document_table(doc,"level_data")
    if !has_levels || !has_data {return .None}
    if doc.kind_version!=MESH_VERSION {return .Version}
    levels_column,data_column:=&doc.tables[levels_table].columns[0],&doc.tables[data_table].columns[0]
    if levels_column.size!=size_of(Mesh_Level) || data_column.size!=1 {return .Corrupt}
    levels:=mem.slice_data_cast([]Mesh_Level,levels_column.data)
    packed,blocks:=levels_pack({levels=levels,level_data=data_column.data},profile_streamed(profile),doc.codecs,context.temp_allocator) or_return
    copy(levels,packed)
    document_resize(doc,data_table,len(blocks)) or_return
    copy(doc.tables[data_table].columns[0].data,blocks[:])
    return .None
}

// Gives a mesh document the convex pieces a cooked game moves it with
// (Mesh_Desc.piece_points), in place of those it had.
mesh_pieces_put :: proc(doc:^Document,types:^Types,points:[][3]f32,sizes:[]u32) -> Error {
    total:=0
    for size in sizes {
        if size<3 {return .Invalid}
        total+=int(size)
    }
    if total!=len(points) {return .Invalid}
    for name in ([]string{"piece_points","piece_sizes"}) {
        if table,found:=document_table(doc,name);found {document_table_remove(doc,table)}
    }
    if len(sizes)==0 {return .None}
    document_put(doc,types,"piece_points",points,{.Bulk},MESH_BULK_ALIGNMENT) or_return
    _,error:=document_put(doc,types,"piece_sizes",sizes)
    return error
}

mesh_save :: proc(path:string,types:^Types,desc:Mesh_Desc,allocator:=context.allocator) -> Error {
    doc:Document
    mesh_document(&doc,types,desc,allocator) or_return
    defer document_destroy(&doc)
    return document_save(&doc,path)
}

// Whether a step of a grid is a positive power of two.
@(private)
step_valid :: proc "contextless" (step:f32) -> bool {
    bits:=transmute(u32)step
    return step>0 && bits&0x7fffff==0 && bits>>23&0xff!=0xff
}

// The tables of an open mesh as typed slices, decompressed into memory of
// the asset; the blocks of its levels stay as the file holds them
// (mesh_level_block). Everything a range refers to is inside what the file
// holds; mesh_check_indices looks at the indices and the weights themselves.
mesh_view :: proc(a:^Asset,types:^Types) -> (view:Mesh_View,error:Error) {
    kind_check(a,KIND_MESH,MESH_VERSION) or_return
    view.info=asset_row(a,types,"mesh",Mesh_Info) or_return
    view.chains=table_rows(a,types,"chains",Mesh_Chain) or_return
    view.levels=table_rows(a,types,"levels",Mesh_Level) or_return
    view.runs=table_rows(a,types,"runs",Mesh_Run) or_return
    view.level_data=table_rows(a,types,"level_data",u8) or_return
    if _,found:=asset_table(a,"vertices");found {
        view.skin=asset_rows(a,types,"vertices","skin",Skin_Vertex) or_return
        view.next=asset_rows(a,types,"vertices","next",u16) or_return
    }
    view.slots=table_rows(a,types,"slots",Material_Slot) or_return
    view.joints=table_rows(a,types,"joints",Rig_Joint) or_return
    view.morphs=table_rows(a,types,"morphs",Morph_Target) or_return
    view.morph_deltas=table_rows(a,types,"morph_deltas",Morph_Cluster_Delta) or_return
    view.colliders=table_rows(a,types,"colliders",Collider) or_return
    view.collision_points=table_rows(a,types,"collision_points",[3]f32) or_return
    view.collision_indices=table_rows(a,types,"collision_indices",u32) or_return
    view.piece_points=table_rows(a,types,"piece_points",[3]f32) or_return
    view.piece_sizes=table_rows(a,types,"piece_sizes",u32) or_return
    view.source=import_info(a,types) or_return
    info:=view.info
    view.bounds_min,view.bounds_max,view.flags=info.bounds_min,info.bounds_max,info.flags
    view.position_step,view.morph_step=info.position_step,info.morph_step
    view.vertex_count,view.index_count,view.triangle_count=info.vertex_count,info.index_count,info.triangle_count
    if !mesh_check(view) {return {},.Corrupt}
    return view,.None
}

@(private="file")
range_inside :: proc "contextless" (first,count:u32,size:int) -> bool {
    return u64(first)+u64(count)<=u64(size)
}

// What every reader of a mesh relies on: counts that agree, ranges that stay
// inside the tables they index, and chains whose levels follow one another,
// the finest first, to one without triangles.
mesh_check :: proc(view:Mesh_View) -> bool {
    info:=view.info
    if info==nil || info.vertex_count!=view.vertex_count || info.index_count!=view.index_count || info.triangle_count!=view.triangle_count {return false}
    if len(view.chains)==0 || len(view.slots)>MESH_MAX_SLOTS || info.triangle_count==0 || info.flags!=view.flags {return false}
    if !finite(info.bounds_min.x,info.bounds_min.y,info.bounds_min.z,info.bounds_max.x,info.bounds_max.y,info.bounds_max.z) {return false}
    if !step_valid(info.position_step) || .Has_Surface in info.flags && .Has_Colors not_in info.flags {return false}
    slots:=u32(max(len(view.slots),1))
    next_level,next_run:u32
    vertices,indices,triangles,numbered:u64
    for c in view.chains {
        if c.first_level!=next_level || c.level_count<2 || c.level_count>MESH_MAX_LEVELS || !range_inside(c.first_level,c.level_count,len(view.levels)) || c.kind>.Cards {return false}
        if !finite(c.bounds_min.x,c.bounds_min.y,c.bounds_min.z,c.bounds_max.x,c.bounds_max.y,c.bounds_max.z) {return false}
        if !finite(c.uv_min.x,c.uv_min.y,c.uv_size.x,c.uv_size.y,c.uv1_min.x,c.uv1_min.y,c.uv1_size.x,c.uv1_size.y) {return false}
        for axis in 0..<3 {if abs(i64(c.corner[axis]))>1<<30 {return false}}
        next_level+=c.level_count
        previous:=f32(-1)
        for l,k in view.levels[c.first_level:][:c.level_count] {
            last:=k+1==int(c.level_count)
            if !finite(l.error) || l.error<=previous || (l.vertex_count==0)!=last || (l.index_count==0)!=last || last && l.block_bytes!=0 {return false}
            previous=l.error
            if l.vertex_count>MESH_LEVEL_VERTICES || l.index_count%3!=0 || l.first_run!=next_run || !range_inside(l.first_run,l.run_count,len(view.runs)) {return false}
            next_run+=l.run_count
            if !range_inside(l.data_offset,l.data_bytes,len(view.level_data)) || mesh_level_layout(info.flags,l.vertex_count,l.index_count).size!=int(l.block_bytes) {return false}
            if !l.stream && l.data_bytes!=l.block_bytes {return false}
            covered:u32
            for run in view.runs[l.first_run:][:l.run_count] {
                if run.first_index!=covered || run.index_count==0 || run.index_count%3!=0 || run.slot>=slots {return false}
                covered+=run.index_count
            }
            if covered!=l.index_count || u64(l.first_vertex)+u64(l.vertex_count)>u64(info.vertex_count) {return false}
            if k==0 {
                if u64(l.first_vertex)!=numbered {return false}
                numbered+=u64(l.vertex_count)
                triangles+=u64(l.index_count/3)
            }
            vertices+=u64(l.vertex_count)
            indices+=u64(l.index_count)
        }
    }
    if int(next_level)!=len(view.levels) || int(next_run)!=len(view.runs) || vertices!=u64(info.vertex_count) || indices!=u64(info.index_count) || triangles!=u64(info.triangle_count) {return false}
    pieced:=0
    for size in view.piece_sizes {
        if size<3 {return false}
        pieced+=int(size)
    }
    if pieced!=len(view.piece_points) {return false}
    for &slot,at in view.slots {
        if !text_valid(slot.label[:]) {return false}
        for other in view.slots[:at] {
            if other.id==slot.id {return false}
        }
    }
    if (len(view.joints)>0)!=(info.skeleton!={}) || len(view.skin)>0 && len(view.joints)==0 {return false}
    if (.Skinned in info.flags)!=(len(view.joints)>0) || !mesh_morph_check(view) {return false}
    if len(view.joints)>0 && (len(view.skin)!=int(info.vertex_count) || len(view.next)!=len(view.skin) || len(view.joints)>1<<16) {return false}
    for joint in view.joints {
        if joint.node>=SKELETON_MAX_BONES {return false}
        for row in 0..<4 {for column in 0..<4 {if !finite(joint.inverse_bind[row,column]) {return false}}}
        if abs(joint.inverse_bind[3,0])+abs(joint.inverse_bind[3,1])+abs(joint.inverse_bind[3,2])+abs(joint.inverse_bind[3,3]-1)>1e-5 {return false}
    }
    for collider in view.colliders {
        if !range_inside(collider.first_point,collider.point_count,len(view.collision_points)) || !range_inside(collider.first_index,collider.index_count,len(view.collision_indices)) {return false}
        if collider.index_count%3!=0 || !finite(collider.size.x,collider.size.y,collider.size.z,collider.center.x,collider.center.y,collider.center.z) {return false}
    }
    return true
}

// Whether the block of every level decodes and its indices name its vertices,
// every skin weight a joint with weights that add up to 255 and every next
// vertex one of its level, and every collision index a point of its collider.
// Linear in the size of the mesh.
mesh_check_indices :: proc(view:Mesh_View) -> bool {
    decoder:Stream_Decoder
    if stream_decoder_init(&decoder,context.temp_allocator)!=.None {return false}
    defer stream_decoder_destroy(&decoder)
    largest:u32
    for l in view.levels {largest=max(largest,l.block_bytes)}
    block,allocation:=make([]u8,largest,context.temp_allocator)
    if allocation!=nil {return false}
    for l,at in view.levels {
        if l.vertex_count==0 {continue}
        if !mesh_level_block(view.geometry,at,block,&decoder) {return false}
        layout:=mesh_level_layout(view.flags,l.vertex_count,l.index_count)
        for index in mem.slice_data_cast([]u16,block[layout.indices:layout.size]) {if u32(index)>=l.vertex_count {return false}}
        if len(view.next)>0 {
            for next in view.next[l.first_vertex:][:l.vertex_count] {if next!=NEXT_NONE && u32(next)>=l.vertex_count {return false}}
        }
    }
    for influence in view.skin {
        sum:u32
        for joint,at in influence.joints {
            if influence.weights[at]!=0 && int(joint)>=len(view.joints) {return false}
            sum+=u32(influence.weights[at])
        }
        if sum!=255 {return false}
    }
    for collider in view.colliders {
        for index in view.collision_indices[collider.first_index:][:collider.index_count] {
            if index>=collider.point_count {return false}
        }
    }
    return mesh_morph_check_deltas(view)
}

mesh_skeleton_check :: proc(mesh:Mesh_View,skeleton:Skeleton_View) -> bool {
    if !mesh_check(mesh) || !skeleton_check(skeleton) || len(mesh.joints)==0 {return false}
    for joint in mesh.joints {if int(joint.node)>=len(skeleton.bones) {return false}}
    return true
}

// Eight weights as the bytes of a Skin_Vertex: each the nearest 255th, the
// rounding left on the largest so they add up to 255. Weights that add up
// to nothing give the first joint all of it.
skin_weights_quantize :: proc "contextless" (weights:[8]f32) -> (bytes:[8]u8) {
    total:f32
    for w in weights {total+=max(w,0)}
    if !(total>0) {bytes[0]=255;return}
    sum:i32
    largest:=0
    for w,i in weights {
        bytes[i]=u8(clamp(max(w,0)/total*255+0.5,0,255))
        sum+=i32(bytes[i])
        if weights[i]>weights[largest] {largest=i}
    }
    bytes[largest]=u8(clamp(i32(bytes[largest])+255-sum,0,255))
    return
}

// Gives the vertices of a mesh, which come without tangents, the MikkTSpace
// tangents of their corners (geom.corner_tangents over uv): a vertex whose
// corners take different tangents or material slots is repeated, with its
// skin when skin has one per vertex. slots, if given, are per triangle.
// Rewrites indices in place. False without memory or for invalid input.
mesh_tangents :: proc(vertices:^[dynamic]Vertex,indices:[]u32,skin:^[dynamic]Skin_Vertex=nil,slots:[]u32=nil) -> bool {
    if len(slots)>0 && len(indices)!=3*len(slots) {return false}
    for slot in slots {if slot>=MESH_MAX_SLOTS {return false}}
    scratch:=context.temp_allocator
    count:=len(vertices)
    for index in indices {if int(index)>=count {return false}}
    positions:=make([][3]f32,count,scratch)
    normals:=make([][3]f32,count,scratch)
    uvs:=make([][2]f32,count,scratch)
    corners:=make([][4]f32,len(indices),scratch)
    Key :: struct {vertex,tangent,slot:u32}
    known:=make(map[Key]u32,count,scratch)
    defer {delete(positions,scratch);delete(normals,scratch);delete(uvs,scratch);delete(corners,scratch);delete(known)}
    if count>0 && (positions==nil || normals==nil || uvs==nil) || len(indices)>0 && corners==nil {return false}
    for vertex,i in vertices {positions[i],normals[i],uvs[i]=vertex.position,mm.normal_unpack(vertex.normal),vertex.uv}
    if !geom.corner_tangents(positions,normals,uvs,indices,corners) {return false}
    skinned:=skin!=nil && len(skin)==count
    for &index,at in indices {
        packed:=mm.tangent_pack(corners[at].xyz,corners[at].w)
        slot:=slots[at/3] if len(slots)>0 else vertices[index].material
        key:=Key{index,packed,slot}
        if found,seen:=known[key];seen {
            index=found
            continue
        }
        target:=index
        if vertices[index].tangent!=0 {
            target=u32(len(vertices))
            _,no_vertex:=append(vertices,vertices[index])
            no_skin:mem.Allocator_Error
            if skinned {_,no_skin=append(skin,skin[index])}
            if no_vertex!=nil || no_skin!=nil {return false}
        }
        vertices[target].tangent=packed
        vertices[target].material=slot
        known[key]=target
        index=target
    }
    return true
}
