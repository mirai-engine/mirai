package upgrade

import "base:intrinsics"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/compressor/data"

// src as the engine before STREAM_VERSION 1 wrote a stream: pieces of 4 MiB
// and the stored size of each.
@(private="file")
stream_0_pack :: proc(src:[]u8,stored:=false,allocator:=context.allocator) -> []u8 {
    PIECE :: 4<<20
    count:=1 if stored else max((len(src)+PIECE-1)/PIECE,1)
    out:=make([dynamic]u8,9+count*4,allocator)
    word :: proc(out:[]u8,value:u32) {out[0],out[1],out[2],out[3]=u8(value),u8(value>>8),u8(value>>16),u8(value>>24)}
    word(out[1:],u32(asset.STORED if stored else data.format(.Fast)))
    word(out[5:],u32(count))
    if stored {
        word(out[9:],u32(len(src)))
        append(&out,..src)
        return out[:]
    }
    e:data.Encoder
    data.encoder_init(&e,context.temp_allocator)
    defer data.encoder_destroy(&e)
    for piece in 0..<count {
        from:=src[piece*PIECE:min(len(src),(piece+1)*PIECE)]
        at:=len(out)
        resize(&out,at+data.bound(len(from)))
        written,_:=data.encode(&e,.Fast,from,out[at:])
        resize(&out,at+written)
        word(out[9+piece*4:],u32(written))
    }
    return out[:]
}

// A file the build writes as the engine before STREAM_VERSION 1 wrote it:
// every chunk that is a stream, a stream of version 0 of the same bytes.
@(private="file")
file_0 :: proc(t:^testing.T,file:[]u8,allocator:=context.allocator) -> []u8 {
    blob,error:=asset.blob_open(file)
    if !testing.expect_value(t,error,asset.Error.None) {return nil}
    decoder:asset.Decoder
    asset.decoder_init(&decoder,context.temp_allocator)
    defer asset.decoder_destroy(&decoder)
    count:=int(blob.header.chunk_count)
    out:=make([dynamic]u8,asset.HEADER_SIZE+count*asset.CHUNK_ENTRY_SIZE,allocator)
    for i in 0..<count {
        entry:=asset.blob_chunk(&blob,i)
        stored:=asset.blob_stored(&blob,entry)
        if entry.compression==.Stream {
            raw:=make([]u8,int(entry.uncompressed_size),context.temp_allocator)
            testing.expect_value(t,asset.blob_read(&blob,entry,raw,&decoder),asset.Error.None)
            stored=stream_0_pack(raw,allocator=context.temp_allocator)
        }
        alignment:=1<<entry.alignment_log2
        resize(&out,(len(out)+alignment-1)&~(alignment-1))
        entry.offset,entry.size=u64(len(out)),u64(len(stored))
        append(&out,..stored)
        mem.copy(&out[asset.HEADER_SIZE+i*asset.CHUNK_ENTRY_SIZE],&entry,size_of(entry))
    }
    header:=blob.header
    header.total_size=u64(len(out))
    header.content_hash=asset.blob_hash(out[:])
    mem.copy(raw_data(out),&header,size_of(header))
    return out[:]
}

// The kind of the fractures of the destruct plugin, and one of a plugin nobody wrote.
@(private="file") KIND_FRACTURE :: asset.Fourcc(u32('F')|u32('R')<<8|u32('A')<<16|u32('C')<<24)
@(private="file") KIND_THING :: asset.Fourcc(u32('T')|u32('H')<<8|u32('N')<<16|u32('G')<<24)

@(private="file")
Fixture :: struct {
    name:string,
    file:[]u8,
    kind:asset.Fourcc,
    // The content hash of the file as the engine that wrote it writes it again with
    // Codecs.None (mirai asset repack at 715bc5618, the commit before STREAM_VERSION 1).
    canonical:u64,
}

