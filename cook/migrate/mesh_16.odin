package migrate

import "core:mem"
import "mirai:asset"
import "mirai:std/base"

// Version 16 of meshes as the steps from version 15 and to version 17 read
// and write it: a DAG of clusters whose blocks are in pages, a vertex of 14
// bytes (Cluster_Vertex_16) and the coding of the blocks. The tables of
// version 15 are those of version 16.

@(private) MESH_PAGE_WORDS_16 :: 65536 // the most words of a block of a page
@(private) MESH_RAY_LEVELS_16 :: 4

@(private)
Mesh_Flag_16 :: enum u8 {Skinned,Has_Colors,Has_Uv1,Closed,Has_Surface,Has_Islands}
@(private)
Mesh_Flags_16 :: bit_set[Mesh_Flag_16;u32]

@(private)
Mesh_Info_16 :: struct {
    vertex_count:u32,
    triangle_count:u32, // of every level
    cluster_count:u32,
    bounds_min:[3]f32,
    bounds_max:[3]f32,
    flags:Mesh_Flags_16,
    skeleton:base.Asset_Id,
    position_step:f32 `mirai:"unit=m"`,
    uv_step,uv1_step:f32,
    ray_errors:[MESH_RAY_LEVELS_16-1]f32 `mirai:"unit=m"`,
    root_page:u32,
    morph_step:f32 `mirai:"unit=m"`,
}

// Cluster.counts: vertices - 1 in bits 0-7, triangles in 8-15, the slot in 16-20.
@(private)
Cluster_16 :: struct {
    position:[3]i32,    // its lowest corner, in steps of the position grid
    vertex_first:u32,
    uv:[2]i32,          // the lowest uv of its vertices, in steps of the uv grid
    uv1:[2]i32,
    triangle_first:u32, // its first word of triangles
    counts:u32,
    size_xy:u32,
    size_z_cone:u32,
    lod:[4]f32,
    error:f32 `mirai:"unit=m"`,
    parent:[4]f32,
    parent_error:f32 `mirai:"unit=m"`,
    page:u32,
    child_page:u32,
}

@(private)
Cluster_Vertex_16 :: struct #packed {
    xy:u32,    // position x and y, steps of the grid from the corner of the cluster
    z_u:u32,   // position z, and u in bits 16-31 from the lowest uv of the cluster
    v:u16,
    frame:u32, // normal and tangent (math.frame_pack)
}
#assert(size_of(Cluster_Vertex_16)==14)

@(private)
Island_Vertex_16 :: struct {center_xy,center_z_fate:u32}

@(private)
Mesh_Level_16 :: struct {
    first_cluster,cluster_count:u32,
    triangle_count:u32,
    error:f32 `mirai:"unit=m"`,
    parent_error:f32 `mirai:"unit=m"`,
}

@(private)
Mesh_Page_16 :: struct {
    first_cluster,cluster_count:u32,
    first_vertex,vertex_count:u32,
    first_triangle,triangle_words:u32,
    level:u32,       // row of levels
    words:u32,       // of its block decoded (page_layout_16)
    data_offset:u32, // byte of page_data its block starts at
    data_bytes:u32,  // of its block in LZ
    coded_bytes:u32, // of its block coded: what data_bytes decode to; 0 for its words as they are
}

// Where each stream of the block of a page starts, in words: its vertices
// one after another to a whole word, then one each a vertex of uv1, colors,
// surfaces and islands as its flags have them, then its words of triangles.
@(private)
Page_Layout_16 :: struct {vertices,uv1s,colors,surfaces,islands,triangles,words:u32}

@(private)
page_layout_16 :: proc "contextless" (flags:Mesh_Flags_16,vertex_count,triangle_words:u32) -> (layout:Page_Layout_16) {
    at:=(vertex_count*size_of(Cluster_Vertex_16)+3)/4
    layout.uv1s=at
    if .Has_Uv1 in flags {at+=vertex_count}
    layout.colors=at
    if .Has_Colors in flags {at+=vertex_count}
    layout.surfaces=at
    if .Has_Surface in flags {at+=vertex_count*size_of(asset.Surface_Vertex)/4}
    layout.islands=at
    if .Has_Islands in flags {at+=vertex_count*size_of(Island_Vertex_16)/4}
    layout.triangles=at
    layout.words=at+triangle_words
    return
}

// The streams of a mesh of version 16, one after another as its pages hold them.
@(private)
Geometry_16 :: struct {
    flags:Mesh_Flags_16,
    pages:[]Mesh_Page_16,
    vertices:[]Cluster_Vertex_16,
    uv1s,colors:[]u32,
    surfaces:[]asset.Surface_Vertex,
    islands:[]Island_Vertex_16,
    triangles:[]u32,
}

