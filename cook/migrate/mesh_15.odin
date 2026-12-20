package migrate

import "base:intrinsics"
import "core:mem"
import "mirai:asset"
import "mirai:std/base"

// Only the v15 reader. Its page format and tables are independent of the renderer.
@(private) MESH_PAGE_WORDS :: 65536
@(private) MESH_RAY_LEVELS :: 4
// 96 bytes, the layout of the clusters of the geometry pool of the renderer.
@(private)
Cluster :: struct {
    position:[3]i32,    // its lowest corner, in steps of the position grid
    vertex_first:u32,   // its first vertex, of those of the mesh
    uv:[2]i32,          // the lowest uv of its vertices, in steps of the uv grid
    uv1:[2]i32,         // and their lowest uv1
    triangle_first:u32, // its first word of triangles
    counts:u32,
    size_xy:u32,        // the size of its box in steps of the grid: x in bits 0-15, y in 16-31
    size_z_cone:u32,    // z in bits 0-15; the axis of the cone of its normals, octahedral snorm8, x in 16-23 and y in 24-31
    lod:[4]f32,         // the sphere its error is seen from (xyz, radius), in the space of the mesh
    error:f32 `mirai:"unit=m"`, // bound of its geometric error against level 0
    parent:[4]f32,      // the sphere of the clusters that replace it
    parent_error:f32 `mirai:"unit=m"`, // their error; CLUSTER_ROOT for none
    page:u32,           // the page that holds it
    child_page:u32,     // the page of the group it was simplified from; MESH_PAGE_NONE at level 0
}
#assert(size_of(Cluster)==96)

// A vertex of a cluster: 16 bytes, the layout of the geometry pool.
@(private)
Cluster_Vertex :: struct {
    xy:u32,        // position x and y, steps of the grid from the corner of the cluster
    z_u:u32,       // position z, and u in bits 16-31 from the lowest uv of the cluster
    v_tangent:u32, // v, and the tangent in bits 16-31 (math.tangent_angle_pack)
    normal:u32,
}
#assert(size_of(Cluster_Vertex)==16)

@(private)
Mesh_Flag :: enum u8 {
    Skinned,
    Has_Colors, // some vertex color is not white
    Has_Uv1,    // uv1 is a set of its own, not a copy of uv
    Closed,     // level 0 is closed: it bounds a solid, which a ray of glass that enters it leaves
    Has_Surface, // a far mesh: with its colors, its vertices carry roughness, metallic and emission (Surface_Vertex)
    Has_Islands, // foliage pruned in its DAG: its vertices carry where their islands go as a group gives way to the next level (Island_Vertex)
}
@(private)
Mesh_Flags :: bit_set[Mesh_Flag;u32]

@(private)
Mesh_Info :: struct {
    vertex_count:u32,
    triangle_count:u32, // of every level
    cluster_count:u32,
    bounds_min:[3]f32,
    bounds_max:[3]f32,
    flags:Mesh_Flags,
    skeleton:base.Asset_Id,
    position_step:f32 `mirai:"unit=m"`, // powers of two
    uv_step,uv1_step:f32,
    ray_errors:[MESH_RAY_LEVELS-1]f32 `mirai:"unit=m"`, // the errors of the cuts rays trace far away, coarser each; 0: no more
    root_page:u32, // pages from it on are the root, always resident
    morph_step:f32 `mirai:"unit=m"`, // of the positions of morph_deltas, a power of two; 0 without targets
}

@(private)
Mesh_Level :: struct {
    first_cluster,cluster_count:u32,
    triangle_count:u32,
    error:f32 `mirai:"unit=m"`,        // the least error of its clusters
    parent_error:f32 `mirai:"unit=m"`, // the greatest error of what replaces them
}

