package store

import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:std/compressor/data"
import "mirai:std/base"

// Bytes that compress: runs of a few values.
@(private)
test_compressible :: proc(size:int,seed:u64) -> []u8 {
    bytes:=make([]u8,size,context.temp_allocator)
    h:=base.Hostile{state=seed}
    for at:=0;at<size; {
        value,run:=u8(base.hostile_next(&h)&7),1+int(base.hostile_next(&h)%64)
        for k in 0..<min(run,size-at) {bytes[at+k]=value}
        at+=run
    }
    return bytes
}

@(private="file")
packs_bytes :: proc(root:string) -> (total:i64) {
    entries,_:=os.read_all_directory_by_path(strings.concatenate({root,"/packs"},context.temp_allocator),context.temp_allocator)
    for e in entries {total+=e.size}
    return
}

// Compressed chunks keep their addresses and decode identically after sealing.
@(test)
frames_compress_and_addresses_are_of_the_bytes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-codec");if folder=="" {return}
    bytes:=test_compressible(3*CHUNK_MAX+77,3)
    s,ok:=test_store(t,folder);if !ok {return}
    root,_:=test_put(&s,bytes)
    testing.expect(t,test_holds(&s,root,bytes),"the object reads as its bytes")
    close(&s)
    testing.expect(t,packs_bytes(folder)<i64(len(bytes))/2,"the frames are smaller than the bytes")
    again,opened:=test_store(t,folder);if !opened {return}
    defer close(&again)
    testing.expect(t,test_holds(&again,root,bytes),"the object reads from its sealed pack")
    duplicate,_:=test_put(&again,bytes)
    testing.expect_value(t,duplicate,root)
}

// A frame whose encoded bytes are damaged is a damaged chunk: reads fail, a scrub tombstones it,
// and a put mends it.
@(test)
a_damaged_encoded_frame_is_a_damaged_chunk :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-codec-damage");if folder=="" {return}
    chunk:=test_compressible(CHUNK_MAX/2,5)
    address:=address_of_bytes(chunk)
    {
        s,ok:=test_store(t,folder);if !ok {return}
        testing.expect_value(t,chunk_put(&s,address,chunk),Error.None)
        close(&s)
    }
    // The pack's one chunk frame: its data, past the head, gets every byte of a run flipped.
    entries,_:=os.read_all_directory_by_path(strings.concatenate({folder,"/packs"},context.temp_allocator),context.temp_allocator)
    if !testing.expect_value(t,len(entries),1) {return}
    bytes,_:=os.read_entire_file(entries[0].fullpath,context.temp_allocator)
    at:=size_of(Pack_Head)
    for at+size_of(Frame_Head)<len(bytes) && !head_valid((^Frame_Head)(raw_data(bytes[at:]))) {at+=8}
    head:=(^Frame_Head)(raw_data(bytes[at:]))^
    if !testing.expect(t,head.kind==.Chunk && head.codec!=CODEC_NONE,"the chunk is stored encoded") {return}
    body:=int(head_data_at(i64(at),head))
    for k in 0..<int(head.stored)/2 {bytes[body+k]~=0x5a}
    testing.expect(t,os.write_entire_file(entries[0].fullpath,bytes)==nil)
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
    _,read_error:=chunk_read(&s,address,buffer)
    testing.expect_value(t,read_error,Error.Corrupt)
    result,scrub_error:=scrub(&s,1<<30)
    testing.expect_value(t,scrub_error,Error.None)
    testing.expect_value(t,result.damaged,1)
    testing.expect(t,!chunk_has(&s,address),"the damaged copy is no longer read")
    testing.expect_value(t,chunk_put(&s,address,chunk),Error.None)
    back,back_error:=chunk_read(&s,address,buffer)
    testing.expect(t,back_error==.None && string(back)==string(chunk),"a put mends it")
}