// The pages of g in place of those doc has, each block stored as its words.
@(private)
pages_put_16 :: proc(doc:^asset.Document,types:^asset.Types,g:Geometry_16) -> asset.Error {
    for name in ([]string{"pages","page_data"}) {
        if table,found:=asset.document_table(doc,name);found {asset.document_table_remove(doc,table)}
    }
    encoder:asset.Stream_Encoder
    asset.stream_encoder_init(&encoder) or_return
    defer asset.stream_encoder_destroy(&encoder)
    pages,a:=make([]Mesh_Page_16,len(g.pages))
    block,b:=make([]u32,MESH_PAGE_WORDS_16)
    packed,c:=make([]u8,asset.pack_bound(MESH_PAGE_WORDS_16*4))
    data,d:=make([dynamic]u8)
    if a!=nil || b!=nil || c!=nil || d!=nil {return .Out_Of_Memory}
    for page,k in g.pages {
        l:=page_layout_16(g.flags,page.vertex_count,page.triangle_words)
        if l.words>MESH_PAGE_WORDS_16 {return .Corrupt}
        out:=block[:l.words]
        for &w in out {w=0}
        first,n:=page.first_vertex,page.vertex_count
        copy(mem.slice_to_bytes(out[:l.uv1s]),mem.slice_to_bytes(g.vertices[first:][:n]))
        stream :: proc(out:[]u32,at:u32,values:[]$T,first,n:u32) {
            copy(mem.slice_to_bytes(out[at:]),mem.slice_to_bytes(values[first:][:n]))
        }
        if .Has_Uv1 in g.flags {stream(out,l.uv1s,g.uv1s,first,n)}
        if .Has_Colors in g.flags {stream(out,l.colors,g.colors,first,n)}
        if .Has_Surface in g.flags {stream(out,l.surfaces,g.surfaces,first,n)}
        if .Has_Islands in g.flags {stream(out,l.islands,g.islands,first,n)}
        copy(out[l.triangles:],g.triangles[page.first_triangle:][:page.triangle_words])
        size:=asset.pack(&encoder,.Fast,doc.codecs,mem.slice_to_bytes(out),packed) or_return
        pages[k]=page
        pages[k].words,pages[k].data_offset,pages[k].data_bytes,pages[k].coded_bytes=l.words,u32(len(data)),u32(size),0
        if _,fail:=append(&data,..packed[:size]);fail!=nil {return .Out_Of_Memory}
    }
    asset.document_put(doc,types,"pages",pages,{.Bulk},asset.MESH_BULK_ALIGNMENT) or_return
    _,error:=asset.document_put(doc,types,"page_data",data[:],{.Bulk},asset.MESH_BULK_ALIGNMENT)
    return error
}

// How page_data held the block of a page: a stream over its words as they
// are (coded_bytes 0) or over a coding of them. The coding writes every
// field of the words in whole bytes and gathers the bytes of each field in a
// slot of its own, its low bytes and then its high bytes. The runs are the
// clusters of the page.
//
//   u16 run count, and of each run u16 vertices and u16 words of triangles
//   u32 bytes of the headers, and of each slot u32 low bytes and u32 high bytes
//   the headers: of each stream but the triangles, of each run, of each set
//     of fields a byte (SHARED_16, and the bytes of each ref from bit 1),
//     then of each field a byte (DELTA_16, and the bytes of each code from
//     bit 1) and its base (1 byte for a field of 8 bits, else 2)
//   the slots: the refs of every set, then the fields of each stream
//   the bytes of the triangles of each run, coded
//
// A value is the base plus its code, modulo the size of the field; with
// DELTA_16, the value before it (the base for the first) plus the code
// unzigzagged. With SHARED_16, a set has values only for its distinct
// vertices in the run, and a vertex refs the one it repeats: 0 for a new
// one, else how many distinct ones back. A byte of a triangle is the zero
// codes met so far in the run less its code.

@(private="file") RUN_VERTICES_16 :: 512
@(private="file") RUN_MERGE_16 :: 32
@(private="file") RUN_BYTES_16 :: 80
@(private="file") DELTA_16 :: 1
@(private="file") SHARED_16 :: 1
@(private="file") SLOTS_MAX_16 :: 1+len(FIELDS_16)
@(private="file") TABLE_BYTES_16 :: 2+4+SLOTS_MAX_16*8
@(private) SCRATCH_BYTES_16 :: MESH_PAGE_WORDS_16*4+(MESH_PAGE_WORDS_16/(4*RUN_MERGE_16)+1)*RUN_BYTES_16+TABLE_BYTES_16

// A field of an element of a stream: its lowest bit, its size (1 to 16 bits)
// and its set, the fields a vertex repeats together.
@(private="file")
Field_16 :: struct {bit,bits,set:u8}

