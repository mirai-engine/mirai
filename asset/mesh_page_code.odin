package asset

import "base:intrinsics"
import "core:mem"
import "core:slice"
import "mirai:std/compressor/data"
import "mirai:std/base"

// How page_data stores the block of a page (mesh_page_layout): a stream over
// its words as they are (Mesh_Page.coded_bytes 0) or over a coding of them,
// whichever compresses smaller. The coding writes every field of the words
// (of up to 16 bits, anywhere in its element) in a slot of its own. Byte
// widths split into low and high planes. Other widths pack tightly, or use
// groups with a mask of exceptions in the high plane. The runs
// are the clusters of the page, one shorter than PAGE_RUN_MERGE with the next.
//
//   u16 run count, and of each run u16 vertices and u16 words of triangles (bit 15 raw)
//   u32 bytes of the headers, and of each slot u32 low bytes and u32 high bytes
//   the headers: of each stream but the triangles, of each run, of each set
//     of fields a byte (PAGE_SHARED, and the ref width from bit 1), then
//     of each field a byte (PAGE_DELTA, and the code width from bit 1) and
//     its base (1 byte for a field of 8 bits, else 2). Width PAGE_PATCHED
//     adds one control per group. The triangle controls follow all fields.
//   the slots: the refs of every set, then the fields of each stream
//   the bytes of the triangles of each run, coded
//
// A value is the base plus its code, modulo the size of the field; with
// PAGE_DELTA, the value before it (the base for the first) plus the code
// unzigzagged. With PAGE_SHARED, a set (position, uv, frame) has values only
// for its distinct vertices in the run, and a vertex refs the one it
// repeats: 0 for a new one, else how many distinct ones back. The fields cover every bit of
// the elements, and the words past the last vertex to a whole word are zero:
// any block gathered (mesh_page_gather) codes back bit for bit.

// The scratch mesh_page_decode needs: a coding is at most this long, else
// the page keeps its words.
MESH_PAGE_SCRATCH_BYTES :: MESH_PAGE_WORDS*4+(MESH_PAGE_WORDS/(4*PAGE_RUN_MERGE)+1)*PAGE_RUN_BYTES+PAGE_TABLE_BYTES

@(private="file") PAGE_RUN_VERTICES :: 512 // the most vertices of a run
@(private="file") PAGE_RUN_MERGE :: 32     // a run of fewer vertices takes the next cluster
@(private="file") PAGE_RUN_BYTES :: 80     // the most a run adds in the run count and the headers
@(private="file") PAGE_DELTA :: 1          // of a field header: its codes are steps
@(private="file") PAGE_SHARED :: 1         // of a set header: values of distinct vertices
@(private="file") PAGE_FIELDS_MAX :: 8     // of a stream
@(private="file") PAGE_SLOTS_MAX :: 1+len(PAGE_FIELDS)
@(private="file") PAGE_TABLE_BYTES :: 2+4+PAGE_SLOTS_MAX*8

// A field of an element of a stream: its lowest bit in the element, its
// size (1 to 16 bits) and its set, the fields a vertex repeats together.
@(private)
Page_Field :: struct {bit,bits,set:u8}

// The vertices (position xyz; uv; the normal xy and the tangent of the
// frame), uv1, colors, surfaces (roughness, metallic, the rest; emission)
// and islands (center xyz and fate, the same for every vertex of one).
@(private)
PAGE_FIELDS :: [?]Page_Field{
    {0,16,0},{16,16,0},{32,16,0},{48,16,1},{64,16,1},{80,11,2},{91,11,2},{102,10,2},
    {0,16,0},{16,16,0},
    {0,8,0},{8,8,0},{16,8,0},{24,8,0},
    {0,8,0},{8,8,0},{16,16,0},{32,16,1},{48,16,1},
    {0,16,0},{16,16,0},{32,16,0},{48,16,0},
}

// A stream of a block: its first word, the bits of an element, its fields
// in PAGE_FIELDS and whether it is the triangles, coded as bytes.
@(private)
Page_Stream :: struct {first,element_bits:u32,field_first,field_count:u8,triangles:bool}

@(private)
page_streams :: proc "contextless" (flags:Mesh_Flags,layout:Mesh_Page_Layout) -> (streams:[6]Page_Stream,count:int) {
    streams[0]={layout.vertices,size_of(Cluster_Vertex)*8,0,8,false}
    count=1
    if .Has_Uv1 in flags {streams[count]={layout.uv1s,32,8,2,false};count+=1}
    if .Has_Colors in flags {streams[count]={layout.colors,32,10,4,false};count+=1}
    if .Has_Surface in flags {streams[count]={layout.surfaces,64,14,5,false};count+=1}
    if .Has_Islands in flags {streams[count]={layout.islands,64,19,4,false};count+=1}
    streams[count]={layout.triangles,0,0,0,true}
    count+=1
    return
}

