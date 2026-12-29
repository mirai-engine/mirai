package asset

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:mem"
import "core:testing"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

// One page of clusters of the given vertex counts, with words drawn from
// random of the bits given (32: any words) in every stream flags names.
@(private="file")
code_geometry :: proc(flags:Mesh_Flags,counts:[]u32,bits:uint,r:^rand.Generator) -> (g:Mesh_Geometry) {
    word :: proc(bits:uint,r:^rand.Generator) -> u32 {return rand.uint32(r^)&u32(u64(1)<<bits-1)}
    g.flags=flags
    clusters:=make([]Cluster,len(counts),context.temp_allocator)
    page:=Mesh_Page{cluster_count=u32(len(counts))}
    for n,at in counts {
        triangles:=u32(rand.uint32(r^)%(CLUSTER_TRIANGLES+1))
        clusters[at]={vertex_first=page.vertex_count,triangle_first=page.triangle_words,counts=(n-1)|triangles<<8}
        page.vertex_count+=n
        page.triangle_words+=cluster_triangle_words(clusters[at])
    }
    page.words=mesh_page_layout(flags,page.vertex_count,page.triangle_words).words
    count:=int(page.vertex_count)
    g.clusters=clusters
    g.vertices=make([]Cluster_Vertex,count,context.temp_allocator)
    for &v in g.vertices {v={word(bits,r),word(bits,r),u16(word(min(bits,16),r)),word(bits,r)}}
    if .Has_Uv1 in flags {g.uv1s=make([]u32,count,context.temp_allocator);for &v in g.uv1s {v=word(bits,r)}}
    if .Has_Colors in flags {g.colors=make([]u32,count,context.temp_allocator);for &v in g.colors {v=word(bits,r)}}
    if .Has_Surface in flags {
        g.surfaces=make([]Surface_Vertex,count,context.temp_allocator)
        for &v in g.surfaces {v={word(bits,r),word(bits,r)}}
    }
    if .Has_Islands in flags {
        g.islands=make([]Island_Vertex,count,context.temp_allocator)
        for &v in g.islands {v={word(bits,r),word(bits,r)}}
    }
    g.triangles=make([]u32,page.triangle_words,context.temp_allocator)
    for &v in g.triangles {v=word(bits,r)}
    g.pages=make([]Mesh_Page,1,context.temp_allocator)
    g.pages[0]=page
    return
}

@(test)
page_coding_gives_back_any_words_bit_for_bit :: proc(t:^testing.T) {
    state:=rand.create(7)
    r:=rand.default_random_generator(&state)
    Case :: struct {flags:Mesh_Flags,counts:[]u32,bits:uint,untiled:bool}
    cases:=[]Case{
        {{},{256,1,40,256,3},32,false},
        {{.Has_Uv1,.Has_Colors},{12,7,256,31,1,90},5,false},
        {{.Has_Surface,.Has_Colors},{64,64,64},0,false},
        {{.Has_Colors},{100,64,3},9,false},
        {{.Has_Uv1,.Has_Colors,.Has_Surface},{256,256,256,256,256},13,true},
        {{.Has_Uv1},{1,1,1,1},32,true},
        {{.Has_Islands,.Has_Colors},{3,255,17},32,false}, // an odd number of vertices: a half word past them
        {{},{1},11,false},
    }
    block:=make([]u32,MESH_PAGE_WORDS,context.temp_allocator)
    want:=make([]u32,MESH_PAGE_WORDS,context.temp_allocator)
    decoder:Decoder
    testing.expect_value(t,decoder_init(&decoder),Error.None)
    defer decoder_destroy(&decoder)
    encoder:Stream_Encoder
    stream_encoder_init(&encoder,context.temp_allocator)
    coder:=page_coder_make(context.temp_allocator)
    scratch:=make([]u8,MESH_PAGE_SCRATCH_BYTES,context.temp_allocator)
    coded:=make([]u8,MESH_PAGE_SCRATCH_BYTES,context.temp_allocator)
    packed:=make([]u8,pack_bound(MESH_PAGE_SCRATCH_BYTES),context.temp_allocator)
    same :: proc(a,b:[]u32) -> bool {return mem.compare(mem.slice_to_bytes(a),mem.slice_to_bytes(b))==0}
    for c,at in cases {
        g:=code_geometry(c.flags,c.counts,c.bits,&r)
        if c.untiled {g.clusters[len(g.clusters)-1].vertex_first=0}
        mesh_page_gather(g,g.pages[0],want)
        words:=int(g.pages[0].words)
        pages,data,error:=pages_compress(g,.Fast,.Compressed,context.temp_allocator)
        if !testing.expectf(t,error==.None,"case %d packs",at) {continue}
        error=mesh_page_decode(g.flags,pages[0],data[:],scratch,block,&decoder.stream)
        testing.expect_value(t,error,Error.None)
        testing.expectf(t,same(block[:words],want[:words]),"case %d decodes to its words",at)
        raw,_:=pack(&encoder,.Fast,.Compressed,mem.slice_to_bytes(want[:words]),packed)
        testing.expectf(t,int(pages[0].data_bytes)<=raw,"case %d takes %d bytes, no more than its words in LZ, %d",at,pages[0].data_bytes,raw)
        size,ok:=page_code(&coder,g,g.pages[0],want,coded)
        testing.expectf(t,ok && page_decode_coded(g,g.pages[0],coded[:size],packed,scratch,block,&encoder,&decoder.stream) && same(block[:words],want[:words]),"case %d codes back bit for bit",at)
    }
}