// A run of clusters of one level and the vertices and words of triangles
// they own, and where its block is in page_data.
@(private)
Mesh_Page :: struct {
    first_cluster,cluster_count:u32,
    first_vertex,vertex_count:u32,
    first_triangle,triangle_words:u32,
    level:u32,       // row of levels
    words:u32,       // of its block decoded (mesh_page_layout)
    data_offset:u32, // byte of page_data its block starts at
    data_bytes:u32,  // of its block in LZ
    coded_bytes:u32, // of its block coded: what data_bytes decode to; 0 for its words as they are
}

// Where each stream of the block of a page starts, in words: its vertices
// (Cluster_Vertex), then uv1 with Has_Uv1, colors with Has_Colors and
// surfaces (Surface_Vertex) with Has_Surface, islands (Island_Vertex) with
// Has_Islands, one each a vertex, then its
// words of triangles. A stream the mesh has not takes no words.
@(private)
Mesh_Page_Layout :: struct {vertices,uv1s,colors,surfaces,islands,triangles,words:u32}

@(private)
mesh_page_layout :: proc "contextless" (flags:Mesh_Flags,vertex_count,triangle_words:u32) -> (layout:Mesh_Page_Layout) {
    at:=vertex_count*size_of(Cluster_Vertex)/4
    layout.uv1s=at
    if .Has_Uv1 in flags {at+=vertex_count}
    layout.colors=at
    if .Has_Colors in flags {at+=vertex_count}
    layout.surfaces=at
    if .Has_Surface in flags {at+=vertex_count*size_of(asset.Surface_Vertex)/4}
    layout.islands=at
    if .Has_Islands in flags {at+=vertex_count*8/4}
    layout.triangles=at
    layout.words=at+triangle_words
    return
}

@(private)
page_block_valid :: proc "contextless" (flags:Mesh_Flags,page:Mesh_Page,size:int) -> bool {
    if page.vertex_count>MESH_PAGE_WORDS || page.triangle_words>MESH_PAGE_WORDS || page.words>MESH_PAGE_WORDS {return false}
    if mesh_page_layout(flags,page.vertex_count,page.triangle_words).words!=page.words {return false}
    return u64(page.data_offset)+u64(page.data_bytes)<=u64(size)
}

// How page_data stores the block of a page (mesh_page_layout): a stream over
// its words as they are (Mesh_Page.coded_bytes 0) or over a coding of them,
// whichever compresses smaller. The coding writes every field of the words
// as whole bytes and gathers the bytes of each field in a slot of its own,
// its low bytes and then its high bytes, so that the compressor meets values of one
// kind together. The runs are the clusters of the page, one shorter than
// PAGE_RUN_MERGE with the next.
//
//   u16 run count, and of each run u16 vertices and u16 words of triangles
//   u32 bytes of the headers, and of each slot u32 low bytes and u32 high bytes
//   the headers: of each stream but the triangles, of each run, of each set
//     of fields a byte (PAGE_SHARED, and the bytes of each ref from bit 1),
//     then of each field a byte (PAGE_DELTA, and the bytes of each code from
//     bit 1) and its base (1 byte for a field of 8 bits, else 2)
//   the slots: the refs of every set, then the fields of each stream
//   the bytes of the triangles of each run, coded
//   the tangent and normal of each vertex as they are, PAGE_KEPT bytes
//
// A value is the base plus its code, modulo the size of the field; with
// PAGE_DELTA, the value before it (the base for the first) plus the code
// unzigzagged. With PAGE_SHARED, a set (position, uv) has values only for
// its distinct vertices in the run, and a vertex refs the one it repeats: 0
// for a new one, else how many distinct ones back. A byte of a triangle is
// the zero codes met so far in the run less its code, so a vertex used for
// the first time codes as 0. The tangent and normal of a vertex are kept as
// they are: they repeat across the clusters of a page, which the compressor finds in
// those 6 bytes and loses in codes of steps. The fields and the kept bytes
// cover every bit of the words: any words code back bit for bit.

// The scratch mesh_page_decode needs: a coding is at most this long, else
// the page keeps its words.
@(private)
MESH_PAGE_SCRATCH_BYTES :: MESH_PAGE_WORDS*4+(MESH_PAGE_WORDS/(4*PAGE_RUN_MERGE)+1)*PAGE_RUN_BYTES+PAGE_TABLE_BYTES

