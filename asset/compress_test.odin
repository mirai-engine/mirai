package asset

import "core:mem"
import "core:os"
import "core:testing"
import "mirai:std/compressor/data"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"

@(test)
streaming_caps_the_cook_profile_at_balanced :: proc(t:^testing.T) {
    expected:=[data.Profile]data.Profile{.Fast=.Fast,.Balanced=.Balanced,.Ultra=.Balanced}
    for profile in data.Profile {
        testing.expect_value(t,profile_streamed(profile),expected[profile])
    }
}

@(test)
stream_bounds_include_exact_slots_and_the_short_last_piece :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    testing.expect_value(t,PACK_PIECE,128<<10)
    for n in ([?]int{-1,PACK_MAX,max(int)}) {testing.expect_value(t,pack_bound(n),0)}
    raw:=make([]u8,3*PACK_PIECE+1,context.temp_allocator)
    state:=u64(13)
    for &b in raw {b=u8(test_random(&state)>>32)}
    dst:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
    out:=make([]u8,len(raw),context.temp_allocator)
    e:Stream_Encoder
    d:Stream_Decoder
    testing.expect_value(t,stream_encoder_init(&e),Error.None)
    defer stream_encoder_destroy(&e)
    testing.expect_value(t,stream_decoder_init(&d),Error.None)
    defer stream_decoder_destroy(&d)
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=2})) {return}
    defer jobs.system_destroy(&js)
    worker:=jobs.Worker_Ref{&js,jobs.OWNER,nil}
    for n in ([?]int{0,1,65535,65536,65537,PACK_PIECE-1,PACK_PIECE,PACK_PIECE+1,
                     2*PACK_PIECE+1,3*PACK_PIECE-1,3*PACK_PIECE,len(raw)}) {
        bound:=STREAM_HEAD+4*stream_pieces(n)
        for i in 0..<stream_pieces(n) {bound+=data.bound(len(piece_of(raw[:n],i)))}
        testing.expect_value(t,pack_bound(n),bound)
        _,short:=pack(&e,.Fast,.Compressed,raw[:n],dst[:bound-1],worker)
        testing.expect_value(t,short,Error.Invalid)
        size,error:=pack(&e,.Fast,.Compressed,raw[:n],dst[:bound],worker)
        if !testing.expect_value(t,error,Error.None) {continue}
        testing.expect_value(t,unpack(&d,dst[:size],out[:n]),Error.None)
        testing.expect(t,string(raw[:n])==string(out[:n]))
    }
    for worker_index in ([2]int{-1,jobs.worker_count(&js)}) {
        worker.worker=worker_index
        _,error:=pack(&e,.Fast,.Compressed,raw,dst,worker)
        testing.expect_value(t,error,Error.Invalid)
    }
}

// Every profile a write may compress with, as every codecs allow, makes a stream of the format
// they say that decodes to what was written; with None, the bytes as they are.
@(test)
a_stream_is_of_the_format_its_write_says_and_decodes_to_what_was_written :: proc(t:^testing.T) {
    raw:=make([]u8,3*PACK_PIECE+3000,context.temp_allocator)
    state:=u64(3)
    for &b,i in raw {b=u8(i/9) if i%5!=0 else u8(test_random(&state))}
    encoder:Stream_Encoder
    testing.expect_value(t,stream_encoder_init(&encoder),Error.None)
    defer stream_encoder_destroy(&encoder)
    decoder:Stream_Decoder
    testing.expect_value(t,stream_decoder_init(&decoder),Error.None)
    defer stream_decoder_destroy(&decoder)
    for codecs in Codecs {
        for profile in data.Profile {
            packed:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
            size,error:=pack(&encoder,profile,codecs,raw,packed)
            if !testing.expectf(t,error==.None,"%v %v: %v",codecs,profile,error) {continue}
            testing.expectf(t,pack_matches(packed[:size],profile,codecs),"%v %v",codecs,profile)
            testing.expect(t,(codecs==.None)==(stream_format(profile,codecs)==STORED))
            s,read:=stream_read(packed[:size],len(raw))
            testing.expect_value(t,read,Error.None)
            testing.expect_value(t,s.count,1 if codecs==.None else 4)
            out:=make([]u8,len(raw),context.temp_allocator)
            testing.expect_value(t,unpack(&decoder,packed[:size],out),Error.None)
            testing.expectf(t,string(out)==string(raw),"%v %v decodes to what was written",codecs,profile)
        }
    }
    free_all(context.temp_allocator)
}

