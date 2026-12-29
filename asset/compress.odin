package asset

import "base:intrinsics"
import "base:runtime"
import "mirai:std/compressor/data"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"

// The compression a document may use.
Codecs :: enum u8 {None, Compressed}

// What every document written into the assets of a project, a plugin or the engine compresses
// with, whoever writes it (an import, the editor, mirai scene, ui and records, a content tool),
// so the same content is the same bytes: the Types of every writer start with it (types_init),
// and a document is written with Profile.Fast. Only a cook writes with the codecs and profile of
// what a project ships (project_codecs), and the store keeps its objects as Codecs.None.
WORKING_CODECS :: Codecs.Compressed

// The compression a cook uses for the project's shipped files.
project_codecs :: proc(root:string) -> Codecs {
    m,error:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
    return .None if error.code==.None && base.text_get(m.build.compression[:])==project.COMPRESSION_NONE else .Compressed
}

// Streamed assets trade some compression for faster reads during play.
profile_streamed :: proc "contextless" (profile:data.Profile) -> data.Profile {
    return .Balanced if profile==.Ultra else profile
}

// A stream: what a chunk that compresses stores, and each block of a table of blocks.
//
//   u8 STREAM_VERSION
//   u32 the format of its pieces (data.Format; STORED: the bytes as they are)
//   u32 count of pieces
//   u32 per piece, where it ends, in bytes after the table: a piece starts where the one before ends
//   the pieces, each PACK_PIECE raw bytes but the last, decoding without the others; one when STORED
//
// A range of the decoded bytes reads the header, the ends of the pieces it covers and of the one
// before them, and decodes only those pieces.
STREAM_VERSION :: 3
@(private) STREAM_HEAD :: 9
STORED :: data.Format(u32('N')|u32('O')<<8|u32('N')<<16|u32('E')<<24)

// What a stream takes: a larger chunk is stored as it is.
@(private) PACK_MAX :: 1<<30
// Raw bytes of a piece: what a read of a range decodes at least, and what the pieces of a chunk
// split into to compress and decode at once on the workers of a job system.
PACK_PIECE :: 128<<10
// Pieces a job of a job system takes at a time.
@(private) PACK_GRAIN :: 2

// The scratch of the reads of streams of one thread.
Stream_Decoder :: data.Decoder

stream_decoder_init :: proc(d:^Stream_Decoder,allocator:=context.allocator) -> Error {
    return error_of(data.decoder_init(d,allocator))
}

stream_decoder_destroy :: proc(d:^Stream_Decoder) {
    if d!=nil {data.decoder_destroy(d)}
}

// A writer owns both its serial scratch and the scratch of its parallel writes.
Stream_Encoder :: struct {
    using serial:data.Encoder,
    pieces:Piece_Encoders,
}

// The job system's allocator is safe on every worker. The writer's may be a local arena.
Piece_Encoders :: struct {
    encoders:[]data.Encoder,
    allocator:runtime.Allocator,
}

@(private)
piece_encoders_destroy :: proc(p:^Piece_Encoders) {
    if p.encoders==nil {return}
    for &e in p.encoders {data.encoder_destroy(&e)}
    delete(p.encoders,p.allocator)
    p^={}
}

@(private)
piece_encoders_prepare :: proc(p:^Piece_Encoders,system:^jobs.Job_System) -> Error {
    count:=jobs.worker_count(system)
    if len(p.encoders)>=count && p.allocator==system.allocator {return .None}
    piece_encoders_destroy(p)
    encoders,allocation:=make([]data.Encoder,count,system.allocator)
    if allocation!=nil {return .Out_Of_Memory}
    p^={encoders,system.allocator}
    return .None
}

stream_encoder_init :: proc(e:^Stream_Encoder,allocator:=context.allocator) -> Error {
    if e==nil {return .Invalid}
    e^={}
    return error_of(data.encoder_init(&e.serial,allocator))
}

stream_encoder_destroy :: proc(e:^Stream_Encoder) {
    if e==nil {return}
    piece_encoders_destroy(&e.pieces)
    data.encoder_destroy(&e.serial)
}

@(private)
u32_read :: #force_inline proc "contextless" (p:[^]u8) -> u32 {
    return u32(p[0])|u32(p[1])<<8|u32(p[2])<<16|u32(p[3])<<24
}

@(private)
u32_write :: #force_inline proc "contextless" (p:[^]u8,value:u32) {
    p[0],p[1],p[2],p[3]=u8(value),u8(value>>8),u8(value>>16),u8(value>>24)
}

@(private)
stream_head_write :: proc "contextless" (dst:[]u8,format:data.Format,count:int) {
    dst[0]=STREAM_VERSION
    u32_write(&dst[1],u32(format))
    u32_write(&dst[5],u32(count))
}