@(private="file") PAGE_RUN_VERTICES :: 512 // the most vertices of a run
@(private="file") PAGE_RUN_MERGE :: 32     // a run of fewer vertices takes the next cluster
@(private="file") PAGE_RUN_BYTES :: 64     // the most a run adds in the run count and the headers
@(private="file") PAGE_DELTA :: 1          // of a field header: its codes are steps
@(private="file") PAGE_SHARED :: 1         // of a set header: values of distinct vertices
@(private="file") PAGE_KEPT :: 6           // bytes a vertex keeps: bits 16-31 of v_tangent, normal
@(private="file") PAGE_SLOTS_MAX :: 1+len(PAGE_FIELDS)
@(private="file") PAGE_TABLE_BYTES :: 2+4+PAGE_SLOTS_MAX*8

// A field of the words of an element of a stream: its word, its lowest bit,
// its size (8 or 16, on a whole byte) and its set, the fields a vertex
// repeats together.
@(private)
Page_Field :: struct {word,shift,bits,set:u8}

// The vertices (position xyz; uv), uv1, colors, surfaces (roughness,
// metallic, the rest; emission) and islands (center xyz and fate, the same
// for every vertex of one).
@(private)
PAGE_FIELDS :: [?]Page_Field{
    {0,0,16,0},{0,16,16,0},{1,0,16,0},{1,16,16,1},{2,0,16,1},
    {0,0,16,0},{0,16,16,0},
    {0,0,8,0},{0,8,8,0},{0,16,8,0},{0,24,8,0},
    {0,0,8,0},{0,8,8,0},{0,16,16,0},{1,0,16,1},{1,16,16,1},
    {0,0,16,0},{0,16,16,0},{1,0,16,0},{1,16,16,0},
}

// A stream of a block: its first word, the words of an element, its fields
// in PAGE_FIELDS, whether it keeps the last PAGE_KEPT bytes of each element
// as they are (the tangent and normal of a vertex) and whether it is the
// triangles, coded as bytes.
@(private)
Page_Stream :: struct {first,element_words:u32,field_first,field_count:u8,kept,triangles:bool}

@(private)
page_streams :: proc "contextless" (flags:Mesh_Flags,layout:Mesh_Page_Layout) -> (streams:[6]Page_Stream,count:int) {
    streams[0]={layout.vertices,4,0,5,true,false}
    count=1
    if .Has_Uv1 in flags {streams[count]={layout.uv1s,1,5,2,false,false};count+=1}
    if .Has_Colors in flags {streams[count]={layout.colors,1,7,4,false,false};count+=1}
    if .Has_Surface in flags {streams[count]={layout.surfaces,2,11,5,false,false};count+=1}
    if .Has_Islands in flags {streams[count]={layout.islands,2,16,4,false,false};count+=1}
    streams[count]={layout.triangles,1,0,0,false,true}
    count+=1
    return
}

// Decodes the block of a page from page_data, the blocks of every page of
// its mesh (Mesh_Geometry.page_data), into out[:page.words], with scratch of
// MESH_PAGE_SCRATCH_BYTES and the decoder of the reader.
@(private)
mesh_page_decode :: proc(flags:Mesh_Flags,page:Mesh_Page,page_data:[]u8,scratch:[]u8,
    out:[]u32,decoder:^asset.Stream_Decoder) -> asset.Error {
    if !page_block_valid(flags,page,len(page_data)) || page.data_bytes==0 ||
       len(out)<int(page.words) || int(page.coded_bytes)>len(scratch) {return .Corrupt}
    block:=page_data[page.data_offset:][:page.data_bytes]
    if page.coded_bytes==0 {return asset.unpack(decoder,block,mem.slice_to_bytes(out[:page.words]))}
    coded:=scratch[:page.coded_bytes]
    asset.unpack(decoder,block,coded) or_return
    return .None if page_expand(flags,page,coded,out) else .Corrupt
}