// The vertices (position xyz; uv; the normal xy and the tangent of the
// frame), uv1, colors, surfaces and islands.
@(private="file")
FIELDS_16 :: [?]Field_16{
    {0,16,0},{16,16,0},{32,16,0},{48,16,1},{64,16,1},{80,11,2},{91,11,2},{102,10,2},
    {0,16,0},{16,16,0},
    {0,8,0},{8,8,0},{16,8,0},{24,8,0},
    {0,8,0},{8,8,0},{16,16,0},{32,16,1},{48,16,1},
    {0,16,0},{16,16,0},{32,16,0},{48,16,0},
}

@(private="file")
Stream_16 :: struct {first,element_bits:u32,field_first,field_count:u8,triangles:bool}

@(private="file")
streams_16 :: proc "contextless" (flags:Mesh_Flags_16,layout:Page_Layout_16) -> (streams:[6]Stream_16,count:int) {
    streams[0]={layout.vertices,size_of(Cluster_Vertex_16)*8,0,8,false}
    count=1
    if .Has_Uv1 in flags {streams[count]={layout.uv1s,32,8,2,false};count+=1}
    if .Has_Colors in flags {streams[count]={layout.colors,32,10,4,false};count+=1}
    if .Has_Surface in flags {streams[count]={layout.surfaces,64,14,5,false};count+=1}
    if .Has_Islands in flags {streams[count]={layout.islands,64,19,4,false};count+=1}
    streams[count]={layout.triangles,0,0,0,true}
    count+=1
    return
}

// Decodes the block of a page from page_data into out[:page.words], with
// scratch of SCRATCH_BYTES_16.
@(private)
page_decode_16 :: proc(flags:Mesh_Flags_16,page:Mesh_Page_16,page_data:[]u8,scratch:[]u8,out:[]u32,decoder:^asset.Stream_Decoder) -> asset.Error {
    if page.vertex_count>MESH_PAGE_WORDS_16 || page.triangle_words>MESH_PAGE_WORDS_16 || page.words>MESH_PAGE_WORDS_16 ||
       page_layout_16(flags,page.vertex_count,page.triangle_words).words!=page.words ||
       u64(page.data_offset)+u64(page.data_bytes)>u64(len(page_data)) || page.data_bytes==0 ||
       len(out)<int(page.words) || int(page.coded_bytes)>len(scratch) {return .Corrupt}
    block:=page_data[page.data_offset:][:page.data_bytes]
    if page.coded_bytes==0 {return asset.unpack(decoder,block,mem.slice_to_bytes(out[:page.words]))}
    coded:=scratch[:page.coded_bytes]
    asset.unpack(decoder,block,coded) or_return
    return .None if page_expand_16(flags,page,coded,out) else .Corrupt
}

@(private="file")
Part_16 :: struct {at,end:int}

@(private="file")
half_at :: #force_inline proc "contextless" (p:[^]u8,at:int) -> u32 {return u32(p[at])|u32(p[at+1])<<8}

@(private="file")
word_at :: #force_inline proc "contextless" (p:[^]u8,at:int) -> u32 {return half_at(p,at)|half_at(p,at+2)<<16}