// Files of the project small-magic as the engine wrote them on 2026-11-27.
@(private="file")
fixtures :: proc() -> []Fixture {
    @(static,rodata) table:=[?]Fixture{
        {"fracture",#load("streams_0/fracture.bin"),KIND_FRACTURE,0x967ae262c5f5ec1c},
        {"scene",#load("streams_0/scene.bin"),asset.KIND_SCENE,0xcb58979dc6d698d9},
    }
    return table[:]
}

// The step of the streams leaves the version the build reads: raising
// asset.STREAM_VERSION takes the step that reads the version before.
@(test)
the_step_of_the_streams_leaves_the_version_the_build_reads :: proc(t:^testing.T) {
    testing.expect_value(t,asset.STREAM_VERSION,STREAMS_LAST)
}

// A file an engine wrote with streams of version 0 is, with only its streams
// upgraded, the file that engine read: written again without compression it
// hashes as that engine wrote it so.
@(test)
a_file_of_streams_of_version_0_holds_what_the_engine_that_wrote_it_read :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types}
    for fixture in fixtures() {
        header,_:=asset.header_read(fixture.file)
        version,found:=streams_version(fixture.file)
        if !testing.expectf(t,header.kind==fixture.kind && found && version==0,"%s: not a file of streams of version 0",fixture.name) {continue}
        unread:asset.Document
        testing.expectf(t,asset.document_read(&unread,fixture.file)!=.None,"%s: the build reads streams of version 0",fixture.name)
        asset.document_destroy(&unread)

        // Its streams alone: as a build that reads its kind at the version the file is of.
        alone:=[1]Step{{fixture.kind,header.kind_version-1,nil}}
        out,changed,error:=bytes(fixture.file,&c,alone[:]);defer delete(out)
        if !testing.expectf(t,changed && error==.None,"%s: %v",fixture.name,error) {continue}
        after,_:=asset.header_read(out)
        version,found=streams_version(out)
        testing.expectf(t,found && version==asset.STREAM_VERSION && after.kind_version==header.kind_version && after.id==header.id && after.flags==header.flags,"%s: what it wrote is another file",fixture.name)
        _,again,again_error:=bytes(out,&c,alone[:])
        testing.expectf(t,!again && again_error==.None,"%s: a second pass wrote it",fixture.name)

        canonical,canonical_error:=asset.document_written_as(out,.None);defer delete(canonical)
        if !testing.expectf(t,canonical_error==.None,"%s: %v",fixture.name,canonical_error) {continue}
        testing.expectf(t,asset.blob_hash(canonical)==fixture.canonical,"%s: it holds something else than the engine that wrote it read",fixture.name)

        // Through the steps of its kind it is a file of the version the build reads.
        whole,_,whole_error:=bytes(fixture.file,&c,steps());defer delete(whole)
        doc:asset.Document
        if testing.expectf(t,whole_error==.None && asset.document_read(&doc,whole)==.None,"%s: %v",fixture.name,whole_error) {
            if info,engine:=asset.kind_info(fixture.kind);engine {testing.expect_value(t,doc.kind_version,info.version)}
            asset.document_destroy(&doc)
        }
    }
}

// A document with a table of each of values, written by the build.
@(private="file")
document_of :: proc(t:^testing.T,types:^asset.Types,id:base.Asset_Id,kind:asset.Fourcc,version:u16,values:[][]u8,allocator:=context.allocator) -> []u8 {
    doc:asset.Document;asset.document_init(&doc,kind,id);defer asset.document_destroy(&doc)
    doc.kind_version=version
    for value,i in values {
        _,put:=asset.document_put(&doc,types,fmt.tprintf("table_%d",i),value)
        testing.expect_value(t,put,asset.Error.None)
    }
    out,error:=asset.document_bytes(&doc,allocator)
    testing.expect_value(t,error,asset.Error.None)
    return out
}

// Bytes a compressor shrinks, different at every seed.
@(private="file")
compressible :: proc(size:int,seed:u8,allocator:=context.allocator) -> []u8 {
    out:=make([]u8,size,allocator)
    for &b,i in out {b=u8(i/7)*seed+u8(i>>11)}
    return out
}

