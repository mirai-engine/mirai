package migrate

import "core:math"
import "core:mem"
import "mirai:asset"
import mm "mirai:std/math"

// Version 15 kept a vertex of a cluster in 16 bytes: x | y << 16, z | u << 16,
// v | its tangent << 16 (an angle of 15 bits about its normal, from the axis
// math.tangent_axes gives, and the sign of its bitangent in bit 15), and its
// normal octahedral in two snorm16 (math.normal_pack). Version 16 keeps it in
// 14 (Cluster_Vertex_16): the step decodes the blocks of the pages as
// version 15 laid them out and coded them, and puts them again
// (pages_put_16). The other tables stay as they are.

@(private) VERTEX_WORDS_15 :: 4
@(private="file") RUN_VERTICES_15 :: 512
@(private="file") KEPT_15 :: 6 // bytes a vertex kept as they were: bits 16-31 of its third word, and its fourth

// A field of an element of a stream of version 15: its lowest bit, its size
// (8 or 16) and its set.
@(private="file")
Field_15 :: struct {bit,bits,set:u8}

@(private="file")
FIELDS_15 :: [?]Field_15{
    {0,16,0},{16,16,0},{32,16,0},{48,16,1},{64,16,1},
    {0,16,0},{16,16,0},
    {0,8,0},{8,8,0},{16,8,0},{24,8,0},
    {0,8,0},{8,8,0},{16,16,0},{32,16,1},{48,16,1},
    {0,16,0},{16,16,0},{32,16,0},{48,16,0},
}

@(private="file")
Stream_15 :: struct {first,element_words:u32,field_first,field_count:int,kept,triangles:bool}

// Where the streams of a block of version 15 start, in words, and its words.
@(private)
Layout_15 :: struct {uv1s,colors,surfaces,islands,triangles,words:u32}

@(private)
layout_15 :: proc "contextless" (flags:Mesh_Flags_16,vertices,triangle_words:u32) -> (l:Layout_15) {
    at:=vertices*VERTEX_WORDS_15
    l.uv1s=at
    if .Has_Uv1 in flags {at+=vertices}
    l.colors=at
    if .Has_Colors in flags {at+=vertices}
    l.surfaces=at
    if .Has_Surface in flags {at+=vertices*2}
    l.islands=at
    if .Has_Islands in flags {at+=vertices*2}
    l.triangles=at
    l.words=at+triangle_words
    return
}

@(private="file")
streams_15 :: proc "contextless" (flags:Mesh_Flags_16,l:Layout_15) -> (streams:[6]Stream_15,count:int) {
    streams[0]={0,4,0,5,true,false}
    count=1
    if .Has_Uv1 in flags {streams[count]={l.uv1s,1,5,2,false,false};count+=1}
    if .Has_Colors in flags {streams[count]={l.colors,1,7,4,false,false};count+=1}
    if .Has_Surface in flags {streams[count]={l.surfaces,2,11,5,false,false};count+=1}
    if .Has_Islands in flags {streams[count]={l.islands,2,16,4,false,false};count+=1}
    streams[count]={l.triangles,1,0,0,false,true}
    count+=1
    return
}

// A part of a coding: its bytes from at to end.
@(private="file")
Part :: struct {at,end:int}

@(private="file")
u16_at :: proc(c:[]u8,at:int) -> (u32,bool) {
    if at<0 || at+2>len(c) {return 0,false}
    return u32(c[at])|u32(c[at+1])<<8,true
}