// A stream cut, or whose header and table of ends are changed, is refused or decodes without
// reaching outside its bytes; one of a format nothing decodes says so.
@(test)
a_stream_that_lies_about_its_pieces_is_refused :: proc(t:^testing.T) {
    raw:=make([]u8,2*PACK_PIECE+50,context.temp_allocator)
    for &b,i in raw {b=u8(i/7)}
    encoder:Stream_Encoder
    testing.expect_value(t,stream_encoder_init(&encoder),Error.None)
    defer stream_encoder_destroy(&encoder)
    packed:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
    size,error:=pack(&encoder,.Fast,.Compressed,raw,packed)
    testing.expect_value(t,error,Error.None)
    stream:=packed[:size]
    decoder:Stream_Decoder
    testing.expect_value(t,stream_decoder_init(&decoder),Error.None)
    defer stream_decoder_destroy(&decoder)
    out:=make([]u8,len(raw),context.temp_allocator)
    testing.expect_value(t,unpack(&decoder,stream,out),Error.None)
    for cut in ([?]int{0,1,4,STREAM_HEAD,STREAM_HEAD+3,size-1}) {
        testing.expectf(t,unpack(&decoder,stream[:cut],out)!=.None,"cut at %d",cut)
    }
    envelope,envelope_error:=stream_read(stream,len(raw))
    if !testing.expect_value(t,envelope_error,Error.None) || !testing.expect_value(t,envelope.count,3) {return}
    first_piece:=envelope.first+stream_end(envelope,0)
    prefix,prefix_error:=stream_read(stream[:first_piece],len(raw),size)
    if !testing.expect_value(t,prefix_error,Error.None) {return}
    testing.expect_value(t,stream_decode_pieces(&decoder,stream_run(prefix,0,1),
        stream[prefix.first:first_piece],out[:PACK_PIECE]),Error.None)
    testing.expect_value(t,stream_decode_pieces(&decoder,stream_run(prefix,0,1),
        stream[prefix.first:first_piece-1],out[:PACK_PIECE]),Error.Truncated)
    testing.expect_value(t,stream_decode_pieces(&decoder,stream_run(prefix,0,1),
        stream[prefix.first:first_piece],out[:PACK_PIECE-1]),Error.Invalid)
    _,wrong_size:=stream_read(stream[:first_piece],len(raw),size+1)
    testing.expect_value(t,wrong_size,Error.Corrupt)
    // Ends that go back are refused by a read of the table and by a decode of the pieces alone.
    backwards:=make([]u8,size,context.temp_allocator)
    copy(backwards,stream)
    u32_write(&backwards[STREAM_HEAD],u32(stream_end(envelope,1)))
    u32_write(&backwards[STREAM_HEAD+4],u32(stream_end(envelope,0)))
    _,backwards_error:=stream_read(backwards,len(raw))
    testing.expect_value(t,backwards_error,Error.Corrupt)
    run:=stream_run(envelope,1,2)
    run.ends=raw_data(backwards[STREAM_HEAD+4:])
    run.start=stream_end(envelope,1)
    testing.expect_value(t,stream_decode_pieces(&decoder,run,stream[envelope.first+run.start:],
        out[:PACK_PIECE]),Error.Corrupt)
    unknown:=make([]u8,size,context.temp_allocator)
    copy(unknown,stream)
    u32_write(&unknown[1],u32('?'))
    testing.expect_value(t,unpack(&decoder,unknown,out),Error.Codec_Missing)
    old:=make([]u8,size,context.temp_allocator)
    copy(old,stream)
    old[0]=STREAM_VERSION-1
    testing.expect(t,!pack_matches(old,.Fast,.Compressed))
    testing.expect_value(t,unpack(&decoder,old,out),Error.Version)
    state:=u64(9)
    for _ in 0..<4000 {
        mutated:=make([]u8,size,context.temp_allocator)
        copy(mutated,stream)
        for _ in 0..<3 {mutated[test_random(&state)%u64(envelope.first+16)]=u8(test_random(&state))}
        unpack(&decoder,mutated,out)
    }
    free_all(context.temp_allocator)
}