// The value of a field of bits bits at bit `at` of words, within two words.
@(private="file")
field_get :: #force_inline proc "contextless" (words:[]u32,at:u32,bits:u8) -> u32 {
    word,shift:=at>>5,at&31
    value:=words[word]>>shift
    if shift+u32(bits)>32 {value|=words[word+1]<<(32-shift)}
    return value&(u32(1)<<bits-1)
}

// Decodes the block of a page from page_data, the blocks of every page of
// its mesh (Mesh_Geometry.page_data), into out[:page.words], with scratch of
// MESH_PAGE_SCRATCH_BYTES and the decoder of the reader.
mesh_page_decode :: proc(flags:Mesh_Flags,page:Mesh_Page,page_data:[]u8,scratch:[]u8,
    out:[]u32,decoder:^Stream_Decoder) -> Error {
    if !page_block_valid(flags,page,len(page_data)) || page.data_bytes==0 ||
       len(out)<int(page.words) || int(page.coded_bytes)>len(scratch) {return .Corrupt}
    block:=page_data[page.data_offset:][:page.data_bytes]
    if page.coded_bytes==0 {return unpack(decoder,block,mem.slice_to_bytes(out[:page.words]))}
    coded:=scratch[:page.coded_bytes]
    unpack(decoder,block,coded) or_return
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
        if n>PAGE_RUN_VERTICES {return false}
        vertices+=n
        triangles+=u16_at(c,4+k*4)&~u32(PAGE_TRIANGLE_RAW)
    }
    if vertices!=page.vertex_count || triangles!=page.triangle_words {return false}
    streams,count:=page_streams(flags,mesh_page_layout(flags,page.vertex_count,page.triangle_words))
    slots:=1
    for stream in streams[:count] {slots+=int(stream.field_count)}
    // The headers, the low and high bytes of each slot and the triangles.
    if at+4+slots*8>size {return false}
    parts:[1+2*PAGE_SLOTS_MAX+1]Page_Part
    end:=at+4+slots*8
    for k in 0..<1+2*slots {
        bytes:=int(u32_at(c,at+4*k))
        if bytes>size-end {return false}
        parts[k]={end,end+bytes}
        end+=bytes
    }
    tail:=1+2*slots
    parts[tail]={end,size}
    all:=PAGE_FIELDS
    headers:=&parts[0]
    // The refs and the values of each field of a run.
    refs,values:[PAGE_RUN_VERTICES]u16
    words:=raw_data(out)
    // Fields cover each element. Only the last odd vertex has a padding half-word.
    if page.vertex_count&1!=0 {words[page.vertex_count*size_of(Cluster_Vertex)/4]=0}
    slots=1
    for stream in streams[:count] {
        slot_first:=slots
        slots+=int(stream.field_count)
        element:=u32(0)
        fields:=all[stream.field_first:][:stream.field_count]
        for k in 0..<runs {
            if stream.triangles {
                entry:=u16_at(c,4+k*4)
                n:=int(entry&~u32(PAGE_TRIANGLE_RAW))*4
                dst:=([^]u8)(words[stream.first+element:])
                triangles_expand(c,headers,&parts[tail],n,dst,entry&PAGE_TRIANGLE_RAW!=0) or_return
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
                if set>>1>PAGE_PATCHED || set&PAGE_SHARED==0 && set>>1!=0 {return false}
                shared:=set&PAGE_SHARED!=0
                count:=n
                if shared {
                    codes_expand(c,headers,&parts[1],&parts[2],n,int(set>>1),0,0xffff,raw_data(&refs),false) or_return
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
                    field_place(raw_data(&values),raw_data(&refs) if shared else nil,n,fields[f],words[stream.first:],element*stream.element_bits,stream.element_bits)
                }
                first=last
            }
            element+=u32(n)
        }
    }
    for part in parts[:tail+1] {
        if part.at!=part.end {return false}
    }
    return true
}