// The words of a block of version 15 from its coding: the inverse of the
// page_code of version 15.
@(private="file")
expand_15 :: proc(flags:Mesh_Flags_16,vertices,triangle_words:u32,c:[]u8,out:[]u32) -> bool {
    l:=layout_15(flags,vertices,triangle_words)
    if len(out)<int(l.words) {return false}
    runs_word,ok:=u16_at(c,0)
    if !ok {return false}
    runs:=int(runs_word)
    run_vertices:=make([]u32,runs,context.temp_allocator)
    run_words:=make([]u32,runs,context.temp_allocator)
    total_vertices,total_words:u32
    for k in 0..<runs {
        run_vertices[k] = u16_at(c,2+k*4) or_return
        run_words[k] = u16_at(c,4+k*4) or_return
        if run_vertices[k]>RUN_VERTICES_15 {return false}
        total_vertices+=run_vertices[k]
        total_words+=run_words[k]
    }
    if total_vertices!=vertices || total_words!=triangle_words {return false}
    streams,count:=streams_15(flags,l)
    slots:=1
    for stream in streams[:count] {slots+=stream.field_count}
    at:=2+runs*4
    end:=at+4+slots*8
    if end>len(c) {return false}
    parts:=make([]Part,2+2*slots,context.temp_allocator)
    for k in 0..<1+2*slots {
        low:=u16_at(c,at+4*k) or_return
        high:=u16_at(c,at+4*k+2) or_return
        bytes:=int(low|high<<16)
        if bytes>len(c)-end {return false}
        parts[k]={end,end+bytes}
        end+=bytes
    }
    tail:=1+2*slots
    if end+int(triangle_words)*4+KEPT_15*int(vertices)!=len(c) {return false}
    parts[tail]={end,end+int(triangle_words)*4}
    kept:=parts[tail].end
    for &w in out[:l.words] {w=0}
    all:=FIELDS_15
    headers:=&parts[0]
    refs:=make([]u32,RUN_VERTICES_15,context.temp_allocator)
    values:=make([]u32,RUN_VERTICES_15,context.temp_allocator)
    slots=1
    for stream in streams[:count] {
        slot_first:=slots
        slots+=stream.field_count
        element:=u32(0)
        fields:=all[stream.field_first:][:stream.field_count]
        for k in 0..<runs {
            if stream.triangles {
                n:=int(run_words[k])*4
                part:=&parts[tail]
                if part.at+n>part.end {return false}
                bytes:=mem.slice_to_bytes(out[stream.first+element:][:n/4])
                met:=u32(0)
                for j in 0..<n {
                    code:=u32(c[part.at+j])
                    bytes[j]=u8(met-code)
                    met+=u32(code==0)
                }
                part.at+=n
                element+=u32(n/4)
                continue
            }
            n:=int(run_vertices[k])
            for first:=0;first<len(fields); {
                last:=first+1
                for last<len(fields) && fields[last].set==fields[first].set {last+=1}
                if headers.at>=headers.end {return false}
                set:=c[headers.at]
                headers.at+=1
                if set>>1>2 || set&1==0 && set>>1!=0 {return false}
                shared:=set&1!=0
                unique:=n
                if shared {
                    codes_15(c,&parts[1],&parts[2],refs[:n],int(set>>1),0,0xffff,false) or_return
                    unique=0
                    for i in 0..<n {
                        ref:=int(refs[i])
                        if ref>unique {return false}
                        refs[i]=u32(unique-ref)
                        unique+=int(ref==0)
                    }
                }
                for f in first..<last {
                    slot:=slot_first+f
                    field:=fields[f]
                    wide:=field.bits>8
                    need:=3 if wide else 2
                    if headers.at+need>headers.end {return false}
                    header:=c[headers.at]
                    base:=u32(c[headers.at+1])|(u32(c[headers.at+2])<<8 if wide else 0)
                    headers.at+=need
                    bytes:=int(header>>1)
                    if header&~u8(7)!=0 || bytes>int(field.bits/8) {return false}
                    codes_15(c,&parts[2*slot+1],&parts[2*slot+2],values[:unique],bytes,base,u32(1)<<field.bits-1,header&1!=0) or_return
                    for i in 0..<n {
                        value:=values[refs[i]] if shared else values[i]
                        bit:=(element+u32(i))*stream.element_words*32+u32(field.bit)
                        out[stream.first+bit/32]|=value<<(bit%32)
                    }
                }
                first=last
            }
            element+=u32(n)
        }
        if stream.kept {
            if kept+KEPT_15*int(vertices)>len(c) {return false}
            for i in 0..<int(vertices) {
                b:=c[kept+i*KEPT_15:]
                vertex:=out[u32(i)*VERTEX_WORDS_15:]
                vertex[2]=vertex[2]&0xffff|(u32(b[0])|u32(b[1])<<8)<<16
                vertex[3]=u32(b[2])|u32(b[3])<<8|u32(b[4])<<16|u32(b[5])<<24
            }
        }
    }
    for part in parts[:tail+1] {
        if part.at!=part.end {return false}
    }
    return true
}

// The values of codes of bytes each (their low bytes, then their high bytes),
// from base, modulo size + 1: offsets, or zigzagged steps with delta.
@(private="file")
codes_15 :: proc(c:[]u8,low,high:^Part,out:[]u32,bytes:int,base,size:u32,delta:bool) -> bool {
    m:=len(out)
    if bytes>2 || bytes>=1 && m>low.end-low.at || bytes==2 && m>high.end-high.at {return false}
    value:=base
    for i in 0..<m {
        code:=u32(0)
        if bytes>=1 {code=u32(c[low.at+i])}
        if bytes==2 {code|=u32(c[high.at+i])<<8}
        if bytes==0 {out[i]=base;continue}
        if delta {
            value=(value+((code>>1)~(0-(code&1))))&size
            out[i]=value
        } else {out[i]=(value+code)&size}
    }
    if bytes>=1 {low.at+=m}
    if bytes==2 {high.at+=m}
    return true
}