@(private)
stream_pieces :: proc "contextless" (size:int,step:=PACK_PIECE) -> int {return max((size+step-1)/step,1)}

@(private)
error_of :: proc "contextless" (error:data.Error) -> Error {
    switch error {
    case .None: return .None
    case .Unknown_Format: return .Codec_Missing
    case .Corrupt: return .Corrupt
    case .Out_Of_Memory: return .Out_Of_Memory
    case .Too_Large: return .Too_Large
    case .Output_Too_Small: return .Invalid
    }
    return .Invalid
}

// The format of the pieces a write with profile and codecs makes.
stream_format :: proc "contextless" (profile:data.Profile,codecs:Codecs) -> data.Format {
    return STORED if codecs==.None else data.format(profile)
}

// The largest stream pack writes for size bytes.
pack_bound :: proc "contextless" (size:int) -> int {return stream_bound(size,PACK_PIECE)}

@(private)
stream_bound :: proc "contextless" (size,step:int) -> int {
    if size<0 || size>=PACK_MAX {return 0}
    count:=stream_pieces(size,step)
    full:=count-1
    return STREAM_HEAD+count*4+full*data.bound(step)+data.bound(size-full*step)
}

// src as a stream into dst, of at least pack_bound bytes, with the encoder of the writer. With a
// worker of a job system the pieces are compressed at once on its workers, into the same bytes.
pack :: proc(e:^Stream_Encoder,profile:data.Profile,codecs:Codecs,src,dst:[]u8,worker:=jobs.Worker_Ref{}) -> (size:int,error:Error) {
    return stream_pack(e,profile,codecs,src,dst,worker,PACK_PIECE)
}

@(private)
stream_pack :: proc(e:^Stream_Encoder,profile:data.Profile,codecs:Codecs,src,dst:[]u8,
        worker:jobs.Worker_Ref,step:int) -> (size:int,error:Error) {
    if len(src)>=PACK_MAX {return 0,.Too_Large}
    if len(dst)<stream_bound(len(src),step) {return 0,.Invalid}
    format:=stream_format(profile,codecs)
    if format==STORED {
        stream_head_write(dst,STORED,1)
        u32_write(&dst[STREAM_HEAD],u32(len(src)))
        copy(dst[STREAM_HEAD+4:],src)
        return STREAM_HEAD+4+len(src),.None
    }
    if e==nil || e.allocator.procedure==nil {return 0,.Invalid}
    count:=stream_pieces(len(src),step)
    stream_head_write(dst,format,count)
    first:=STREAM_HEAD+count*4
    if worker.system!=nil && (worker.worker<0 || worker.worker>=jobs.worker_count(worker.system)) {
        return 0,.Invalid
    }
    if worker.system==nil || count<=PACK_GRAIN || jobs.worker_count(worker.system)==1 {
        at:=first
        for piece in 0..<count {
            written,encode_error:=data.encode(&e.serial,profile,piece_of(src,piece,step),dst[at:])
            if encode_error!=.None {return 0,error_of(encode_error)}
            at+=written
            u32_write(&dst[STREAM_HEAD+piece*4],u32(at-first))
        }
        return at,.None
    }
    // Each piece is written at its slot, its size in its word of the table; then the pieces are
    // joined in order and the sizes become ends. pack_bound holds every slot.
    piece_encoders_prepare(&e.pieces,worker.system) or_return
    work:=Pack_Work{profile=profile,src=src,dst=dst,first=first,step=step,pieces=&e.pieces}
    jobs.parallel_for(worker.system,worker.worker,count,PACK_GRAIN,piece_pack,&work)
    if work.error!=.None {return 0,work.error}
    at:=first
    for piece in 0..<count {
        written:=int(u32_read(&dst[STREAM_HEAD+piece*4]))
        at+=copy(dst[at:],dst[first+piece*data.bound(step):][:written])
        u32_write(&dst[STREAM_HEAD+piece*4],u32(at-first))
    }
    return at,.None
}

// The raw bytes of a piece of src.
@(private)
piece_of :: #force_inline proc "contextless" (src:[]u8,piece:int,step:=PACK_PIECE) -> []u8 {
    return src[piece*step:min(len(src),(piece+1)*step)]
}

@(private="file")
Pack_Work :: struct {
    profile:data.Profile,
    src,dst:[]u8,
    first,step:int,
    pieces:^Piece_Encoders,
    error:Error,
}