// The only unaligned bit fields are the three parts of the 32-bit vertex frame.
// Write the low part before OR-ing in the other two.
@(private="file")
field_place :: #force_inline proc "contextless" (values,index:[^]u16,n:int,f:Page_Field,words:[^]u32,first,element_bits:u32) #no_bounds_check {
    at:=([^]u8)(words)[first>>3:]
    step:=element_bits>>3
    if f.bits==16 {
        dst:=([^]u16)(at[f.bit>>3:])
        for i in 0..<n {dst[i*int(step>>1)]=values[index[i]] if index!=nil else values[i]}
    } else if f.bits==8 {
        dst:=at[f.bit>>3:]
        for i in 0..<n {dst[i*int(step)]=u8(values[index[i]] if index!=nil else values[i])}
    } else {
        shift:=f.bit-80
        for i in 0..<n {
            v:=u32(values[index[i]] if index!=nil else values[i])
            frame:=(^u32)(&at[10+i*size_of(Cluster_Vertex)])
            before:=intrinsics.unaligned_load(frame) if shift!=0 else u32(0)
            intrinsics.unaligned_store(frame,before|(v<<shift))
        }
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
    width:=int(header>>1)
    if (width!=PAGE_PATCHED && width>int(bits)) || base>>bits!=0 {return false}
    if header&PAGE_DELTA!=0 {return codes_expand(c,headers,low,high,m,width,base,u32(1)<<bits-1,out,true)}
    return codes_expand(c,headers,low,high,m,width,base,u32(1)<<bits-1,out,false)
}

// The values of m codes from base, modulo size + 1.
@(private="file")
codes_expand :: #force_inline proc "contextless" (c:[^]u8,headers,low,high:^Page_Part,m,width:int,base,size:u32,out:[^]u16,$DELTA:bool) -> bool #no_bounds_check {
    if width%8!=0 {
        groups_expand(c,headers,low,high,m,out,width) or_return
        value:=base
        for i in 0..<m {
            code:=u32(out[i])
            when DELTA {
                value=(value+((code>>1)~(0-(code&1))))&size
                out[i]=u16(value)
            } else {out[i]=u16((value+code)&size)}
        }
        return true
    }
    planes:=width/8
    if planes>=1 && m>low.end-low.at || planes==2 && m>high.end-high.at {return false}
    lo,hi:=c[low.at:],c[high.at:]
    value:=base
    switch planes {
    case 0: for i in 0..<m {out[i]=u16(base)}
    case 1: codes_add(lo,nil,out,m,&value,size,DELTA)
    case 2: codes_add(lo,hi,out,m,&value,size,DELTA)
    }
    if planes>=1 {low.at+=m}
    if planes==2 {high.at+=m}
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

// Use the last 16 directed edges and 16 vertices in the decoded triplets as FIFOs.
// The edge slot and its position in the new triangle preserve all three indices in order.
// The remaining vertex is the next first use (bit 6 clear), or a distance from it.
// With no edge, two new vertices and one recent one fit in one control. Otherwise
// bits 0..2 select explicit distances, with the other vertices implicit first uses.
@(private="file") PAGE_TRIANGLE_RAW :: 1<<15

@(private="file")
triangles_expand :: proc "contextless" (c:[^]u8,headers,part:^Page_Part,m:int,out:[^]u8,raw:bool) -> bool #no_bounds_check {
    if raw {
        if m>part.end-part.at {return false}
        copy(out[:m],c[part.at:][:m])
        part.at+=m
        return true
    }
    n:=m/3
    if n>headers.end-headers.at {return false}
    controls:=c[headers.at:]
    headers.at+=n
    at:=part.at
    next:=u8(0)
    for t in 0..<n {
        at_vertex:=3*t
        code:=int(controls[t])
        if code<128 {
            rank,rotation:=code&15,code>>4&3
            start:=at_vertex-3*(rank/3+1)
            if start<0 || rotation==3 {return false}
            a,b:=out[start+(rank+1)%3],out[start+rank%3]
            d:=next
            if code&64==0 {next+=1}
            else {
                if at>=part.end {return false}
                d-=c[at]
                at+=1
            }
            out[at_vertex+rotation]=a
            out[at_vertex+(rotation+1)%3]=b
            out[at_vertex+(rotation+2)%3]=d
        } else if code<176 {
            back,slot:=1+(code&15),code>>4&3
            if back>at_vertex {return false}
            v:=out[at_vertex-back]
            out[at_vertex]=v if slot==0 else next
            out[at_vertex+1]=v if slot==1 else next+u8(slot==2)
            out[at_vertex+2]=v if slot==2 else next+1
            next+=2
        } else if code>=248 {
            #unroll for k in 0..<3 {
                if code&(1<<uint(k))!=0 {
                    if at>=part.end {return false}
                    out[at_vertex+k]=next-c[at]
                    at+=1
                } else {
                    out[at_vertex+k]=next
                    next+=1
                }
            }
        } else {return false}
    }
    pad:=m-3*n
    if pad>part.end-at {return false}
    for k in 0..<pad {out[3*n+k]=c[at+k]}
    part.at=at+pad
    return true
}