@(private="file")
page_expand_16 :: proc "contextless" (flags:Mesh_Flags_16,page:Mesh_Page_16,coded:[]u8,out:[]u32) -> bool #no_bounds_check {
    size:=len(coded)
    c:=raw_data(coded)
    if size<2 {return false}
    runs:=int(half_at(c,0))
    at:=2+runs*4
    if at>size {return false}
    vertices,triangles:u32
    for k in 0..<runs {
        n:=half_at(c,2+k*4)
        if n>RUN_VERTICES_16 {return false}
        vertices+=n
        triangles+=half_at(c,4+k*4)
    }
    if vertices!=page.vertex_count || triangles!=page.triangle_words {return false}
    streams,count:=streams_16(flags,page_layout_16(flags,page.vertex_count,page.triangle_words))
    slots:=1
    for stream in streams[:count] {slots+=int(stream.field_count)}
    if at+4+slots*8>size {return false}
    parts:[1+2*SLOTS_MAX_16+1]Part_16
    end:=at+4+slots*8
    for k in 0..<1+2*slots {
        bytes:=int(word_at(c,at+4*k))
        if bytes>size-end {return false}
        parts[k]={end,end+bytes}
        end+=bytes
    }
    tail:=1+2*slots
    parts[tail]={end,end+int(page.triangle_words)*4}
    if parts[tail].end!=size {return false}
    all:=FIELDS_16
    headers:=&parts[0]
    refs,values:[RUN_VERTICES_16]u16
    words:=raw_data(out)
    for &w in out[:page.words] {w=0}
    slots=1
    for stream in streams[:count] {
        slot_first:=slots
        slots+=int(stream.field_count)
        element:=u32(0)
        fields:=all[stream.field_first:][:stream.field_count]
        for k in 0..<runs {
            if stream.triangles {
                n:=int(half_at(c,4+k*4))*4
                triangles_expand_16(c,&parts[tail],n,([^]u8)(&words[stream.first+element]))
                element+=u32(n/4)
                continue
            }
            n:=int(half_at(c,2+k*4))
            for first:=0;first<len(fields); {
                last:=first+1
                for last<len(fields) && fields[last].set==fields[first].set {last+=1}
                if headers.at>=headers.end {return false}
                set:=c[headers.at]
                headers.at+=1
                if set>>1>2 || set&SHARED_16==0 && set>>1!=0 {return false}
                shared:=set&SHARED_16!=0
                count:=n
                if shared {
                    codes_expand_16(c,&parts[1],&parts[2],n,int(set>>1),0,0xffff,raw_data(&refs),false) or_return
                    count=0
                    for i in 0..<n {
                        ref:=int(refs[i])
                        if ref>count {return false}
                        refs[i]=u16(count-ref)
                        count+=int(ref==0)
                    }
                }
                for f in first..<last {
                    slot:=slot_first+f
                    field_expand_16(c,headers,&parts[2*slot+1],&parts[2*slot+2],count,fields[f].bits,raw_data(&values)) or_return
                    field_place_16(raw_data(&values),raw_data(&refs) if shared else nil,n,fields[f],words[stream.first:],element*stream.element_bits,stream.element_bits)
                }
                first=last
            }
            element+=u32(n)
        }
    }
    for part in parts[:tail] {
        if part.at!=part.end {return false}
    }
    return true
}

// The values of a field or-ed into each of n elements of words, the first
// at bit first, element_bits apart. With index, element i takes
// values[index[i]].
@(private="file")
field_place_16 :: #force_inline proc "contextless" (values,index:[^]u16,n:int,f:Field_16,words:[^]u32,first,element_bits:u32) #no_bounds_check {
    at:=first+u32(f.bit)
    for i in 0..<n {
        value:=u32(values[index[i]] if index!=nil else values[i])
        word,shift:=at>>5,at&31
        words[word]|=value<<shift
        if shift+u32(f.bits)>32 {words[word+1]|=value>>(32-shift)}
        at+=element_bits
    }
}

@(private="file")
field_expand_16 :: #force_inline proc "contextless" (c:[^]u8,headers,low,high:^Part_16,m:int,bits:u8,out:[^]u16) -> bool #no_bounds_check {
    wide:=bits>8
    need:=3 if wide else 2
    if need>headers.end-headers.at {return false}
    header:=c[headers.at]
    base:=u32(c[headers.at+1])|(u32(c[headers.at+2])<<8 if wide else 0)
    headers.at+=need
    bytes:=int(header>>1)
    if header&~u8(DELTA_16|6)!=0 || bytes>int(bits+7)/8 || base>>bits!=0 {return false}
    if header&DELTA_16!=0 {return codes_expand_16(c,low,high,m,bytes,base,u32(1)<<bits-1,out,true)}
    return codes_expand_16(c,low,high,m,bytes,base,u32(1)<<bits-1,out,false)
}

// The values of m codes of bytes each (their low bytes, then their high
// bytes), from base, modulo size + 1.
@(private="file")
codes_expand_16 :: #force_inline proc "contextless" (c:[^]u8,low,high:^Part_16,m,bytes:int,base,size:u32,out:[^]u16,$DELTA:bool) -> bool #no_bounds_check {
    if bytes>2 || bytes>=1 && m>low.end-low.at || bytes==2 && m>high.end-high.at {return false}
    lo,hi:=c[low.at:],c[high.at:]
    value:=base
    for i in 0..<m {
        if bytes==0 {out[i]=u16(base);continue}
        code:=u32(lo[i])|(u32(hi[i])<<8 if bytes==2 else 0)
        when DELTA {
            value=(value+((code>>1)~(0-(code&1))))&size
            out[i]=u16(value)
        } else {
            out[i]=u16((value+code)&size)
        }
    }
    if bytes>=1 {low.at+=m}
    if bytes==2 {high.at+=m}
    return true
}

@(private="file")
triangles_expand_16 :: #force_inline proc "contextless" (c:[^]u8,part:^Part_16,m:int,out:[^]u8) #no_bounds_check {
    src:=c[part.at:]
    met:=u32(0)
    for j in 0..<m {
        out[j]=u8(met-u32(src[j]))
        met+=u32(src[j]==0)
    }
    part.at+=m
}