// A document of one bulk column of size bytes, compressed with profile, open in a, and the chunk
// of the column.
@(private="file")
range_asset :: proc(t:^testing.T,a:^Asset,raw:[]u8,profile:data.Profile) -> (chunk:int,ok:bool) {
    types:Types
    types_init(&types,context.temp_allocator)
    types.codecs=.Compressed
    doc:Document
    document_init(&doc,fourcc("TEST"),{1,2},context.temp_allocator)
    _,put:=document_put(&doc,&types,"values",raw,{.Bulk})
    if !testing.expect_value(t,put,Error.None) {return}
    bytes,error:=document_bytes(&doc,context.temp_allocator,profile)
    if !testing.expect_value(t,error,Error.None) {return}
    if !testing.expect_value(t,asset_open(a,bytes,context.temp_allocator),Error.None) {return}
    table,_:=asset_table(a,"values")
    chunk=table.columns[0].chunk
    return chunk,testing.expect_value(t,blob_chunk(&a.blob,chunk).compression,Compression.Stream)
}

// A range of a stream decodes only the pieces of PACK_PIECE bytes that cover it: the others may
// hold anything, and a covering piece that changes fails it.
@(test)
a_range_of_a_stream_decodes_only_its_covering_pieces :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    raw:=make([]u8,16*PACK_PIECE+777,context.temp_allocator)
    state:=u64(5)
    for &b,i in raw {b=u8(test_random(&state)) if i%7==0 else u8(i>>6)}
    a:Asset
    chunk,ok:=range_asset(t,&a,raw,.Balanced)
    if !ok {return}
    defer asset_close(&a)
    entry:=blob_chunk(&a.blob,chunk)
    stored:=blob_stored(&a.blob,entry)
    s,read:=stream_read(stored,len(raw))
    if !testing.expect_value(t,read,Error.None) || !testing.expect_value(t,s.count,17) {return}
    Case :: struct {start,end:int}
    cases:=[?]Case{
        {0,1},
        {5*PACK_PIECE+10,5*PACK_PIECE+20},
        {5*PACK_PIECE-3,5*PACK_PIECE+3},
        {7*PACK_PIECE,9*PACK_PIECE},
        {16*PACK_PIECE+1,len(raw)},
        {0,len(raw)},
    }
    for c in cases {
        got,error:=asset_stream_range(&a,chunk,c.start,c.end,1,nil)
        if testing.expectf(t,error==.None,"%v: %v",c,error) {
            testing.expectf(t,string(got)==string(raw[c.start:c.end]),"%v decodes to its bytes",c)
        }
    }
    original:=make([]u8,len(stored),context.temp_allocator)
    copy(original,stored)
    // Every piece but 5 holds nothing it was written with.
    for piece in 0..<s.count {
        if piece==5 {continue}
        for &b in stored[s.first+(stream_end(s,piece-1) if piece>0 else 0):s.first+stream_end(s,piece)] {b=0xa5}
    }
    for c in ([?]Case{{5*PACK_PIECE,5*PACK_PIECE+1},{5*PACK_PIECE+100,6*PACK_PIECE}}) {
        got,error:=asset_stream_range(&a,chunk,c.start,c.end,1,nil)
        testing.expectf(t,error==.None && string(got)==string(raw[c.start:c.end]),"%v: %v",c,error)
    }
    _,beyond:=asset_stream_range(&a,chunk,5*PACK_PIECE,6*PACK_PIECE+1,1,nil)
    testing.expect(t,beyond!=.None)
    copy(stored,original)
    for &b in stored[s.first+stream_end(s,4):s.first+stream_end(s,5)] {b=0}
    _,changed:=asset_stream_range(&a,chunk,5*PACK_PIECE+10,5*PACK_PIECE+20,1,nil)
    testing.expect_value(t,changed,Error.Corrupt)
    // Ends beyond the stored bytes, or that go back, fail the range, whatever the rest says.
    copy(stored,original)
    u32_write(&stored[STREAM_HEAD+5*4],u32(len(stored)))
    _,past:=asset_stream_range(&a,chunk,5*PACK_PIECE,5*PACK_PIECE+1,1,nil)
    testing.expect_value(t,past,Error.Corrupt)
    copy(stored,original)
    u32_write(&stored[STREAM_HEAD+4*4],u32(stream_end(s,5)+1))
    _,back:=asset_stream_range(&a,chunk,5*PACK_PIECE,5*PACK_PIECE+1,1,nil)
    testing.expect_value(t,back,Error.Corrupt)
    // Changed headers and tables never read outside the stream.
    for _ in 0..<2000 {
        copy(stored,original)
        for _ in 0..<2 {stored[test_random(&state)%u64(s.first)]=u8(test_random(&state))}
        start:=int(test_random(&state)%u64(len(raw)))
        asset_stream_range(&a,chunk,start,min(len(raw),start+1+int(test_random(&state)%u64(3*PACK_PIECE))),1,nil)
    }
}