@(private="file")
triangles_write :: proc(coder:^Page_Coder,src:[]u8) -> (raw,ok:bool) {
    if len(src)==0 {return false,true}
    n:=len(src)/3
    h,first:=len(coder.headers),len(coder.triangles)
    if resize(&coder.headers,h+n)!=nil || resize(&coder.triangles,first+len(src))!=nil {return}
    controls,extra:=coder.headers[h:],coder.triangles[first:]
    next,at:=u8(0),0
    for t in 0..<n {
        j:=t*3
        tri:=src[j:][:3]
        found:=false
        for rank in 0..<min(j,16) {
            start:=j-3*(rank/3+1)
            a,b:=src[start+(rank+1)%3],src[start+rank%3]
            for r in 0..<3 {
                if tri[r]!=a || tri[(r+1)%3]!=b {continue}
                code:=u8(rank|r<<4)
                v:=tri[(r+2)%3]
                if v==next {next+=1}
                else {code|=64;extra[at]=next-v;at+=1}
                controls[t]=code
                found=true
                break
            }
            if found {break}
        }
        if found {continue}
        mask:=u8(0)
        old:=at
        for v,k in tri {
            if v==next {next+=1}
            else {extra[at]=next-v;at+=1;mask|=1<<uint(k)}
        }
        controls[t]=248|mask
        if at==old+1 {
            slot:=int(intrinsics.count_trailing_zeros(mask))
            for back in 0..<min(j,16) {
                if src[j-1-back]==tri[slot] {
                    controls[t]=u8(128|slot<<4|back)
                    at=old
                    break
                }
            }
        }
    }
    at+=copy(extra[at:],src[3*n:])
    if n+at>=len(src) {
        base.truncate(&coder.headers,h)
        copy(extra,src)
        return true,true
    }
    base.truncate(&coder.triangles,first+at)
    return false,true
}

// What page_code works in, made once for every page of a mesh.
@(private)
Page_Coder :: struct {
    runs:[dynamic][2]u32, // vertices and words of triangles
    values:[PAGE_FIELDS_MAX][dynamic]u32,
    unique,sorted,offsets,steps,refs:[dynamic]u32,
    first:[dynamic]int, // of each distinct vertex of a set, the first vertex with it
    headers,triangles:[dynamic]u8,
    slots:[PAGE_SLOTS_MAX][2][dynamic]u8, // low and high bytes
}

@(private)
page_coder_make :: proc(allocator:=context.allocator) -> Page_Coder {
    coder:Page_Coder
    coder.runs=make([dynamic][2]u32,allocator)
    for &v in coder.values {v=make([dynamic]u32,allocator)}
    coder.unique=make([dynamic]u32,allocator)
    coder.sorted=make([dynamic]u32,allocator)
    coder.offsets=make([dynamic]u32,allocator)
    coder.steps=make([dynamic]u32,allocator)
    coder.refs=make([dynamic]u32,allocator)
    coder.first=make([dynamic]int,allocator)
    coder.headers=make([dynamic]u8,allocator)
    coder.triangles=make([dynamic]u8,allocator)
    for &slot in coder.slots {for &bytes in slot {bytes=make([dynamic]u8,allocator)}}
    return coder
}

@(private)
page_coder_destroy :: proc(coder:^Page_Coder) {
    delete(coder.runs)
    for v in coder.values {delete(v)}
    delete(coder.unique);delete(coder.sorted);delete(coder.offsets);delete(coder.steps);delete(coder.refs);delete(coder.first)
    delete(coder.headers);delete(coder.triangles)
    for slot in coder.slots {for bytes in slot {delete(bytes)}}
    coder^={}
}

@(private="file")
Page_Writer :: struct {out:[]u8,at:int}

@(private="file")
put :: proc(w:^Page_Writer,value:u32,bytes:int) -> bool {
    if w.at+bytes>len(w.out) {return false}
    for k in 0..<bytes {w.out[w.at+k]=u8(value>>uint(8*k))}
    w.at+=bytes
    return true
}