@(private="file")
piece_pack :: proc(work:^Pack_Work,first,last:int,worker:int) {
    e:=&work.pieces.encoders[worker]
    if e.allocator.procedure==nil {
        if error:=data.encoder_init(e,work.pieces.allocator);error!=.None {
            intrinsics.atomic_store(&work.error,error_of(error))
            return
        }
    }
    for piece in first..<last {
        raw:=piece_of(work.src,piece,work.step)
        slot:=work.first+piece*data.bound(work.step)
        written,error:=data.encode(e,work.profile,raw,work.dst[slot:][:data.bound(len(raw))])
        if error!=.None {
            intrinsics.atomic_store(&work.error,error_of(error))
            return
        }
        u32_write(&work.dst[STREAM_HEAD+piece*4],u32(written))
    }
}

// Whether block is a stream a write with profile and codecs would make, so that the write may
// keep it as it is.
pack_matches :: proc "contextless" (block:[]u8,profile:data.Profile,codecs:Codecs) -> bool {
    return len(block)>=STREAM_HEAD && block[0]==STREAM_VERSION && data.Format(u32_read(&block[1]))==stream_format(profile,codecs)
}

// A run of pages of a table of `<name>_pages` over the bytes of the table `<name>_blocks`: what a
// kind of asset stores in blocks it reads alone, coded by the kind itself, which no compressor
// touches. count pages that hold fill alone, or one page with its block.
Block_Record :: struct {
    count:u32,
    fill:u32,
    offset:u64,
    size:u64,  // of the block; 0: none
    hash:u64,  // base.hash64 of the block
}

// A stream into all of dst, which is its decoded size.
unpack :: proc(d:^Stream_Decoder,src,dst:[]u8) -> Error {
    if d==nil {return .Invalid}
    s:=stream_read(src,len(dst)) or_return
    if s.format==STORED {
        copy(dst,src[s.first:])
        return .None
    }
    return stream_decode_pieces(d,stream_run(s,0,s.count),src[s.first:],dst)
}

// The header of a stream of total decoded bytes, from its first STREAM_HEAD bytes.
@(private)
stream_head_read :: proc "contextless" (head:[]u8,total:int,step:=PACK_PIECE) -> (
        format:data.Format,count:int,error:Error) {
    if len(head)<STREAM_HEAD || total<0 || total>=PACK_MAX {return 0,0,.Corrupt}
    if head[0]!=STREAM_VERSION {return 0,0,.Version}
    format=data.Format(u32_read(&head[1]))
    count=int(u32_read(&head[5]))
    if count!=(1 if format==STORED else stream_pieces(total,step)) {return 0,0,.Corrupt}
    return format,count,.None
}

@(private)
Stream :: struct {
    format:data.Format,
    total:int,   // decoded bytes
    count:int,
    table:[^]u8, // of count ends
    first:int,   // where the first piece starts
}

// The ends of the table of a stream, checked: they never go back and the last one ends the
// stream, of stored_size bytes (-1: of len(src)).
@(private)
stream_read :: proc "contextless" (src:[]u8,total:int,stored_size:=-1,step:=PACK_PIECE) -> (s:Stream,error:Error) {
    s.format,s.count=stream_head_read(src,total,step) or_return
    s.total=total
    s.first=STREAM_HEAD+s.count*4
    if s.first>len(src) {return {},.Corrupt}
    s.table=([^]u8)(&src[STREAM_HEAD])
    end:=u32(0)
    for piece in 0..<s.count {
        next:=u32_read(s.table[piece*4:])
        if next<end {return {},.Corrupt}
        end=next
    }
    size:=len(src) if stored_size<0 else stored_size
    if u64(s.first)+u64(end)!=u64(size) || s.format==STORED && int(end)!=total {
        return {},.Corrupt
    }
    return s,.None
}

// The end of a piece of s, in bytes after its table.
@(private)
stream_end :: #force_inline proc "contextless" (s:Stream,piece:int) -> int {
    return int(u32_read(s.table[piece*4:]))
}

// The pieces first..<last of a stream: their format, the decoded size of the whole stream, where
// piece first starts after the table (start) and the end of each (ends, last-first words).
@(private)
Stream_Run :: struct {
    format:data.Format,
    total:int,
    first,last:int,
    start:int,
    ends:[^]u8,
}

@(private)
stream_run :: proc "contextless" (s:Stream,first,last:int) -> Stream_Run {
    run:=Stream_Run{format=s.format,total=s.total,first=first,last=last,ends=s.table[first*4:]}
    if first>0 {run.start=stream_end(s,first-1)}
    return run
}

