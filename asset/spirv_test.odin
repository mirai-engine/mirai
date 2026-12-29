package asset

import "core:mem"
import "core:testing"
import "mirai:std/compressor/data"
import "mirai:std/jobs"

@(private="file")
spirv_fixture :: proc() -> (raw:[]u8,sizes:[3]int) {
    words:=make([dynamic]u32,context.temp_allocator)
    for stage in ([2]int{0,2}) {
        start:=len(words)
        append(&words,0x07230203,0x10500,0,65536,0)
        for i in u32(0)..<64 {
            id:=65530-i if stage==0 else 2+i
            append(&words,2<<16|248,id)
            append(&words,5<<16|65,17,id+1,id,7)
            append(&words,4<<16|61,23,id+2,id+1)
            append(&words,4<<16|(256+61),23,id+2,id+1)
            append(&words,4<<16|43,17,id+3,0xdeadbeef)
            append(&words,5<<16|72,19,i,35,i*4)
            append(&words,8<<16|79,10,id+4,id+2,id+2,2,0,1)
            append(&words,7<<16|79,10,id+5,id+2,id+2,5,max(u32))
            append(&words,3<<16|0xfff0,max(u32),0x07230203)
            append(&words,4<<16|61,17,70000,id)
            append(&words,1<<16|253)
        }
        sizes[stage]=4*(len(words)-start)
    }
    return mem.slice_to_bytes(words[:]),sizes
}

@(test)
spirv_stream_preserves_modules_unknown_instructions_and_swizzles :: proc(t:^testing.T) {
    raw,sizes:=spirv_fixture()
    scratch:=make([]u8,len(raw),context.temp_allocator)
    packed:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
    rebuilt:=make([]u8,len(raw),context.temp_allocator)
    e:Stream_Encoder
    d:Stream_Decoder
    if !testing.expect_value(t,stream_encoder_init(&e),Error.None) {return}
    defer stream_encoder_destroy(&e)
    if !testing.expect_value(t,stream_decoder_init(&d),Error.None) {return}
    defer stream_decoder_destroy(&d)
    for profile in data.Profile {
        n,error:=pack_stages(&e,profile,raw,sizes[:],packed,scratch)
        if !testing.expect_value(t,error,Error.None) {return}
        testing.expect_value(t,data.Format(u32_read(&packed[1])),SPIRV_FORMAT)
        testing.expect_value(t,unpack(&d,packed[:n],rebuilt),Error.Corrupt)
        testing.expect_value(t,unpack_stages(&d,packed[:n],rebuilt),Error.None)
        testing.expect(t,string(raw)==string(rebuilt))
        testing.expect_value(t,unpack_stages(&d,packed[:n-1],rebuilt),Error.Corrupt)
        testing.expect_value(t,unpack_stages(&d,packed[:n],rebuilt[4:]),Error.Corrupt)
        u32_write(&packed[5],max(u32))
        testing.expect_value(t,unpack_stages(&d,packed[:n],rebuilt),Error.Corrupt)
    }
    // Non-SPIR-V, invalid lengths and unrecognized stage layouts retain their source.
    for offset in ([]int{0,22,sizes[0]+22,-1}) {
        description:=sizes
        if offset>=0 {raw[offset]=0} else {description[2]-=4}
        n,error:=pack_stages(&e,.Fast,raw,description[:],packed,scratch)
        if !testing.expect_value(t,error,Error.None) {return}
        testing.expect_value(t,data.Format(u32_read(&packed[1])),data.format(.Fast))
        testing.expect_value(t,unpack_stages(&d,packed[:n],rebuilt),Error.None)
        testing.expect(t,string(raw)==string(rebuilt))
        if offset>=0 {raw[offset]=3 if offset==0 else 2}
    }
}

@(test)
spirv_columns_check_every_extent_before_rebuilding_unaligned_words :: proc(t:^testing.T) {
    raw,sizes:=spirv_fixture()
    scratch:=make([]u8,len(raw)+1,context.temp_allocator)[1:]
    n,ok:=spirv_group(raw,sizes[:],scratch)
    if !testing.expect(t,ok) {return}
    out:=make([]u8,len(raw)+2,context.temp_allocator)
    out[0],out[len(out)-1]=0xf7,0x45
    dst:=out[1:len(out)-1]
    testing.expect(t,spirv_columns(scratch[:n],dst,false) && string(dst)==string(raw))
    for cut in 0..<n {
        if spirv_columns(scratch[:cut],dst,false) {
            testing.expectf(t,false,"truncated at %d",cut)
            break
        }
    }
    state:=u64(145)
    for i in 0..<4096 {
        at:=int(test_random(&state)%u64(n))
        save:=scratch[at]
        scratch[at]=u8(test_random(&state))
        _=spirv_columns(scratch[:n],dst,false)
        scratch[at]=save
        if !testing.expect(t,out[0]==0xf7 && out[len(out)-1]==0x45) {break}
    }
}