@(private="file")
put_bytes :: proc(w:^Page_Writer,bytes:[]u8) -> bool {
    if w.at+len(bytes)>len(w.out) {return false}
    copy(w.out[w.at:],bytes)
    w.at+=len(bytes)
    return true
}

// The coding of the block of a page of g, gathered in block, into out. False
// without room in out or memory.
@(private)
page_code :: proc(coder:^Page_Coder,g:Mesh_Geometry,page:Mesh_Page,block:[]u32,out:[]u8) -> (size:int,ok:bool) {
    runs:=&coder.runs
    clear(runs)
    tiled:=true
    vertex,triangle:=page.first_vertex,page.first_triangle
    for c in g.clusters[page.first_cluster:][:page.cluster_count] {
        if c.vertex_first!=vertex || c.triangle_first!=triangle {tiled=false;break}
        n,t:=cluster_vertex_count(c),cluster_triangle_words(c)
        if len(runs)>0 && runs[len(runs)-1].x<PAGE_RUN_MERGE {
            runs[len(runs)-1]+={n,t}
        } else if _,error:=append(runs,[2]u32{n,t});error!=nil {return}
        vertex+=n
        triangle+=t
    }
    if !tiled || vertex!=page.first_vertex+page.vertex_count || triangle!=page.first_triangle+page.triangle_words {
        clear(runs)
        left:=[2]u32{page.vertex_count,page.triangle_words}
        for left.x>0 || left.y>0 {
            run:=[2]u32{min(left.x,PAGE_RUN_VERTICES),min(left.y,PAGE_RUN_VERTICES)}
            if _,error:=append(runs,run);error!=nil {return}
            left-=run
        }
    }
    if len(runs)>0xffff {return}
    clear(&coder.headers);clear(&coder.triangles)
    for &slot in coder.slots {for &bytes in slot {clear(&bytes)}}
    streams,count:=page_streams(g.flags,mesh_page_layout(g.flags,page.vertex_count,page.triangle_words))
    all:=PAGE_FIELDS
    slots:=1
    for stream in streams[:count] {
        slot_first:=slots
        slots+=int(stream.field_count)
        element:=u32(0)
        fields:=all[stream.field_first:][:stream.field_count]
        for &run in runs {
            if stream.triangles {
                source:=mem.slice_to_bytes(block[stream.first+element:][:run.y])
                element+=run.y
                raw,ok:=triangles_write(coder,source)
                if !ok {return}
                if raw {run.y|=PAGE_TRIANGLE_RAW}
                continue
            }
            n:=int(run.x)
            if n>PAGE_RUN_VERTICES {return}
            for f,k in fields {
                if resize(&coder.values[k],n)!=nil {return}
                for i in 0..<n {coder.values[k][i]=field_get(block[stream.first:],(element+u32(i))*stream.element_bits+u32(f.bit),f.bits)}
            }
            for first:=0;first<len(fields); {
                last:=first+1
                for last<len(fields) && fields[last].set==fields[first].set {last+=1}
                distinct_refs(coder,first,last,n) or_return
                shared,width:=false,0
                if len(coder.first)<n {
                    plain,cost:=0,0
                    width,cost=codes_plan(coder.refs[:])
                    for f in first..<last {
                        plain+=field_cost(coder,coder.values[f][:],fields[f].bits) or_return
                        distinct_values(coder,f) or_return
                        cost+=field_cost(coder,coder.unique[:],fields[f].bits) or_return
                    }
                    shared=cost<plain
                }
                if shared {
                    if _,error:=append(&coder.headers,u8(PAGE_SHARED|width<<1));error!=nil {return}
                    codes_write(&coder.headers,&coder.slots[0],coder.refs[:],width) or_return
                } else if _,error:=append(&coder.headers,0);error!=nil {return}
                for f in first..<last {
                    values:=coder.values[f][:]
                    if shared {
                        distinct_values(coder,f) or_return
                        values=coder.unique[:]
                    }
                    field_write(coder,&coder.slots[slot_first+f],values,fields[f].bits) or_return
                }
                first=last
            }
            element+=u32(n)
        }
    }
    w:=Page_Writer{out=out}
    put(&w,u32(len(runs)),2) or_return
    for run in runs {put(&w,run.x,2) or_return;put(&w,run.y,2) or_return}
    put(&w,u32(len(coder.headers)),4) or_return
    for slot in coder.slots[:slots] {
        for bytes in slot {put(&w,u32(len(bytes)),4) or_return}
    }
    put_bytes(&w,coder.headers[:]) or_return
    for slot in coder.slots[:slots] {
        for bytes in slot {put_bytes(&w,bytes[:]) or_return}
    }
    put_bytes(&w,coder.triangles[:]) or_return
    return w.at,true
}