// Where a piece of run starts and ends in bytes after the start of the run, checked against
// the size of its stored bytes.
@(private)
run_piece :: #force_inline proc "contextless" (run:Stream_Run,piece,stored:int) -> (from,to:int,error:Error) {
    from=run.start if piece==run.first else int(u32_read(run.ends[(piece-run.first-1)*4:]))
    to=int(u32_read(run.ends[(piece-run.first)*4:]))
    if from<run.start || from>to {return 0,0,.Corrupt}
    if to-run.start>stored {return 0,0,.Truncated}
    return from-run.start,to-run.start,.None
}

// The raw bytes of a piece of run, in a dst that begins at piece run.first.
@(private)
run_raw :: #force_inline proc "contextless" (run:Stream_Run,piece:int,step:=PACK_PIECE) -> (from,to:int) {
    from=(piece-run.first)*step
    return from,from+min(run.total-piece*step,step)
}

// The pieces of run from src, which begins at its start, into dst, which begins at the raw bytes
// of its first piece and holds those of all its pieces.
@(private)
stream_decode_pieces :: proc(d:^Stream_Decoder,run:Stream_Run,src,dst:[]u8,step:=PACK_PIECE) -> Error {
    if d.allocator.procedure==nil || run.first<0 || run.last<run.first {return .Invalid}
    if run.last>run.first {
        _,raw_end:=run_raw(run,run.last-1,step)
        if raw_end>len(dst) {return .Invalid}
    }
    for piece in run.first..<run.last {
        from,to:=run_piece(run,piece,len(src)) or_return
        raw_from,raw_to:=run_raw(run,piece,step)
        if result:=data.decode(d,run.format,src[from:to],dst[raw_from:raw_to]);result!=.None {
            return error_of(result)
        }
    }
    return .None
}

// A decoder for each worker of a job system, by worker index, that decodes pieces of
// chunks: made the first time its worker decodes one, kept until destroyed.
Piece_Decoders :: struct {
    system:^jobs.Job_System,
    decoders:[]Stream_Decoder,
    allocator:runtime.Allocator,
}

piece_decoders_init :: proc(p:^Piece_Decoders,system:^jobs.Job_System,allocator:=context.allocator) -> Error {
    p^={system=system,allocator=allocator}
    decoders,allocation:=make([]Stream_Decoder,jobs.worker_count(system),allocator)
    if allocation!=nil {return .Out_Of_Memory}
    p.decoders=decoders
    return .None
}

piece_decoders_destroy :: proc(p:^Piece_Decoders) {
    if p==nil || p.decoders==nil {return}
    for &d in p.decoders {stream_decoder_destroy(&d)}
    delete(p.decoders,p.allocator)
    p^={}
}

// A chunk that is a stream, its pieces at once with the piece decoders of d.
@(private)
stream_chunk :: proc(d:^Decoder,src,dst:[]u8) -> Error {
    s:=stream_read(src,len(dst)) or_return
    if s.format==STORED {
        copy(dst,src[s.first:])
        return .None
    }
    return stream_chunk_pieces(d,stream_run(s,0,s.count),src[s.first:],dst)
}

// The pieces of run, as stream_decode_pieces, at once on the workers of the piece decoders of d.
@(private)
stream_chunk_pieces :: proc(d:^Decoder,run:Stream_Run,src,dst:[]u8) -> Error {
    if d.pieces==nil || run.last-run.first<=1 || d.worker<0 || d.worker>=len(d.pieces.decoders) {
        return stream_decode_pieces(&d.stream,run,src,dst)
    }
    if run.first<0 || run.last<run.first {return .Invalid}
    if _,raw_end:=run_raw(run,run.last-1);raw_end>len(dst) {return .Invalid}
    work:=Stream_Work{run=run,src=src,dst=dst,decoders=d.pieces}
    jobs.parallel_for(d.pieces.system,d.worker,run.last-run.first,PACK_GRAIN,stream_piece_decode,&work)
    return work.error
}

@(private="file")
Stream_Work :: struct {
    run:Stream_Run,
    src,dst:[]u8,
    decoders:^Piece_Decoders,
    error:Error,
}

@(private="file")
stream_piece_decode :: proc(work:^Stream_Work,first,last:int,worker:int) {
    d:=&work.decoders.decoders[worker]
    if d.allocator.procedure==nil && stream_decoder_init(d,work.decoders.allocator)!=.None {
        intrinsics.atomic_store(&work.error,Error.Out_Of_Memory)
        return
    }
    for index in first..<last {
        piece:=work.run.first+index
        from,to,error:=run_piece(work.run,piece,len(work.src))
        if error==.None {
            raw_from,raw_to:=run_raw(work.run,piece)
            error=error_of(data.decode(d,work.run.format,work.src[from:to],work.dst[raw_from:raw_to]))
        }
        if error!=.None {
            intrinsics.atomic_store(&work.error,error)
            return
        }
    }
}