// A part of a coding: its bytes from at to end.
@(private="file")
Page_Part :: struct {at,end:int}

@(private="file")
u16_at :: #force_inline proc "contextless" (p:[^]u8,at:int) -> u32 {return u32(p[at])|u32(p[at+1])<<8}

@(private="file")
u32_at :: #force_inline proc "contextless" (p:[^]u8,at:int) -> u32 {return u16_at(p,at)|u16_at(p,at+2)<<16}

// The words of a block from its coding.
@(private="file")
page_expand :: proc "contextless" (flags:Mesh_Flags,page:Mesh_Page,coded:[]u8,out:[]u32) -> bool #no_bounds_check {
    size:=len(coded)
    c:=raw_data(coded)
    if size<2 {return false}
    runs:=int(u16_at(c,0))
    at:=2+runs*4
    if at>size {return false}
    vertices,triangles:u32
    for k in 0..<runs {
        n:=u16_at(c,2+k*4)
        if n==0 || n>PAGE_RUN_VERTICES {return false}
        vertices+=n
        triangles+=u16_at(c,4+k*4)
    }
    if vertices!=page.vertex_count || triangles!=page.triangle_words {return false}
    streams,count:=page_streams(flags,mesh_page_layout(flags,page.vertex_count,page.triangle_words))
    slots:=1
    kept:=0
    for stream in streams[:count] {
        slots+=int(stream.field_count)
        if stream.kept {kept+=PAGE_KEPT*int(page.vertex_count)}
    }
    // The headers, the low and high bytes of each slot, the triangles and the kept bytes.
    if at+4+slots*8>size {return false}
    parts:[2+2*PAGE_SLOTS_MAX+1]Page_Part
    end:=at+4+slots*8
    for k in 0..<1+2*slots {
        bytes:=int(u32_at(c,at+4*k))
        if bytes>size-end {return false}
        parts[k]={end,end+bytes}
        end+=bytes
    }
    tail:=1+2*slots
    parts[tail]={end,end+int(page.triangle_words)*4}
    parts[tail+1]={parts[tail].end,parts[tail].end+kept}
    if parts[tail+1].end!=size {return false}
    all:=PAGE_FIELDS
    headers:=&parts[0]
    // The refs and the values of each field of a run.
    refs,values:[PAGE_RUN_VERTICES]u16
    words:=raw_data(out)
    slots=1
    for stream in streams[:count] {
        slot_first:=slots
        slots+=int(stream.field_count)
        element:=u32(0)
        fields:=all[stream.field_first:][:stream.field_count]
        for k in 0..<runs {
            if stream.triangles {
                n:=int(u16_at(c,4+k*4))*4
                triangles_expand(c,&parts[tail],n,([^]u8)(&words[stream.first+element]))
                element+=u32(n/4)
                continue
            }
            n:=int(u16_at(c,2+k*4))
            for first:=0;first<len(fields); {
                last:=first+1
                for last<len(fields) && fields[last].set==fields[first].set {last+=1}
                if headers.at>=headers.end {return false}
                set:=c[headers.at]
                headers.at+=1
                if set>>1>2 || set&PAGE_SHARED==0 && set>>1!=0 {return false}
                shared:=set&PAGE_SHARED!=0
                count:=n
                if shared {
                    codes_expand(c,&parts[1],&parts[2],n,int(set>>1),0,0xffff,raw_data(&refs),false) or_return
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
                    field_expand(c,headers,&parts[2*slot+1],&parts[2*slot+2],count,fields[f].bits,raw_data(&values)) or_return
                    field_place(raw_data(&values),raw_data(&refs) if shared else nil,n,fields[f],([^]u8)(&words[stream.first+element*stream.element_words]),int(stream.element_words)*4)
                }
                first=last
            }
            element+=u32(n)
        }
        if stream.kept {
            src:=c[parts[tail+1].at:]
            for i in 0..<int(page.vertex_count) {
                vertex:=words[stream.first+u32(i)*stream.element_words:]
                vertex[2]=vertex[2]&0xffff|u32(intrinsics.unaligned_load((^u16)(&src[i*PAGE_KEPT])))<<16
                vertex[3]=intrinsics.unaligned_load((^u32)(&src[i*PAGE_KEPT+2]))
            }
        }
    }
    for part in parts[:tail] {
        if part.at!=part.end {return false}
    }
    return true
}