// The refs of the n vertices of a run to the distinct values of the fields
// [first, last), into coder.refs, and the first vertex of each into coder.first.
@(private="file")
distinct_refs :: proc(coder:^Page_Coder,first,last,n:int) -> bool {
    if resize(&coder.refs,n)!=nil {return false}
    clear(&coder.first)
    // At most half full. A slot is the one-based index in first, so probing
    // preserves the order of first occurrence even on a hash collision.
    slots:[2*PAGE_RUN_VERTICES]u16
    for i in 0..<n {
        hash:=u32(0)
        for f in first..<last {hash=(hash~coder.values[f][i])*0x9e3779b1}
        slot:=int(hash~(hash>>16))&(len(slots)-1)
        for {
            if slots[slot]==0 {
                if _,error:=append(&coder.first,i);error!=nil {return false}
                slots[slot]=u16(len(coder.first))
                coder.refs[i]=0
                break
            }
            at:=int(slots[slot])-1
            j:=coder.first[at]
            same:=true
            for f in first..<last {same&&=coder.values[f][i]==coder.values[f][j]}
            if same {coder.refs[i]=u32(len(coder.first)-at);break}
            slot=(slot+1)&(len(slots)-1)
        }
    }
    return true
}

@(private="file")
distinct_values :: proc(coder:^Page_Coder,f:int) -> bool {
    if resize(&coder.unique,len(coder.first))!=nil {return false}
    for i,at in coder.first {coder.unique[at]=coder.values[f][i]}
    return true
}

// A group pays for one width, its packed low bits, and, only if that saves bytes,
// a 16-bit mask and the non-zero high parts (one or two bytes per exception).
@(private="file") PAGE_GROUP :: 16
@(private="file") PAGE_PATCHED :: 17

@(private="file")
group_plan :: proc(codes:[]u32) -> (control:u8,bytes:int) {
    histogram:[17]int
    wide:=0
    for code in codes {
        width:=int(bit_width(code))
        histogram[width]+=1
        wide=max(wide,width)
    }
    control,bytes=u8(wide),(wide*len(codes)+7)/8
    exceptions:=0
    for width:=wide-1;width>=0;width-=1 {
        exceptions+=histogram[width+1]
        extra:=1+int(wide-width>8)
        cost:=(width*len(codes)+7)/8+2+exceptions*extra
        if cost<bytes {control,bytes=u8(width|extra<<5),cost}
    }
    return
}

// Compare what actually gets written. Significant bits only break ties between
// predictors of the same size, preserving the more compressible byte planes.
@(private="file")
codes_plan :: proc(codes:[]u32) -> (mode,cost:int) {
    wide,significant:=0,0
    for c in codes {
        width:=int(bit_width(c))
        wide=max(wide,width)
        significant+=width
    }
    mode=wide
    bytes:=(wide*len(codes)+7)/8
    if wide==0 {return 0,0}
    grouped:=0
    for i:=0;i<len(codes);i+=PAGE_GROUP {
        _,size:=group_plan(codes[i:min(i+PAGE_GROUP,len(codes))])
        grouped+=1+size
    }
    if grouped<bytes {mode,bytes=PAGE_PATCHED,grouped}
    return mode,(bytes<<16)+significant
}

@(private="file")
group_write :: proc(headers:^[dynamic]u8,slot:^[2][dynamic]u8,codes:[]u32,mode:int) -> bool {
    control:=u8(mode)
    if mode==PAGE_PATCHED {
        control,_=group_plan(codes)
        if _,error:=append(headers,control);error!=nil {return false}
    }
    width,extra:=control&31,int(control>>5)
    bits,high:=&slot[0],&slot[1]
    at:=len(bits)
    if resize(bits,at+(int(width)*len(codes)+7)/8)!=nil {return false}
    pending,used:=u32(0),u8(0)
    mask:=u16(0)
    for code,i in codes {
        mask|=u16(code>>width!=0)<<uint(i)
        pending|=(code&(u32(1)<<width-1))<<used
        used+=width
        for used>=8 {
            bits[at]=u8(pending)
            pending>>=8
            used-=8
            at+=1
        }
    }
    if used>0 {bits[at]=u8(pending)}
    if extra>0 {
        if _,error:=append(high,u8(mask),u8(mask>>8));error!=nil {return false}
        for mask!=0 {
            i:=intrinsics.count_trailing_zeros(mask)
            code:=codes[i]>>width
            if _,error:=append(high,u8(code));error!=nil {return false}
            if extra==2 {if _,error:=append(high,u8(code>>8));error!=nil {return false}}
            mask&=mask-1
        }
    }
    return true
}