@(test)
spirv_stream_refuses_bad_envelopes_before_allocating_and_recovers_from_oom :: proc(t:^testing.T) {
    raw,sizes:=spirv_fixture()
    scratch:=make([]u8,len(raw),context.temp_allocator)
    packed:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
    e:Stream_Encoder
    d:Stream_Decoder
    if !testing.expect_value(t,stream_encoder_init(&e),Error.None) {return}
    defer stream_encoder_destroy(&e)
    failure:=Allocation_Failure{owner=context.allocator,remaining=1}
    if !testing.expect_value(t,stream_decoder_init(&d,{failure_allocator,&failure}),Error.None) {return}
    defer stream_decoder_destroy(&d)
    _,missing:=pack_stages(nil,.Fast,raw,sizes[:],packed,scratch)
    testing.expect_value(t,missing,Error.Invalid)
    _,short:=pack_stages(&e,.Fast,raw,sizes[:],packed[:len(packed)-1],scratch)
    testing.expect_value(t,short,Error.Invalid)
    n,err:=pack_stages(&e,.Fast,raw,sizes[:],packed,scratch)
    if !testing.expect_value(t,err,Error.None) {return}
    testing.expect_value(t,unpack_stages(nil,packed[:n],scratch),Error.Invalid)
    packed[0]-=1
    testing.expect_value(t,unpack_stages(&d,packed[:n],scratch),Error.Version)
    packed[0]=STREAM_VERSION
    testing.expect_value(t,unpack_stages(&d,packed[:n],scratch),Error.Out_Of_Memory)
    saved:=u32_read(&packed[5])
    u32_write(&packed[5],u32(len(raw)))
    testing.expect_value(t,unpack_stages(&d,packed[:n],scratch),Error.Corrupt)
    u32_write(&packed[5],saved)
    for cut in 0..<2*STREAM_HEAD {
        testing.expect(t,unpack_stages(&d,packed[:cut],scratch)!=.None)
    }
    inner:=u32_read(&packed[STREAM_HEAD+1])
    u32_write(&packed[STREAM_HEAD+1],u32(SPIRV_FORMAT))
    testing.expect(t,unpack_stages(&d,packed[:n],scratch)!=.None)
    u32_write(&packed[STREAM_HEAD+1],inner)
    failure.remaining=1
    testing.expect_value(t,unpack_stages(&d,packed[:n],scratch),Error.None)
    testing.expect(t,string(scratch)==string(raw))
    m,plain:=pack_stages(&e,.Fast,raw,sizes[:],packed,nil)
    testing.expect_value(t,plain,Error.None)
    testing.expect_value(t,data.Format(u32_read(&packed[1])),data.format(.Fast))
    testing.expect_value(t,unpack_stages(&d,packed[:m],scratch),Error.None)
    testing.expect(t,string(scratch)==string(raw))
}

@(test)
spirv_parallel_writes_match_serial_across_whole_load_pieces :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    module,parts:=spirv_fixture()
    sizes:[64*3]int
    raw:=make([]u8,64*len(module),context.temp_allocator)
    for i in 0..<64 {
        copy(sizes[3*i:],parts[:])
        copy(raw[i*len(module):],module)
    }
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=2})) {return}
    defer jobs.system_destroy(&js)
    e:Stream_Encoder
    d:Stream_Decoder
    if !testing.expect_value(t,stream_encoder_init(&e),Error.None) {return}
    defer stream_encoder_destroy(&e)
    if !testing.expect_value(t,stream_decoder_init(&d),Error.None) {return}
    defer stream_decoder_destroy(&d)
    scratch:=make([]u8,len(raw),context.temp_allocator)
    alone:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
    together:=make([]u8,len(alone),context.temp_allocator)
    a,serial:=pack_stages(&e,.Fast,raw,sizes[:],alone,scratch)
    if !testing.expect_value(t,serial,Error.None) {return}
    b,parallel:=pack_stages(&e,.Fast,raw,sizes[:],together,scratch,{&js,jobs.OWNER,nil})
    if !testing.expect_value(t,parallel,Error.None) {return}
    testing.expect(t,string(alone[:a])==string(together[:b]))
    testing.expect_value(t,data.Format(u32_read(&alone[1])),SPIRV_FORMAT)
    columns:=int(u32_read(&alone[5]))
    count:=int(u32_read(&alone[STREAM_HEAD+5]))
    testing.expect(t,count>PACK_GRAIN && count==(columns+(256<<10)-1)/(256<<10))
    testing.expect_value(t,len(e.pieces.encoders),jobs.worker_count(&js))
    testing.expect_value(t,unpack_stages(&d,together[:b],scratch),Error.None)
    testing.expect(t,string(scratch)==string(raw))
    u32_write(&together[STREAM_HEAD+5],u32(stream_pieces(columns)))
    testing.expect_value(t,unpack_stages(&d,together[:b],scratch),Error.Corrupt)
}