// The editor builds a section's far mesh and saves it in one job arena.
// Every replaced allocation stays live until the job ends.
@(test)
packing_many_pages_keeps_linear_space_in_a_job_arena :: proc(t:^testing.T) {
    state:=rand.create(7)
    r:=rand.default_random_generator(&state)
    g:=code_geometry({.Has_Colors,.Has_Surface},{256,256,256,256},32,&r)
    page:=g.pages[0]
    g.pages=make([]Mesh_Page,48,context.temp_allocator)
    for &p in g.pages {p=page}
    for codecs in ([2]Codecs{.None,.Compressed}) {
        counted:=base.Counted{backing=context.allocator}
        backing:=base.counted_allocator(&counted)
        arena:mem.Dynamic_Arena
        mem.dynamic_arena_init(&arena,backing,backing)
        defer mem.dynamic_arena_destroy(&arena)
        pages,data,error:=pages_compress(g,.Fast,codecs,mem.dynamic_arena_allocator(&arena))
        if !testing.expect_value(t,error,Error.None) {continue}
        held:=int(base.counted_bytes(&counted))
        testing.expectf(t,held<=4*len(data)+2*MESH_PAGE_SCRATCH_BYTES,
            "%v: %d pages of %d bytes held %d bytes",codecs,len(pages),len(data),held)
        size:=int(pages[0].data_bytes)
        for p,i in pages {
            testing.expect(t,int(p.data_offset)==i*size && int(p.data_bytes)==size &&
                string(data[i*size:][:size])==string(data[:size]))
        }
    }
}

// The coding of a page through LZ and mesh_page_decode.
@(private="file")
page_decode_coded :: proc(g:Mesh_Geometry,page:Mesh_Page,coded,packed,scratch:[]u8,out:[]u32,encoder:^Stream_Encoder,decoder:^Stream_Decoder) -> bool {
    page:=page
    bytes,_:=pack(encoder,.Fast,.Compressed,coded,packed)
    page.data_offset,page.data_bytes,page.coded_bytes=0,u32(bytes),u32(len(coded))
    return mesh_page_decode(g.flags,page,packed[:bytes],scratch,out,decoder)==.None
}