// The values of a field into each of n elements from base, stride bytes
// apart. With index, element i takes values[index[i]].
@(private="file")
field_place :: #force_inline proc "contextless" (values,index:[^]u16,n:int,f:Page_Field,base:[^]u8,stride:int) #no_bounds_check {
    if f.bits==8 {
        dst:=base[int(f.word)*4+int(f.shift)/8:]
        if index==nil {
            for i in 0..<n {dst[i*stride]=u8(values[i])}
        } else {
            for i in 0..<n {dst[i*stride]=u8(values[index[i]])}
        }
        return
    }
    dst:=([^]u16)(base[int(f.word)*4+int(f.shift)/8:])
    step:=stride/2
    if index==nil {
        for i in 0..<n {dst[i*step]=values[i]}
    } else {
        for i in 0..<n {dst[i*step]=values[index[i]]}
    }
}

// The m values of a field: its header and base, and its codes.
@(private="file")
field_expand :: #force_inline proc "contextless" (c:[^]u8,headers,low,high:^Page_Part,m:int,bits:u8,out:[^]u16) -> bool #no_bounds_check {
    wide:=bits>8
    need:=3 if wide else 2
    if need>headers.end-headers.at {return false}
    header:=c[headers.at]
    base:=u32(c[headers.at+1])|(u32(c[headers.at+2])<<8 if wide else 0)
    headers.at+=need
    bytes:=int(header>>1)
    if header&~u8(PAGE_DELTA|6)!=0 || bytes>int(bits/8) || base>>bits!=0 {return false}
    if header&PAGE_DELTA!=0 {return codes_expand(c,low,high,m,bytes,base,u32(1)<<bits-1,out,true)}
    return codes_expand(c,low,high,m,bytes,base,u32(1)<<bits-1,out,false)
}

// The values of m codes of bytes each (their low bytes, then their high
// bytes), from base, modulo size + 1.
@(private="file")
codes_expand :: #force_inline proc "contextless" (c:[^]u8,low,high:^Page_Part,m,bytes:int,base,size:u32,out:[^]u16,$DELTA:bool) -> bool #no_bounds_check {
    if bytes>2 || bytes>=1 && m>low.end-low.at || bytes==2 && m>high.end-high.at {return false}
    lo,hi:=c[low.at:],c[high.at:]
    value:=base
    switch bytes {
    case 0: for i in 0..<m {out[i]=u16(base)}
    case 1: codes_add(lo,nil,out,m,&value,size,DELTA)
    case 2: codes_add(lo,hi,out,m,&value,size,DELTA)
    }
    if bytes>=1 {low.at+=m}
    if bytes==2 {high.at+=m}
    return true
}

@(private="file")
codes_add :: #force_inline proc "contextless" (lo,hi:[^]u8,out:[^]u16,m:int,value:^u32,size:u32,$DELTA:bool) #no_bounds_check {
    v:=value^
    for i in 0..<m {
        code:=u32(lo[i])|(u32(hi[i])<<8 if hi!=nil else 0)
        when DELTA {
            v=(v+((code>>1)~(0-(code&1))))&size
            out[i]=u16(v)
        } else {
            out[i]=u16((v+code)&size)
        }
    }
    value^=v
}

// The m bytes of the triangles of a run.
@(private="file")
triangles_expand :: #force_inline proc "contextless" (c:[^]u8,part:^Page_Part,m:int,out:[^]u8) #no_bounds_check {
    src:=c[part.at:]
    met:=u32(0)
    for j in 0..<m {
        out[j]=u8(met-u32(src[j]))
        met+=u32(src[j]==0)
    }
    part.at+=m
}