@(private="file")
groups_expand :: proc "contextless" (c:[^]u8,headers,low,high:^Page_Part,n:int,out:[^]u16,mode:int) -> bool #no_bounds_check {
    // Read the word ending at each code's last byte, even for the last group.
    // The page directory supplies the three bytes before the first plane.
    if low.at<3 {return false}
    group:=PAGE_GROUP if mode==PAGE_PATCHED else n
    for start:=0;start<n;start+=group {
        count:=min(group,n-start)
        control:=u8(mode)
        if mode==PAGE_PATCHED {
            if headers.at>=headers.end {return false}
            control=c[headers.at]
            headers.at+=1
        }
        width,extra:=control&31,int(control>>5)
        if width>16 || extra>2 || extra!=0 && width>=16 {return false}
        bytes:=(int(width)*count+7)/8
        if bytes>low.end-low.at {return false}
        at:=low.at
        low.at+=bytes
        if width==0 {
            for i in 0..<count {out[start+i]=0}
        } else {
            mask:=u32(1)<<width-1
            for i in 0..<count {
                end:=(i+1)*int(width)
                word:=intrinsics.unaligned_load((^u32)(&c[at+((end+7)>>3)-4]))
                out[start+i]=u16((word>>(32-uint(width)-uint(-end&7)))&mask)
            }
        }
        if extra==0 {continue}
        if high.end-high.at<2 {return false}
        patches:=u16_at(c,high.at)
        high.at+=2
        if patches==0 || patches>>uint(count)!=0 {return false}
        for patches!=0 {
            if extra>high.end-high.at {return false}
            code:=u32(c[high.at])|(u32(c[high.at+1])<<8 if extra==2 else 0)
            if code==0 || code<<width>0xffff {return false}
            high.at+=extra
            out[start+int(intrinsics.count_trailing_zeros(patches))]|=u16(code<<width)
            patches&=patches-1
        }
    }
    return true
}


@(private="file")
codes_write :: proc(headers:^[dynamic]u8,slot:^[2][dynamic]u8,codes:[]u32,width:int) -> bool {
    if width%8!=0 {
        for i:=0;i<len(codes);i+=PAGE_GROUP {
            group_write(headers,slot,codes[i:min(i+PAGE_GROUP,len(codes))],width) or_return
        }
        return true
    }
    for plane in 0..<width/8 {
        at:=len(slot[plane])
        if resize(&slot[plane],at+len(codes))!=nil {return false}
        for c,i in codes {slot[plane][at+i]=u8(c>>uint(8*plane))}
    }
    return true
}

@(private="file")
field_cost :: proc(coder:^Page_Coder,values:[]u32,bits:u8) -> (int,bool) {
    _,_,_,cost,ok:=field_codes(coder,values,bits)
    return cost,ok
}

@(private="file")
field_write :: proc(coder:^Page_Coder,slot:^[2][dynamic]u8,values:[]u32,bits:u8) -> bool {
    header,codes,width,_:=field_codes(coder,values,bits) or_return
    if _,error:=append(&coder.headers,u8(header.x|u32(width)<<1),u8(header.y));error!=nil {return false}
    if bits>8 {
        if _,error:=append(&coder.headers,u8(header.y>>8));error!=nil {return false}
    }
    return codes_write(&coder.headers,slot,codes,width)
}