@(test)
hostile_page_codings_are_refused_or_decode_within_the_block :: proc(t:^testing.T) {
    state:=rand.create(11)
    r:=rand.default_random_generator(&state)
    g:=code_geometry({.Has_Uv1,.Has_Colors},{200,90,256},6,&r)
    page:=g.pages[0]
    coder:=page_coder_make(context.temp_allocator)
    coded:=make([]u8,MESH_PAGE_SCRATCH_BYTES,context.temp_allocator)
    block:=make([]u32,MESH_PAGE_WORDS,context.temp_allocator)
    mesh_page_gather(g,page,block)
    size,ok:=page_code(&coder,g,page,block,coded)
    if !testing.expect(t,ok) {return}
    decoder:Decoder
    testing.expect_value(t,decoder_init(&decoder),Error.None)
    defer decoder_destroy(&decoder)
    encoder:Stream_Encoder
    stream_encoder_init(&encoder,context.temp_allocator)
    packed:=make([]u8,pack_bound(len(coded)),context.temp_allocator)
    scratch:=make([]u8,MESH_PAGE_SCRATCH_BYTES,context.temp_allocator)
    out:=make([]u32,MESH_PAGE_WORDS,context.temp_allocator)
    decode:=page_decode_coded
    testing.expect(t,decode(g,page,coded[:size],packed,scratch,out,&encoder,&decoder.stream),"the coding as made decodes")
    for cut in 0..<size {
        if decode(g,page,coded[:cut],packed,scratch,out,&encoder,&decoder.stream) {testing.expectf(t,false,"a coding cut at %d of %d is refused",cut,size);break}
    }
    mutated:=make([]u8,size,context.temp_allocator)
    refused:=0
    for trial in 0..<4000 {
        copy(mutated,coded[:size])
        for _ in 0..=trial%4 {
            at:=int(rand.uint32(r))%min(size,64) if trial%2==0 else int(rand.uint32(r))%size
            mutated[at]=u8(rand.uint32(r))
        }
        if !decode(g,page,mutated,packed,scratch,out,&encoder,&decoder.stream) {refused+=1}
    }
    testing.expect(t,refused>0,"damaged headers are refused")
    testing.expect(t,!decode(g,page,coded[:size],packed,scratch[:64],out,&encoder,&decoder.stream),"a scratch too small is refused")
    testing.expect(t,!decode(g,page,coded[:size],packed,scratch,out[:page.words-1],&encoder,&decoder.stream),"an output too small is refused")
}