// The pieces of a large stream compress and decode at once on the workers of a job system, to
// the bytes of one thread, and a range of many pieces decodes on them too.
@(test)
the_pieces_of_a_large_stream_compress_and_decode_on_the_job_workers :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    raw:=make([]u8,40*PACK_PIECE+12345,context.temp_allocator)
    state:=u64(11)
    for &b,i in raw {b=u8(test_random(&state)>>60) if i%3==0 else u8(i>>10)}
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=4})) {return}
    defer jobs.system_destroy(&js)
    encoder:Stream_Encoder
    testing.expect_value(t,stream_encoder_init(&encoder),Error.None)
    defer stream_encoder_destroy(&encoder)
    pool:[]data.Encoder
    for profile in data.Profile {
        alone:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
        apart:=make([]u8,pack_bound(len(raw)),context.temp_allocator)
        na,ea:=pack(&encoder,profile,.Compressed,raw,alone)
        nb,eb:=pack(&encoder,profile,.Compressed,raw,apart,{&js,jobs.OWNER,nil})
        testing.expectf(t,ea==.None && eb==.None && na==nb && string(alone[:na])==string(apart[:nb]),"%v",profile)
        testing.expect_value(t,len(encoder.pieces.encoders),jobs.worker_count(&js))
        if pool!=nil {testing.expect(t,raw_data(pool)==raw_data(encoder.pieces.encoders))}
        pool=encoder.pieces.encoders
    }
    pieces:Piece_Decoders
    testing.expect_value(t,piece_decoders_init(&pieces,&js),Error.None)
    defer piece_decoders_destroy(&pieces)
    decoder:Decoder
    testing.expect_value(t,decoder_init(&decoder),Error.None)
    defer decoder_destroy(&decoder)
    decoder.pieces,decoder.worker=&pieces,jobs.OWNER
    a:Asset
    chunk,ok:=range_asset(t,&a,raw,.Balanced)
    if !ok {return}
    defer asset_close(&a)
    a.decoder=&decoder
    whole:=make([]u8,len(raw),context.temp_allocator)
    testing.expect_value(t,blob_read(&a.blob,blob_chunk(&a.blob,chunk),whole,&decoder),Error.None)
    testing.expect(t,string(whole)==string(raw))
    got,error:=asset_stream_range(&a,chunk,3*PACK_PIECE+9,31*PACK_PIECE+5,1,nil)
    testing.expect(t,error==.None && string(got)==string(raw[3*PACK_PIECE+9:31*PACK_PIECE+5]))
    a.decoder=nil
}

