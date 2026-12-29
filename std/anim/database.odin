package mirai_anim

import "base:runtime"
import "mirai:std/base"

// The endpoints are always in the head. Refinements add the multiples of four,
// then the remaining even samples, then the odd ones. A bulk prefix is a LOD.
Segment_Tier :: enum u8 {Endpoints,Quarter,Half,Full}

Segment_Page :: struct {
    offset,size:int,
    hash:u64,
    slot:int, // one-based, zero when cold
}
@(private)
Database_Segment :: struct {
    samples:int, // byte of the first endpoint in the clip head
    count:int,
    pages:[3]Segment_Page,
}
Segment_Database :: struct {
    segments:[]Database_Segment,
    cache:[]u8,
    slots:[]^Segment_Page,
    slot_bytes,bulk_bytes,loaded_bytes:int,
    tier:Segment_Tier,
}

@(private)
database_destroy :: proc(db:^Segment_Database,a:runtime.Allocator) {
    if db==nil {return}
    delete(db.segments,a)
    delete(db.slots,a)
    delete(db.cache,a)
    free(db,a)
}

// Sizes of the packed data, excluding cache slack. library_resident_bytes also
// counts the index and every reserved cache slot, even when it is empty.
segment_database_bytes :: proc "contextless" (lib:^Library) -> (resident,total:int) {
    if lib==nil {return}
    if lib.database==nil {return lib.stream_bytes,lib.stream_bytes}
    return lib.stream_bytes+lib.database.loaded_bytes,lib.stream_bytes+lib.database.bulk_bytes
}

@(private)
sample_tier :: #force_inline proc "contextless" (k,last:int) -> Segment_Tier {
    if k==0 || k==last {return .Endpoints}
    if k&1!=0 {return .Full}
    return .Half if k&2!=0 else .Quarter
}

// Copies packed bits, including unaligned f32s, without requantizing.
@(private)
copy_sample :: proc(dst:[]u8,at:int,src:[]u8,from,bits:int) {
    for i:=0;i<bits; {
        n:=min(bits-i,8-((at+i)&7))
        dst[(at+i)>>3]|=u8(stream_word(src,from+i)&((u64(1)<<uint(n))-1))<<uint((at+i)&7)
        i+=n
    }
}

@(private)
database_store :: proc(data:[]u8,at:int,value:$T) {
    bytes:=transmute([size_of(T)]u8)value
    copy(data[at:],bytes[:])
}

// At load, after joining libraries. Replaces the streams with their compact
// heads. The caller owns the returned bulk (lib.allocator) and can write it
// out and free it immediately. A failure leaves the library untouched.
segment_database_build :: proc(lib:^Library,slots:int,strip_tier:=Segment_Tier.Full) -> (bulk:[]u8,error:Compress_Error) {
    if lib==nil || !lib.prepared || lib.database!=nil || slots<0 || strip_tier>.Full ||
       lib.allocator.procedure==nil || lib.clip_count<0 || lib.clip_count>len(lib.clips) ||
       lib.track_count<0 || lib.track_count>len(lib.tracks) {return nil,.Invalid}
    a:=lib.allocator
    clips,e:=make([]Clip_Data,lib.clip_count,a)
    if e!=nil {return nil,.Out_Of_Memory}
    defer delete(clips,a)
    copy(clips,lib.clips)
    head_bytes,segments,largest:=0,0,0
    sizes:[3]int
    for &clip,i in clips {
        if clip.stream_bytes==0 {continue}
        if int(clip.first_track)+int(clip.track_count)>lib.track_count {return nil,.Invalid}
        data:=clip_stream(lib,clip)
        tracks:=lib.tracks[clip.first_track:][:clip.track_count]
        if n,ok:=stream_check(data,tracks);!ok || n!=int(clip.stream_bytes) {return nil,.Invalid}
        for track,t in tracks {
            if track.encoding==.Sampled && (track.first!=clip.stream || int(track.count)!=t) {return nil,.Invalid}
        }
        // Loop variants share the stream and its directory.
        shared:=false
        for previous,j in lib.clips[:i] {
            if previous.stream_bytes>0 && previous.stream==clip.stream {
                clip.stream,clip.stream_bytes=clips[j].stream,clips[j].stream_bytes
                shared=true
                break
            }
        }
        if shared {continue}
        h:=stream_load(Stream_Header,data,0)
        first:=head_bytes
        head_bytes+=stream_table_end(h,true)
        segments+=int(h.segments)
        for s in 0..<int(h.segments) {
            seg:=stream_row(data,h,s)
            next:=stream_row(data,h,s+1).start if s+1<int(h.segments) else h.count
            count:=int(next-seg.start)
            head_bytes+=int(seg.samples-seg.bits)+(min(count,2)*int(seg.stride)+7)/8
            counts:[Segment_Tier]int
            for k in 0..<count {counts[sample_tier(k,count-1)]+=1}
            for t in 0..<int(strip_tier) {
                bytes:=(counts[Segment_Tier(t+1)]*int(seg.stride)+7)/8
                sizes[t]+=bytes
                largest=max(largest,bytes)
            }
        }
        if head_bytes>int(max(u32)) {return nil,.Invalid}
        clip.stream,clip.stream_bytes=u32(first),u32(head_bytes-first)
    }
    if slots>int(max(u32)) || slots>max(int)/(largest+STREAM_PADDING) {return nil,.Invalid}
    if segments==0 {return nil,.None}
    capacity:=min(slots,segments*int(strip_tier))
    db,alloc:=new(Segment_Database,a)
    if alloc!=nil {return nil,.Out_Of_Memory}
    db.tier,db.slot_bytes,db.bulk_bytes=strip_tier,largest+STREAM_PADDING,sizes[0]+sizes[1]+sizes[2]
    heads:[]u8
    published:=false
    defer {if !published {database_destroy(db,a);delete(heads,a)}}
    if db.segments,e=make([]Database_Segment,segments,a);e!=nil {return nil,.Out_Of_Memory}
    if db.slots,e=make([]^Segment_Page,capacity,a);e!=nil {return nil,.Out_Of_Memory}
    if db.cache,e=make([]u8,capacity*db.slot_bytes,a);e!=nil {return nil,.Out_Of_Memory}
    if heads,e=make([]u8,head_bytes+STREAM_PADDING,a);e!=nil {return nil,.Out_Of_Memory}
    if bulk,e=make([]u8,db.bulk_bytes,a);e!=nil {return nil,.Out_Of_Memory}
    offsets:=[3]int{0,sizes[0],sizes[0]+sizes[1]}
    id,written:=0,0
    for clip,i in clips {
        if clip.stream_bytes==0 {continue}
        for &track in lib.tracks[clip.first_track:][:clip.track_count] {
            if track.encoding==.Sampled {track.first=clip.stream}
        }
        if int(clip.stream)<written {continue}
        src:=clip_stream(lib,lib.clips[i])
        dst:=heads[clip.stream:][:clip.stream_bytes]
        written+=len(dst)
        h:=stream_load(Stream_Header,src,0)
        at:=stream_table_end(h,true)
        copy(dst[:h.table],src)
        database_store(dst,0,clip.stream_bytes)
        for s in 0..<int(h.segments) {
            row:=int(h.table)+s*size_of(Stream_Segment)
            seg:=stream_row(src,h,s)
            next:=stream_row(src,h,s+1).start if s+1<int(h.segments) else h.count
            source,stride:=int(seg.samples)*8,int(seg.stride)
            n:=copy(dst[at:],src[seg.bits:seg.samples])
            seg.bits,seg.samples=u32(at),u32(id)
            database_store(dst,row,seg)
            at+=n
            entry:=&db.segments[id]
            entry.samples,entry.count=at,int(next-seg.start)
            id+=1
            used:[Segment_Tier]int
            for k in 0..<entry.count {
                tier:=sample_tier(k,entry.count-1)
                if tier>strip_tier {continue}
                output:=dst[at:] if tier==.Endpoints else bulk[offsets[int(tier)-1]:]
                copy_sample(output,used[tier],src,source+k*stride,stride)
                used[tier]+=stride
            }
            at+=(used[.Endpoints]+7)/8
            for &page,t in entry.pages[:int(strip_tier)] {
                page.offset,page.size=offsets[t],(used[Segment_Tier(t+1)]+7)/8
                offsets[t]+=page.size
                page.hash=base.hash64(bulk[page.offset:offsets[t]])
            }
        }
    }
    copy(lib.clips,clips)
    delete(lib.streams,a)
    lib.streams,lib.stream_bytes,lib.database=heads,head_bytes,db
    published=true
    return bulk,.None
}