// What mesh_build codes of each vertex, through a file, compressed: its
// place and uv on their grids exact, its normal within 0.08 degrees of the
// one it had, its tangent within 0.44 (half a step of its angle, across the
// normal it decodes to) and the sign of its bitangent kept.
@(test)
a_mesh_gives_back_its_normals_and_tangents_within_their_steps :: proc(t:^testing.T) {
    NORMAL_DEGREES :: 0.085
    TANGENT_DEGREES :: 0.44
    types:Types;types_init(&types);defer types_destroy(&types)
    types.codecs=.Compressed
    Case :: struct {normal,tangent:[3]f32,sign:f32}
    cases:=[]Case{
        {{0,1,0},{1,0,0},1},
        {{0,-1,0},{1,0,0},-1},
        {{0,0,1},{0,1,0},1},
        {{1,1,1},{1,-1,0},1},
        {{-0.2,0.4,-1},{1,0.5,0},-1},  // the folded half
        {{0.7,-0.1,0.002},{0,0,1},1},  // at the fold
        {{0.01,0.99,0.1},{0,-0.1,0.99},-1},
    }
    vertices:=make([dynamic]Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    for c,at in cases {
        n:=linalg.normalize(c.normal)
        tangent:=linalg.normalize(c.tangent-n*linalg.dot(c.tangent,n))
        for corner in 0..<3 {
            p:=[3]f32{f32(at),f32(corner&1),f32(corner>>1)}
            append(&indices,u32(len(vertices)))
            append(&vertices,Vertex{position=p,normal=mm.normal_pack(n),uv={f32(at)*0.25,f32(corner)*0.5},color=0xffffffff,tangent=mm.tangent_pack(tangent,c.sign)})
        }
    }
    g:Mesh_Geometry
    origins:=make([dynamic]u32,context.temp_allocator)
    if !testing.expect(t,mesh_build({vertices=vertices[:]},indices[:],&g,context.temp_allocator,&origins)) {return}
    path:=fmt.tprintf("%s/frames.mesh",base.test_folder(t,"asset"))
    if !testing.expect_value(t,mesh_save(path,&types,{id={0x14,0x16},geometry=g}),Error.None) {return}
    a:Asset
    if !testing.expect_value(t,asset_load(&a,path),Error.None) {return}
    defer asset_close(&a)
    view,error:=mesh_view(&a,&types)
    if !testing.expect_value(t,error,Error.None) {return}
    degrees :: proc(a,b:[3]f32) -> f32 {return math.to_degrees(math.acos(clamp(linalg.dot(a,b),-1,1)))}
    seen:=0
    for c in view.clusters {
        for local in 0..<cluster_vertex_count(c) {
            got:=cluster_vertex(view.geometry,c,local)
            want:=vertices[origins[c.vertex_first+local]]
            testing.expect(t,got.position==want.position && got.uv==want.uv,"places and uvs on their grids come back exact")
            normal,wanted:=mm.normal_unpack(got.normal),mm.normal_unpack(want.normal)
            tangent,sign:=mm.tangent_unpack(got.tangent)
            along,wanted_sign:=mm.tangent_unpack(want.tangent)
            across:=linalg.normalize(along-normal*linalg.dot(along,normal))
            testing.expectf(t,degrees(normal,wanted)<=NORMAL_DEGREES,"a normal within %v degrees: %v",NORMAL_DEGREES,degrees(normal,wanted))
            testing.expectf(t,degrees(tangent,across)<=TANGENT_DEGREES,"a tangent within %v degrees: %v",TANGENT_DEGREES,degrees(tangent,across))
            testing.expect(t,sign==wanted_sign,"the sign of the bitangent is kept")
            seen+=1
        }
    }
    testing.expect_value(t,seen,len(vertices))
}

@(test)
page_groups_patch_single_outliers_and_preserve_triangle_order :: proc(t:^testing.T) {
    vertices:[31]Cluster_Vertex
    for &vertex,i in vertices {vertex.xy=u32(i)}
    vertices[18].xy|=0x4000<<16
    triangles:=[24]u8{0,1,2, 2,1,3, 4,1,2, 3,5,1, 3,6,7, 7,6,8, 8,6,3, 8,8,6}
    words:[6]u32
    copy(mem.slice_to_bytes(words[:]),triangles[:])
    cluster:=Cluster{counts=30|8<<8}
    page:=Mesh_Page{cluster_count=1,vertex_count=31,triangle_words=6}
    page.words=mesh_page_layout({},31,6).words
    g:=Mesh_Geometry{clusters={cluster},vertices=vertices[:],triangles=words[:]}
    src,dst:[256]u32
    if !testing.expect(t,mesh_page_gather(g,page,src[:])) {return}
    coder:=page_coder_make()
    defer page_coder_destroy(&coder)
    coded,packed,scratch:[2048]u8
    size,ok:=page_code(&coder,g,page,src[:],coded[:])
    if !testing.expect(t,ok && len(coder.headers)>17 && len(coder.triangles)+8<len(triangles)) {return}
    // Y has no low bits and just one high exception in the partial group.
    if !testing.expect(t,len(coder.slots[2][0])==0 && len(coder.slots[2][1])==4) {return}
    testing.expect_value(t,coder.slots[2][1][0],u8(1<<2))
    encoder:Stream_Encoder
    decoder:Stream_Decoder
    if !testing.expect_value(t,stream_encoder_init(&encoder),Error.None) {return}
    defer stream_encoder_destroy(&encoder)
    if !testing.expect_value(t,stream_decoder_init(&decoder),Error.None) {return}
    defer stream_decoder_destroy(&decoder)
    decode:=page_decode_coded
    testing.expect(t,decode(g,page,coded[:size],packed[:],scratch[:],dst[:],&encoder,&decoder))
    testing.expect(t,mem.compare(mem.slice_to_bytes(src[:]),mem.slice_to_bytes(dst[:]))==0)
    headers:=2+4+4+9*8
    controls:=headers+len(coder.headers)-8
    patches:=controls+8
    for slot in coder.slots[:2] {patches+=len(slot[0])+len(slot[1])}
    for change in ([]struct{at:int,value:u8}{
        {headers+8,255}, // too many bytes of exception
        {patches,0},     // empty exception mask
        {patches+1,128}, // exception past vertex 30
        {controls,0},    // no edge before the first triangle
        {controls,128},  // no recent vertex either
        {controls+1,48}, // invalid rotation
        {controls+1,192}, // reserved control
    }) {
        save:=coded[change.at]
        coded[change.at]=change.value
        testing.expectf(t,!decode(g,page,coded[:size],packed[:],scratch[:],dst[:],&encoder,&decoder),
            "bad control %d at %d",change.value,change.at)
        coded[change.at]=save
    }
}