// Chunk frames whose codec or sizes lie are refused as damage, whatever their check.
@(test)
hostile_chunk_frames_are_refused :: proc(t:^testing.T) {
    Case :: struct {codec:u8,stored,raw:u32,valid:bool}
    cases:=[]Case{
        {CODEC_NONE,100,100,true},
        {CODEC_MDC2,100,200,true},
        {3,100,200,false},
        {255,100,200,false},
        {CODEC_NONE,100,101,false},
        {CODEC_MDC2,200,200,false}, // encoded no smaller
        {CODEC_MDC2,200,100,false},
        {CODEC_MDC2,100,CHUNK_MAX+1,false},
        {CODEC_MDC2,0,100,false},
        {CODEC_MDC2,max(u32),max(u32),false},
        {CODEC_NONE,CHUNK_MAX+1,CHUNK_MAX+1,false},
        {CODEC_MDC2,1,max(u32),false},
    }
    for c in cases {
        head:=Frame_Head{kind=.Chunk,codec=c.codec,align=ALIGN_SMALL,stored=c.stored,raw=c.raw}
        head.check=hash.crc32(mem.ptr_to_bytes(&head)[:44])
        testing.expectf(t,head_valid(&head)==c.valid,"%v",c)
    }
    for kind in ([]Frame_Kind{.Ref,.Touch,.Tombstone,.Commit}) {
        head:=Frame_Head{kind=kind,codec=CODEC_MDC2,align=ALIGN_FRAME}
        head.check=hash.crc32(mem.ptr_to_bytes(&head)[:44])
        testing.expectf(t,!head_valid(&head),"a %v frame has no codec",kind)
    }
    folder:=base.test_folder(t,"store-codec-hostile");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    chunk:=test_compressible(1000,6)
    stored:=chunk[:10]
    address:=address_of_bytes(chunk)
    raw:=make([]u8,len(chunk),context.temp_allocator)
    testing.expect_value(t,chunk_put_frame(&s,address,255,stored,raw),Error.Invalid_Argument)
    testing.expect_value(t,chunk_put_frame(&s,address,CODEC_MDC2,chunk,raw),Error.Invalid_Argument)
    testing.expect_value(t,chunk_put_frame(&s,address,CODEC_NONE,stored,raw),Error.Invalid_Argument)
    // A valid frame of other bytes, offered for this address, is refused and nothing is kept.
    other:=test_compressible(len(chunk),9)
    e:data.Encoder
    data.encoder_init(&e)
    defer data.encoder_destroy(&e)
    encoded:=make([]u8,data.bound(len(other)),context.temp_allocator)
    size,encode_error:=data.encode(&e,.Fast,other,encoded)
    if !testing.expect_value(t,encode_error,data.Error.None) {return}
    testing.expect_value(t,chunk_put_frame(&s,address,CODEC_MDC2,encoded[:size],raw),Error.Corrupt)
    testing.expect_value(t,commit(&s),Error.None)
    _,read_error:=chunk_read(&s,address,make([]u8,CHUNK_MAX,context.temp_allocator))
    testing.expect_value(t,read_error,Error.Missing)
    mine:=make([]u8,data.bound(len(chunk)),context.temp_allocator)
    mine_size,mine_error:=data.encode(&e,.Fast,chunk,mine)
    if !testing.expect_value(t,mine_error,data.Error.None) {return}
    testing.expect_value(t,chunk_put_frame(&s,address,CODEC_MDC2,mine[:mine_size],raw),Error.None)
    back,back_error:=chunk_read(&s,address,make([]u8,CHUNK_MAX,context.temp_allocator))
    testing.expect(t,back_error==.None && string(back)==string(chunk),"its own frame is kept")
    // A peer's frame that does not decode to the bytes is never kept as it is.
    bad:=make([]u8,len(stored),context.temp_allocator)
    decoded:=make([]u8,len(chunk),context.temp_allocator)
    testing.expect_value(t,chunk_decode(&s,CODEC_MDC2,bad,decoded),Error.Corrupt)
    testing.expect_value(t,chunk_decode(&s,3,bad,decoded),Error.Corrupt)
}

// A chunk put plain is kept as its bytes, whatever an encoder would make of
// them: what a receiver does with a chunk its sender's store left as it was.
@(test)
a_plain_put_keeps_the_bytes_as_they_are :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-codec-plain");if folder=="" {return}
    chunk:=test_compressible(CHUNK_MAX/2,7)
    address:=address_of_bytes(chunk)
    s,ok:=test_store(t,folder);if !ok {return}
    testing.expect_value(t,chunk_put(&s,address,chunk,plain=true),Error.None)
    testing.expect_value(t,commit(&s),Error.None)
    buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
    back,e:=chunk_read(&s,address,buffer)
    testing.expect(t,e==.None && string(back)==string(chunk),"it reads as its bytes")
    close(&s)
    testing.expect(t,packs_bytes(folder)>=i64(len(chunk)),"its frame holds the bytes as they are")
}

// A receive keeps, in one write of the pack, the chunks that check against
// their address, each as it came, and none of those that do not.
@(test)
a_receive_keeps_what_checks_in_one_write :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-codec-receive");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    e:data.Encoder
    data.encoder_init(&e)
    defer data.encoder_destroy(&e)
    encode :: proc(e:^data.Encoder,bytes:[]u8) -> []u8 {
        out:=make([]u8,data.bound(len(bytes)),context.temp_allocator)
        size,_:=data.encode(e,.Fast,bytes,out)
        return out[:size]
    }
    one,two,three,four:=test_compressible(3000,1),test_bytes(2000,2),test_compressible(3000,3),test_bytes(1500,4)
    Case :: struct {address:Hash,codec:u8,stored:[]u8,size:int,error:Error,kept:[]u8}
    cases:=[]Case{
        {address_of_bytes(one),CODEC_MDC2,encode(&e,one),len(one),.None,one},
        {address_of_bytes(two),CODEC_NONE,two,len(two),.None,two},
        {address_of_bytes(three),CODEC_MDC2,encode(&e,one),len(one),.Corrupt,nil}, // a frame of other bytes
        {address_of_bytes(four),CODEC_NONE,two[:len(four)],len(four),.Corrupt,nil},
        {address_of_bytes(four),CODEC_NONE,four,len(four)+1,.Invalid_Argument,nil}, // a size that is not its bytes'
        {address_of_bytes(four),255,four,len(four),.Invalid_Argument,nil},
    }
    // The pack is made first, so its head is no write of the receive.
    put(&s,test_bytes(100,5))
    testing.expect_value(t,commit(&s),Error.None)
    hooks:Hooks
    s.state.hooks=&hooks
    defer s.state.hooks=nil
    raw:=make([]u8,CHUNK_MAX,context.temp_allocator)
    r,begun:=receive_begin(&s)
    if !testing.expect_value(t,begun,Error.None) {return}
    for c in cases {testing.expectf(t,receive_chunk(&r,c.address,c.codec,c.stored,raw[:c.size])==c.error,"%v",c.error)}
    testing.expect_value(t,receive_end(&r),Error.None)
    testing.expect_value(t,hooks.writes,1)
    testing.expect_value(t,commit(&s),Error.None)
    buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
    for c in cases {
        back,read_error:=chunk_read(&s,c.address,buffer)
        if c.kept==nil {
            testing.expect_value(t,read_error,Error.Missing)
            continue
        }
        testing.expect(t,read_error==.None && string(back)==string(c.kept),"a chunk that checks is kept")
    }
}