// Opening a project writes its files of streams of version 0 as the build
// reads them, whatever their kind: of one piece, of several, of bytes that
// shrink to almost nothing and beside the steps of a scene. A second pass
// writes nothing, the pin of a file an import wrote follows it, and a file
// of a version the build does not read stays as it was.
@(test)
a_project_of_streams_of_version_0_opens :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"upgrade-streams")
    if folder=="" {return}
    Case :: struct {name:string,kind:asset.Fourcc,version:u16,values:[][]u8,upgraded:bool}
    small:=compressible(3000,3);defer delete(small)
    pieces:=compressible(4<<20+100<<10,5);defer delete(pieces)
    zeros:=make([]u8,2<<20);defer delete(zeros)
    cases:=[?]Case{
        {"one.records",asset.KIND_RECORDS,asset.RECORDS_VERSION,{small},true},
        {"pieces.tex",asset.KIND_TEXTURE,asset.TEXTURE_VERSION,{small,pieces},true},
        // The least a stream of version 0 stored: little more than a word a piece of the build.
        {"zeros.ui",asset.KIND_UI,asset.UI_VERSION,{zeros,small},true},
        {"plugin.thing",KIND_THING,7,{small},true},
        // A kind without steps reads one version: its file is made again.
        {"older.mat",asset.KIND_MATERIAL,asset.MATERIAL_VERSION-1,{small},false},
    }
    written:[len(cases)][]u8
    defer for file in written {delete(file)}
    for k,i in cases {
        current:=document_of(t,&types,{0xd0c,u64(i)+1},k.kind,k.version,k.values);defer delete(current)
        written[i]=file_0(t,current)
        if !testing.expect(t,written[i]!=nil && os.write_entire_file(fmt.tprintf("%s/%s",folder,k.name),written[i])==nil) {return}
    }
    for fixture in fixtures() {
        if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s.fixture",folder,fixture.name),fixture.file)==nil) {return}
    }
    // An import wrote the first and the scene, and nobody changed them since: what it recorded
    // of each is what the engine that wrote it hashed.
    scene:=fixtures()[1]
    scene_header,_:=asset.header_read(scene.file)
    list:asset.Packages
    list.packages=make([dynamic]asset.Project_Package,context.temp_allocator)
    entry:=asset.Project_Package{id={0xac,1},written=make([dynamic]asset.Package_Written,context.temp_allocator)}
    pinned:=written_hash(written[0])
    append(&entry.written,asset.Package_Written{{0xd0c,1},pinned},asset.Package_Written{scene_header.id,scene.canonical})
    append(&list.packages,entry)
    pins:=[1]Pins{{list=&list}}

    r:asset.Registry;asset.registry_init(&r,folder);defer asset.registry_destroy(&r)
    if !testing.expect_value(t,asset.registry_scan(&r),asset.Error.None) {return}
    report:=registry(&r,steps(),pins[:]);defer report_destroy(&report)
    for failure in report.failures {testing.expectf(t,false,"%s",failure)}
    text:=report_text(&report,context.temp_allocator)
    for line in ([?]string{
        "records: 1 written again with streams of version 1","texture: 1 written again with streams of version 1",
        "ui: 1 written again with streams of version 1","THNG: 1 written again with streams of version 1",
        "FRAC: 1 written again with streams of version 1",
        fmt.tprintf("scene: 1 upgraded to version %d",asset.SCENE_VERSION),
    }) {
        found:=false
        rest:=text
        for len(rest)>0 {
            end:=0
            for end<len(rest) && rest[end]!='\n' {end+=1}
            found||=rest[:end]==line
            rest=rest[min(end+1,len(rest)):]
        }
        testing.expectf(t,found,"%q is not said in:\n%s",line,text)
    }
    testing.expect_value(t,len(report.upgraded),6)
    for k,i in cases {
        path:=fmt.tprintf("%s/%s",folder,k.name)
        doc:asset.Document
        loaded:=asset.document_load(&doc,path)
        if !k.upgraded {
            kept,_:=os.read_entire_file(path,context.temp_allocator)
            testing.expectf(t,string(kept)==string(written[i]),"%s: a file the build does not read was written",k.name)
            continue
        }
        if !testing.expectf(t,loaded==.None,"%s: %v",k.name,loaded) {continue}
        defer asset.document_destroy(&doc)
        testing.expectf(t,doc.kind==k.kind && doc.kind_version==k.version && len(doc.tables)==len(k.values),"%s: another document",k.name)
        for value,at in k.values {
            table,found:=asset.document_table(&doc,fmt.tprintf("table_%d",at))
            testing.expectf(t,found && string(doc.tables[table].columns[0].data)==string(value),"%s: table %d holds something else",k.name,at)
        }
        if at,listed:=r.by_path[k.name];testing.expect(t,listed) {testing.expect_value(t,r.files[at].state,asset.Registry_State.Asset)}
    }
    // Streams alone change nothing of what a file holds; the steps of a scene do.
    first,_:=os.read_entire_file(fmt.tprintf("%s/%s",folder,cases[0].name),context.temp_allocator)
    testing.expect(t,pinned!=0 && list.packages[0].written[0].hash==pinned && asset.written_hash(first)==pinned,"a file of the same content is pinned otherwise")
    upgraded,_:=os.read_entire_file(fmt.tprintf("%s/scene.fixture",folder),context.temp_allocator)
    testing.expect(t,pins[0].changed && list.packages[0].written[1].hash!=scene.canonical && list.packages[0].written[1].hash==asset.written_hash(upgraded),"the pin does not follow the upgraded scene")

    again:=registry(&r,steps());defer report_destroy(&again)
    testing.expect(t,len(again.upgraded)==0 && len(again.failures)==0,"a second pass wrote a file")
}