// The header (mode, base) and the codes of values in the fewest bits:
// offsets from the start of the shortest arc of the field's circle that
// holds them, or zigzagged steps from the value before.
@(private="file")
field_codes :: proc(coder:^Page_Coder,values:[]u32,bits:u8) -> (header:[2]u32,codes:[]u32,mode,cost:int,ok:bool) {
    n:=len(values)
    if n==0 {return {},nil,0,0,true}
    lo,hi:=values[0],values[0]
    for v in values[1:] {lo,hi=min(lo,v),max(hi,v)}
    if lo==hi {return {PAGE_DELTA,lo},nil,0,0,true}
    if resize(&coder.offsets,n)!=nil || resize(&coder.steps,n)!=nil {return}
    size:=u32(1)<<bits
    base:=lo
    // A gap inside [lo, hi] can only beat the gap around it past half a turn.
    if hi-lo>size/2 {
        if resize(&coder.sorted,n)!=nil {return}
        sorted:=coder.sorted[:]
        copy(sorted,values)
        slice.sort(sorted)
        gap:=lo+size-hi
        for i in 1..<n {
            if sorted[i]-sorted[i-1]>gap {gap,base=sorted[i]-sorted[i-1],sorted[i]}
        }
    }
    prev:=values[0]
    for v,i in values {
        coder.offsets[i]=(v-base)&(size-1)
        s:=i32((v-prev)<<(32-u32(bits)))>>(32-u32(bits))
        coder.steps[i]=u32((s<<1)~(s>>31))&(size-1)
        prev=v
    }
    step_mode,step_cost:=codes_plan(coder.steps[:])
    offset_mode,offset_cost:=codes_plan(coder.offsets[:])
    if step_cost<=offset_cost {return {PAGE_DELTA,values[0]},coder.steps[:],step_mode,step_cost,true}
    return {0,base},coder.offsets[:],offset_mode,offset_cost,true
}

@(private="file")
bit_width :: proc "contextless" (v:u32) -> u32 {return 32-intrinsics.count_leading_zeros(v)}

// The block of a page of g, gathered in block, appended to blocks as a stream of profile and
// codecs: over its coding or over its words, whichever is smaller. coded is scratch of
// MESH_PAGE_SCRATCH_BYTES. Sets where page finds it.
@(private)
page_pack :: proc(coder:^Page_Coder,encoder:^Stream_Encoder,g:Mesh_Geometry,page:^Mesh_Page,block:[]u32,coded:[]u8,profile:data.Profile,codecs:Codecs,blocks:^[dynamic]u8) -> Error {
    words:=mem.slice_to_bytes(block[:page.words])
    size,ok:=page_code(coder,g,page^,block,coded)
    at:=len(blocks)
    bound:=pack_bound(len(words))+(pack_bound(size) if ok else 0)
    // An arena keeps every old prefix. Growing by one page would retain quadratic space.
    need:=at+bound
    if need>int(max(u32)) {return .Out_Of_Memory}
    if need>cap(blocks) && reserve(blocks,min(int(max(u32)),max(need,2*cap(blocks))))!=nil {
        return .Out_Of_Memory
    }
    if resize(blocks,need)!=nil {return .Out_Of_Memory}
    packed:=pack(encoder,profile,codecs,words,blocks[at:]) or_return
    page.data_offset,page.data_bytes,page.coded_bytes=u32(at),u32(packed),0
    if ok {
        tried:=at+packed
        smaller:=pack(encoder,profile,codecs,coded[:size],blocks[tried:]) or_return
        // Without a compressor to ask, the coding is what compresses smaller where the bytes rest.
        if smaller<packed || codecs==.None {
            copy(blocks[at:],blocks[tried:][:smaller])
            page.data_bytes,page.coded_bytes=u32(smaller),u32(size)
        }
    }
    base.truncate(blocks,at+int(page.data_bytes))
    return .None
}

// The pages of g with the block of each, a stream of profile and codecs, one after the other in
// blocks.
@(private)
pages_compress :: proc(g:Mesh_Geometry,profile:data.Profile,codecs:Codecs,allocator:=context.allocator) -> (pages:[]Mesh_Page,blocks:[dynamic]u8,error:Error) {
    allocation:mem.Allocator_Error
    pages,allocation=make([]Mesh_Page,len(g.pages),allocator)
    if allocation!=nil {return nil,nil,.Out_Of_Memory}
    blocks=make([dynamic]u8,allocator)
    block:=make([]u32,MESH_PAGE_WORDS,context.temp_allocator)
    coded:=make([]u8,MESH_PAGE_SCRATCH_BYTES,context.temp_allocator)
    if block==nil || coded==nil {delete(pages,allocator);return nil,nil,.Out_Of_Memory}
    coder:=page_coder_make(context.temp_allocator)
    defer page_coder_destroy(&coder)
    encoder:Stream_Encoder
    if error=stream_encoder_init(&encoder,context.temp_allocator);error!=.None {
        delete(pages,allocator);delete(blocks)
        return nil,nil,error
    }
    defer stream_encoder_destroy(&encoder)
    copy(pages,g.pages)
    for &page in pages {
        mesh_page_gather(g,page,block)
        if error=page_pack(&coder,&encoder,g,&page,block,coded,profile,codecs,&blocks);error!=.None {
            delete(pages,allocator);delete(blocks)
            return nil,nil,error
        }
    }
    return
}