// Whoever keeps an asset open pays for what it read of it and never for the scratch of a
// decoder, whether the open, the shared small columns, a large one or a range decoded it.
@(test)
an_asset_opened_without_a_decoder_allocates_no_scratch :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:Types
    types_init(&types,context.temp_allocator)
    types.codecs=.Compressed
    doc:Document
    document_init(&doc,fourcc("TEST"),{1,2},context.temp_allocator)
    values:=make([]u8,3*PACK_PIECE/4,context.temp_allocator)
    for &v,i in values {v=u8(i>>6)}
    // Field names that repeat, for a schema that compresses.
    Row :: struct {position_first,position_second,position_third,position_fourth:[3]f32}
    rows:=[2]Row{0={position_third=3},1={position_first=1}}
    _,named:=document_put(&doc,&types,"rows",rows[:])
    testing.expect_value(t,named,Error.None)
    small,large:=values[:1000],values[:2*META_COLUMN_BYTES]
    for column in ([]struct {name:string,values:[]u8,flags:Table_Flags}{
        {"small",small,{}},{"large",large,{}},{"bulk",values,{.Bulk}},
    }) {
        _,put:=document_put(&doc,&types,column.name,column.values,column.flags)
        testing.expect_value(t,put,Error.None)
    }
    bytes,error:=document_bytes(&doc,context.temp_allocator)
    if !testing.expect_value(t,error,Error.None) {return}

    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    a:Asset
    if !testing.expect_value(t,asset_open(&a,bytes,mem.tracking_allocator(&tracking)),Error.None) {return}
    defer asset_close(&a)
    schema,_:=blob_find(&a.blob,TAG_SCHM)
    testing.expect_value(t,blob_chunk(&a.blob,schema).compression,Compression.Stream)
    for expected,i in ([][]u8{small,large}) {
        data,read:=asset_column_data(&a,&a.tables[i+1],0)
        testing.expect(t,read==.None && string(data)==string(expected))
    }
    testing.expect(t,a.metadata!=nil)
    range,read:=asset_stream_range(&a,a.tables[3].columns[0].chunk,10,20,1,nil)
    testing.expect(t,read==.None && string(range)==string(values[10:20]))
    testing.expect(t,a.decoder==nil)
    for _,entry in tracking.allocation_map {
        testing.expectf(t,entry.size<=len(values),"%v holds %d bytes",entry.location,entry.size)
    }
    testing.expect(t,tracking.peak_memory_allocated<i64(size_of(data.Decode_Work)))
}

// A document compresses with the codecs of the Types it was made with.
@(test)
a_document_writes_with_what_the_types_it_was_made_with_say :: proc(t:^testing.T) {
    for codecs in Codecs {
        types:Types
        types_init(&types,context.temp_allocator)
        types.codecs=codecs
        doc:Document
        document_init(&doc,fourcc("TEST"),{1,2},context.temp_allocator)
        values:=make([]u8,4000,context.temp_allocator)
        _,put:=document_put(&doc,&types,"values",values,{.Bulk})
        testing.expect_value(t,put,Error.None)
        bytes,error:=document_bytes(&doc,context.temp_allocator,.Ultra)
        testing.expect_value(t,error,Error.None)
        a:Asset
        testing.expect_value(t,asset_open(&a,bytes,context.temp_allocator),Error.None)
        table,_:=asset_table(&a,"values")
        entry:=blob_chunk(&a.blob,table.columns[0].chunk)
        testing.expect(t,(entry.compression==.None)==(codecs==.None))
        testing.expect(t,codecs==.None || pack_matches(blob_stored(&a.blob,entry),.Ultra,codecs))
        read,rows:=asset_rows(&a,&types,"values","",u8)
        testing.expect(t,rows==.None && len(read)==len(values))
        asset_close(&a)
    }
    free_all(context.temp_allocator)
}

@(test)
a_project_is_compressed_as_its_manifest_says :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"project")
    if folder=="" {return}
    root:=project.path(folder,"game",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(root)==nil)
    testing.expect_value(t,project_codecs(root),Codecs.Compressed)
    Case :: struct {compression:string,error:project.Error_Code,result:Codecs}
    cases:=[?]Case{
        {"",.None,.Compressed},
        {project.COMPRESSION_NONE,.None,.None},
        {"open",.Compression_Invalid,.Compressed},
    }
    for c in cases {
        m:=project.manifest_default("Test")
        base.text_set(m.build.compression[:],c.compression)
        testing.expect_value(t,project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
        p,error:=project.open(root)
        testing.expect_value(t,error.code,c.error)
        if c.error==.None {
            project.close(&p)
            testing.expectf(t,project_codecs(root)==c.result,"%v",c)
        }
    }
}