// Whatever a file of streams of version 0 holds, the step gives an error or
// a file the build opens whole.
@(test)
hostile_streams_of_version_0_fail_or_upgrade_whole :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    c:=Context{types=&types}
    check :: proc(t:^testing.T,c:^Context,file:[]u8,what:string,at:int) {
        out,changed,error:=bytes(file,c,steps());defer delete(out)
        if error!=.None || !changed {return}
        doc:asset.Document
        read:=asset.document_read(&doc,out)
        asset.document_destroy(&doc)
        version,found:=streams_version(out)
        testing.expectf(t,read==.None && (!found || version==asset.STREAM_VERSION),"%s at %d: what it wrote does not open",what,at)
    }
    for fixture in fixtures() {
        for length in 0..<len(fixture.file) {check(t,&c,fixture.file[:length],fixture.name,length)}
        hostile:=make([]u8,len(fixture.file));defer delete(hostile)
        for round in 0..<3000 {
            copy(hostile,fixture.file)
            for _ in 0..<1+round%4 {
                // Half of them in the header, the directory and the heads of the first streams.
                at:=rand.int_max(min(len(hostile),600)) if round%3==0 else rand.int_max(len(hostile))
                hostile[at]=u8(rand.uint32())
            }
            // Half of them hash as whole, so that the step reads what the bytes say.
            if round%2==0 {
                if header,read:=asset.header_read(hostile);read==.None {
                    header.content_hash=asset.blob_hash(hostile)
                    mem.copy(raw_data(hostile),&header,size_of(header))
                }
            }
            check(t,&c,hostile,fixture.name,round)
        }
    }
    // A stream alone: sizes that do not add up, pieces that are not what they say, a size it does not decode to.
    decoder:asset.Stream_Decoder
    asset.stream_decoder_init(&decoder);defer asset.stream_decoder_destroy(&decoder)
    raw:=compressible(5<<20,3);defer delete(raw)
    stream:=stream_0_pack(raw);defer delete(stream)
    out:=make([]u8,len(raw)+1);defer delete(out)
    testing.expect(t,stream_0_unpack(&decoder,stream,out[:len(raw)])==.None && string(out[:len(raw)])==string(raw))
    for size in ([?]int{0,1,len(raw)-1,len(raw)+1,4<<20}) {
        testing.expectf(t,stream_0_unpack(&decoder,stream,out[:size])!=.None,"a stream of %d bytes decodes to %d",len(raw),size)
    }
    for length in ([?]int{0,1,8,9,13,16,17,len(stream)-1}) {
        testing.expect(t,stream_0_unpack(&decoder,stream[:length],out[:len(raw)])!=.None)
    }
    hostile:=make([]u8,len(stream));defer delete(hostile)
    for round in 0..<300 {
        copy(hostile,stream)
        at:=rand.int_max(17) if round%2==0 else rand.int_max(len(hostile))
        hostile[at]~=u8(1+rand.int_max(255))
        error:=stream_0_unpack(&decoder,hostile,out[:len(raw)])
        testing.expectf(t,at>=17 || error!=.None,"byte %d of the head of a stream says anything",at)
    }
}