// The global segment at a time, for prefetch. A clip with no animated tracks
// needs no pages. Adjacent segments never depend on one another's pages.
segment_at :: proc "contextless" (lib:^Library,clip:Clip,time:f32) -> int {
    if lib==nil || lib.database==nil || !clip_valid(lib,clip) {return -1}
    data:=clip_stream(lib,lib.clips[clip-1])
    if len(data)<STREAM_HEADER {return -1}
    h:=stream_load(Stream_Header,data,0)
    if h.segments==0 || stream_table_end(h,true)>len(data) {return -1}
    k,amount:=stream_position(h,time)
    seg:=stream_segment(data,h,k+int(amount==1),true)
    return int(seg.samples) if int(seg.samples)<len(lib.database.segments) else -1
}

@(private)
database_page :: proc "contextless" (db:^Segment_Database,id:int,tier:Segment_Tier) -> ^Segment_Page {
    if db==nil || id<0 || id>=len(db.segments) || tier<.Quarter || tier>.Full || tier>db.tier {return nil}
    return &db.segments[id].pages[int(tier)-1]
}

segment_page :: proc "contextless" (db:^Segment_Database,id:int,tier:Segment_Tier) -> (offset,size:int) {
    page:=database_page(db,id,tier)
    if page==nil {return}
    return page.offset,page.size
}

// Zero-based cache slot, or -1 if absent.
segment_slot :: proc "contextless" (db:^Segment_Database,id:int,tier:Segment_Tier) -> int {
    page:=database_page(db,id,tier)
    return page.slot-1 if page!=nil else -1
}

// The owner changes slots between sampling jobs. Eviction and lookup are
// constant time. Loading hashes and copies just the requested page.
segment_evict :: proc "contextless" (db:^Segment_Database,slot:int) -> bool {
    if db==nil || slot<0 || slot>=len(db.slots) {return false}
    if page:=db.slots[slot];page!=nil {
        db.loaded_bytes-=page.size
        page.slot,db.slots[slot]=0,nil
    }
    return true
}

segment_load :: proc(db:^Segment_Database,id:int,tier:Segment_Tier,slot:int,data:[]u8) -> bool {
    page:=database_page(db,id,tier)
    if page==nil || slot<0 || slot>=len(db.slots) || page.size==0 ||
       len(data)!=page.size || base.hash64(data)!=page.hash {return false}
    segment_evict(db,slot)
    if page.slot!=0 {segment_evict(db,page.slot-1)}
    copy(db.cache[slot*db.slot_bytes:],data)
    page.slot,db.slots[slot]=slot+1,page
    db.loaded_bytes+=page.size
    return true
}