// The vertex of version 16 of one of version 15.
@(private="file")
vertex_16 :: proc(w:[]u32) -> Cluster_Vertex_16 {
    _,along,across:=mm.tangent_axes(w[3])
    angle:=f32(w[2]>>16&0x7fff)*(math.TAU/32768)
    tangent:=along*math.cos(angle)+across*math.sin(angle)
    sign:f32=-1 if w[2]>>31!=0 else 1
    return {xy=w[0],z_u=w[1],v=u16(w[2]),frame=mm.frame_pack(mm.normal_unpack(w[3]),tangent,sign)}
}

@(private)
mesh_16 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    doc:asset.Document
    asset.document_for_migration(&doc,old.data,asset.KIND_MESH,15) or_return
    defer asset.document_destroy(&doc)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    info:=make([dynamic]Mesh_Info_16)
    pages:=make([dynamic]Mesh_Page_16)
    data:=make([dynamic]u8)
    asset.document_rows(&doc,&types,"mesh",&info) or_return
    asset.document_rows(&doc,&types,"pages",&pages) or_return
    asset.document_rows(&doc,&types,"page_data",&data) or_return
    if len(info)!=1 || len(pages)==0 {return nil,.Corrupt}
    flags:=info[0].flags
    g:=Geometry_16{flags=flags,pages=pages[:]}
    vertices,words:u64
    largest:u32
    for page in pages {
        if u64(page.first_vertex)!=vertices || u64(page.first_triangle)!=words || page.vertex_count>MESH_PAGE_WORDS_16 || page.triangle_words>MESH_PAGE_WORDS_16 {return nil,.Corrupt}
        if u64(page.data_offset)+u64(page.data_bytes)>u64(len(data)) || page.data_bytes==0 {return nil,.Corrupt}
        vertices+=u64(page.vertex_count)
        words+=u64(page.triangle_words)
        largest=max(largest,layout_15(flags,page.vertex_count,page.triangle_words).words)
    }
    if vertices!=u64(info[0].vertex_count) {return nil,.Corrupt}
    g.vertices=make([]Cluster_Vertex_16,vertices)
    if .Has_Uv1 in flags {g.uv1s=make([]u32,vertices)}
    if .Has_Colors in flags {g.colors=make([]u32,vertices)}
    if .Has_Surface in flags {g.surfaces=make([]asset.Surface_Vertex,vertices)}
    if .Has_Islands in flags {g.islands=make([]Island_Vertex_16,vertices)}
    g.triangles=make([]u32,words)
    block:=make([]u32,largest)
    decoder:asset.Stream_Decoder
    asset.stream_decoder_init(&decoder) or_return
    defer asset.stream_decoder_destroy(&decoder)
    for page in pages {
        l:=layout_15(flags,page.vertex_count,page.triangle_words)
        if page.words!=l.words {return nil,.Corrupt}
        packed:=data[page.data_offset:][:page.data_bytes]
        if page.coded_bytes==0 {
            asset.unpack(&decoder,packed,mem.slice_to_bytes(block[:l.words])) or_return
        } else {
            if page.coded_bytes>SCRATCH_BYTES_16 {return nil,.Corrupt}
            coded:=make([]u8,page.coded_bytes)
            asset.unpack(&decoder,packed,coded) or_return
            if !expand_15(flags,page.vertex_count,page.triangle_words,coded,block) {return nil,.Corrupt}
        }
        first,n:=page.first_vertex,page.vertex_count
        for k in 0..<n {g.vertices[first+k]=vertex_16(block[k*VERTEX_WORDS_15:][:VERTEX_WORDS_15])}
        stream :: proc(to:[]$T,first,n:u32,block:[]u32,at:u32) {
            copy(mem.slice_to_bytes(to[first:][:n]),mem.slice_to_bytes(block[at:][:n*size_of(T)/4]))
        }
        if .Has_Uv1 in flags {stream(g.uv1s,first,n,block,l.uv1s)}
        if .Has_Colors in flags {stream(g.colors,first,n,block,l.colors)}
        if .Has_Surface in flags {stream(g.surfaces,first,n,block,l.surfaces)}
        if .Has_Islands in flags {stream(g.islands,first,n,block,l.islands)}
        copy(g.triangles[page.first_triangle:][:page.triangle_words],block[l.triangles:l.words])
    }
    pages_put_16(&doc,&types,g) or_return
    doc.kind_version=16
    return asset.document_bytes(&doc)
}
