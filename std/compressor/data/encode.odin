package data

import "base:intrinsics"
import "base:runtime"
import "core:mem"

@(private="file") HASH_BITS :: 22
@(private="file") FAST_BITS :: 15
// Indexing a block in advance must not overwrite any link in its lookback window.
@(private="file") CHAIN_SIZE :: WINDOW+1+BLOCK_BYTES
#assert((WINDOW+1)%BLOCK_BYTES==0)
@(private="file") SEARCH_LENGTH :: 96
@(private="file") MATCH_TAIL :: 8
#assert(SEARCH_LENGTH+MATCH_TAIL<128)
#assert(SEARCH_LENGTH-MATCH_TAIL>=MATCH_ESCAPE)
@(private) COST_UNIT :: 16

@(private)
Sequence :: bit_field u64 {
    literals:u32 | 18,
    length:u32   | 18,
    distance:u32 | 28,
}

@(private="file")
Path :: struct {
    length,literals:u32,
    reps:Offsets,
}

// A pending literal run carries its own predictor until a match ends it.
// A cheaper match reaching the same position need not win the next tag.
@(private="file")
Arrival :: struct {
    cost:u32,
    literals:u32,
    reps:Offsets,
}

@(private="file")
ARRIVALS :: 3

// Short matches reach at most SEARCH_LENGTH ahead. Longer ones end the
// search at once and jump to their final endpoints, all in distinct slots.
@(private="file")
Frontier :: struct {
    costs:[]u32,
    offsets:[ALL_CLASSES]u16,
    small:[LITERAL_ESCAPE+1][SEARCH_LENGTH+1]u16,
    paths:[128]Path,
}

@(private)
Encode_Work :: struct {
    head:[]u32,
    far_table:[]u32,
    far_match:[]u32,
    far_shift:uint,
    hash_shift:uint,
    origin:int,
    previous,long_previous:[]u32,
    decisions:[]Sequence,
    sequences:[]Sequence,
    sequence_count:int,
    scratch,transformed:[]u8,
    tags,offsets,literals,delta,length_extra,offset_bits,packed,filtered:[]u8,
    huff:Huff_Work,
    offset_counts:[]u16,
}

@(private)
Match :: struct {length,distance:int}

@(private="file")
hash_bits :: #force_inline proc "contextless" (size:int,profile:Profile) -> int {
    if profile==.Balanced {return clamp(high_bit(size)+1,6,19)}
    // More buckets pay for themselves when the heads span several blocks.
    if profile==.Fast {return clamp(high_bit(size-1),5,FAST_BITS+int(size>BLOCK_BYTES))}
    return clamp(high_bit(size),6,HASH_BITS)
}

@(private="file")
index_words :: #force_inline proc "contextless" (size:int,profile:Profile) -> int {
    count:=1<<uint(hash_bits(size,profile))
    if profile==.Balanced {return count+count/2}
    return count*2 if size>65536 else count
}

@(private)
encode_memory :: proc(w:^Encode_Work,size:int,profile:Profile,a:runtime.Allocator) -> Error {
    n:=1<<uint(max(6,high_bit(min(size,BLOCK_BYTES)-1)+1))
    need:=5*n+24
    if len(w.scratch)<need {
        buf,err:=mem.alloc_bytes_non_zeroed(need,16,a)
        if err!=nil || buf==nil {return .Out_Of_Memory}
        delete(w.scratch,a)
        w.scratch=buf
    }
    buf:=w.scratch
    w.filtered=buf[:n]
    w.literals=buf[n:2*n+16]
    buf=buf[2*n+16:]
    w.packed=buf[:n]
    w.tags=buf[n:][:n/3]
    w.offsets=buf[n+n/3:][:n/3]
    w.length_extra=buf[n+2*(n/3):2*n]
    w.offset_bits=buf[2*n:3*n+8]
    w.delta=w.offset_bits
    grow_scratch(&w.head,index_words(size,profile),a) or_return
    if profile==.Fast {return .None}
    grow_scratch(&w.sequences,n/MIN_MATCH+1,a) or_return
    grow_scratch(&w.offset_counts,min(size,WINDOW+1),a) or_return
    if profile==.Ultra {
        if size>WINDOW+1 {
            grow_scratch(&w.far_table,far_entries(size),a) or_return
            grow_scratch(&w.far_match,BLOCK_BYTES,a) or_return
        }
        entries:=(size+1)/2 if size<=65536 else min(size,CHAIN_SIZE)
        grow_scratch(&w.previous,entries,a) or_return
        grow_scratch(&w.long_previous,entries,a) or_return
        grow_scratch(&w.decisions,min(size,BLOCK_BYTES)+1,a) or_return
    }
    return .None
}

@(private)
grow_scratch :: proc(buf:^[]$T,count:int,a:runtime.Allocator) -> Error {
    if len(buf^)>=count {return .None}
    next,error:=make([]T,count,a)
    if error!=nil {return .Out_Of_Memory}
    delete(buf^,a)
    buf^=next
    return .None
}

@(private)
index_begin :: proc "contextless" (w:^Encode_Work,size:int,profile:Profile) {
    w.origin=0
    w.far_shift=0
    if size>WINDOW+1 && profile==.Ultra {
        slots:=far_entries(size)
        intrinsics.mem_zero(raw_data(w.far_table),slots*size_of(u32))
        w.far_shift=uint(32-high_bit(slots))
    }
    w.hash_shift=uint(32-hash_bits(size,profile))
    intrinsics.mem_zero(raw_data(w.head),index_words(size,profile)*size_of(u32))
}

@(private)
encode_block :: proc "contextless" (w:^Encode_Work,profile:Profile,src:[]u8,first:int,
    dst:[]u8) -> int {
    if len(src)-first<MIN_MATCH {return 0}
    streams:Entropy_Streams
    if profile==.Fast {
        if prefers_long_keys(src[first:]) {streams=parse_fast(w,src,first,true)}
        else {streams=parse_fast(w,src,first,false)}
    } else if profile==.Balanced {
        parse_balanced(w,src,first)
        streams=build_symbols(w,src,first,counted=true)
    } else {
        if len(src)<=65536 {return encode_ultra(w,src,first,dst,u16)}
        return encode_ultra(w,src,first,dst,u32)
    }
    return write_entropy(w,&streams,dst,src,first,profile)
}

// The final indexed position has at least three bytes left, so its one-based
// index fits in sixteen bits for the entire 64 KiB range.
@(private="file")
encode_ultra :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int,dst:[]u8,$T:typeid) -> int {
    index_block(w,src,first,T)
    if w.far_shift!=0 {index_far(w,src,first)}
    parse_greedy(w,src,first,T)
    streams:=build_symbols(w,src,first)
    required:int
    size:=write_entropy(w,&streams,dst,src,first,.Ultra,required=&required)
    // A filter far behind the current block after the greedy parse rarely catches up.
    if required>len(dst)+len(dst)/8 {return 0}
    // Reserve the last price update for short blocks.
    for pass in 0..<3 {
        delta:=size>0 && dst[0]&3==u8(Block_Mode.Delta)
        if pass>0 && delta {
            literal_deltas(w,src,first,w.sequence_count,streams.literals,streams.pitch)
        }
        prices:=symbol_prices(w,&streams,delta)
        parse_optimal(w,src,first,&prices,&streams.dictionary,delta,streams.pitch,T)
        streams=build_symbols(w,src,first)
        limit:=size if size>0 else len(dst)
        n:=write_entropy(w,&streams,dst[:limit],src,first,.Ultra,true)
        if n==0 {break}
        size=n
        if len(src)-first>16384 && (pass!=0 || n>=(len(src)-first)/8) {break}
        if limit-n<max(1,n/256) || w.sequence_count<32 {break}
    }
    return size
}

@(private="file")
index_block :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int,$T:typeid) #no_bounds_check {
    // Heads and links stay absolute. The ring wraps exactly at a block boundary.
    if first-w.origin==CHAIN_SIZE {w.origin=first}
    head:=cast([^]T)raw_data(w.head)
    short:=cast([^]T)raw_data(w.previous)
    long:=cast([^]T)raw_data(w.long_previous)
    base:=u32(1)<<(32-w.hash_shift)
    // On large inputs, filter the links before the search would have to
    // follow a chain of unrelated prefixes all the way across the window.
    if base>=2*BLOCK_BYTES {
        for at in first..=len(src)-MIN_MATCH {
            short[at-w.origin]=T(row_link(w,hash_at(src,at,0),at,0))
        }
        for at in first..=len(src)-8 {
            long[at-w.origin]=T(row_link(w,hash64(read64(&src[at]),0),at,base))
        }
        return
    }
    for at in first..=len(src)-MIN_MATCH {
        h:=hash_at(src,at,w.hash_shift)
        short[at-w.origin]=head[h]
        head[h]=T(at+1)
    }
    for at in first..=len(src)-8 {
        word:=u64(intrinsics.unaligned_load((^u64le)(&src[at])))
        h:=hash64(word,w.hash_shift)+base
        long[at-w.origin]=head[h]
        head[h]=T(at+1)
    }
}

@(private="file")
hash_at :: #force_inline proc "contextless" (src:[]u8,at:int,shift:uint) -> u32 {
    word:u32
    if at+4<=len(src) {
        word=u32(intrinsics.unaligned_load((^u32le)(&src[at])))
    } else {
        word=u32(src[at])|u32(src[at+1])<<8|u32(src[at+2])<<16
    }
    return hash32(word&0xffffff,shift)
}

@(private)
match_end :: #force_inline proc "contextless" (src:[]u8,
    left,right,start,limit:int) -> int #no_bounds_check {
    n:=start
    for n+8<=limit {
        a:=intrinsics.unaligned_load((^u64le)(&src[left+n]))
        b:=intrinsics.unaligned_load((^u64le)(&src[right+n]))
        if a!=b {return n+int(intrinsics.count_trailing_zeros(u64(a~b)))/8}
        n+=8
    }
    for n<limit && src[left+n]==src[right+n] {n+=1}
    return n
}

@(private="file")
Chain :: struct($T:typeid) {
    links:[^]T,
    next,remaining,origin:int,
}

@(private="file")
chain_begin :: #force_inline proc "contextless" (words:[]u32,at,depth,origin:int,
    $T:typeid) -> Chain(T) {
    links:=cast([^]T)raw_data(words)
    return {links,int(links[at-origin])-1,depth,origin}
}

@(private="file")
chain_match :: #force_inline proc "contextless" (chain:^Chain($T),src:[]u8,
    at,best,limit:int,skip:=0,
) -> Match #no_bounds_check {
    for chain.remaining>0 {
        from:=chain.next-skip
        distance:=at-from
        if from<0 || distance>WINDOW {break}
        index:=chain.next-chain.origin
        chain.next=int(chain.links[index if index>=0 else index+CHAIN_SIZE])-1
        chain.remaining-=1
        if best>=3 {
            a:=intrinsics.unaligned_load((^u32)(&src[from+best-3]))
            b:=intrinsics.unaligned_load((^u32)(&src[at+best-3]))
            if a!=b {continue}
        } else if src[from+best]!=src[at+best] {continue}
        n:=match_end(src,from,at,0,limit)
        if n>best {return {n,distance}}
    }
    return {}
}

@(private="file")
emit :: #force_inline proc "contextless" (w:^Encode_Work,literals:int,m:Match) {
    w.sequences[w.sequence_count]={
        literals=u32(literals),length=u32(m.length),distance=u32(m.distance),
    }
    w.sequence_count+=1
}

@(private="file")
fast_index :: #force_inline proc "contextless" (head:[^]$T,hash:u32,at:int) -> int {
    previous:=head[hash]
    head[hash]=T(at)
    return int(previous)
}

@(private="file")
hash32 :: #force_inline proc "contextless" (word:u32,shift:uint) -> u32 {
    return (word*0x9e3779b1)>>shift
}

@(private)
hash64 :: #force_inline proc "contextless" (word:u64,shift:uint) -> u32 {
    return u32((word*0x9e3779b97f4a7c15)>>(shift+32))
}

@(private="file")
fast_hash :: #force_inline proc "contextless" (v:u64,shift:uint,$PLAIN:bool) -> u32 {
    when PLAIN {return hash64(v&0xffffffffff,shift)}
    else {return hash32(u32(v),shift)}
}

@(private="file")
parse_fast :: proc "contextless" (w:^Encode_Work,src:[]u8,
    first:int,$PLAIN:bool) -> Entropy_Streams {
    // Above 64 KiB only two table sizes are possible. Keep the shift
    // constant in both probe loops, including the first block of a long frame.
    SHIFT :: 32-FAST_BITS
    if len(src)<=65536 {return fast_scan(w,src,first,u16,PLAIN,0)}
    if w.hash_shift==SHIFT {return fast_scan(w,src,first,u32,PLAIN,SHIFT)}
    return fast_scan(w,src,first,u32,PLAIN,SHIFT-1)
}

// Each probe and its neighbor have eight available bytes. The table contains
// only earlier positions, with two-byte entries only for a single 64 KiB range.
@(private="file")
fast_scan :: #force_no_inline proc "contextless" (w:^Encode_Work,src:[]u8,
    first:int,$T:typeid,$PLAIN:bool,$HASH_SHIFT:uint) -> Entropy_Streams #no_bounds_check {
    head:=cast([^]T)raw_data(w.head)
    writer:=symbol_writer(w,first)
    start,at:=first,max(first,1)
    rep:=1
    shift:=w.hash_shift when T==u16 else HASH_SHIFT
    last:=len(src)-9
    SHIFT :: 24 when PLAIN else 32
    MODE :: Offset_Mode.Direct when PLAIN else Offset_Mode.Learn
    for at<=last {
        word:=u64(intrinsics.unaligned_load((^u64le)(&src[at])))
        h:=hash64(word,shift)+(u32(1)<<(32-shift))
        long:=fast_index(head,h,at)
        short:=fast_index(head,fast_hash(word,shift,PLAIN),at)
        next:=fast_index(head,fast_hash(word>>8,shift,PLAIN),at+1)
        repeated:=u64(intrinsics.unaligned_load((^u64le)(&src[at-rep])))~word
        diff:=u64(intrinsics.unaligned_load((^u64le)(&src[short])))~word
        second:=u64(intrinsics.unaligned_load((^u64le)(&src[next])))~
            u64(intrinsics.unaligned_load((^u64le)(&src[at+1])))
        from:=short
        if u64(intrinsics.unaligned_load((^u64le)(&src[long])))==word && at-long<=WINDOW {
            from,diff=long,0
        } else if diff<<16!=0 && second<<16==0 {
            at+=1
            from,diff=next,second
        } else if !PLAIN && u32(repeated)==0 {
            from,diff=at-rep,repeated
        } else if diff<<SHIFT!=0 {
            if second<<SHIFT!=0 {
                at+=2+min((at-start)>>4,15)
                continue
            }
            at+=1
            from,diff=next,second
        }
        if at-from>WINDOW {at+=2;continue}
        n:=int(intrinsics.count_trailing_zeros(diff))>>3
        if n==8 {n=match_end(src,from,at,8,len(src)-at)}
        end:=at+n
        for at>start && from>0 && src[at-1]==src[from-1] {at-=1;from-=1}
        rep=at-from
        symbol_write(w,&writer,src,at-start,end-at,u32(rep),MODE)
        if end<=last {
            // Fast matches cover at least four bytes. The last complete word
            // preserves record alignment and one load supplies all three keys.
            seed:=read64(&src[end-4])
            when !PLAIN {fast_index(head,hash64(seed,shift)+(u32(1)<<(32-shift)),end-4)}
            fast_index(head,fast_hash(seed>>16,shift,PLAIN),end-2)
            fast_index(head,fast_hash(seed>>24,shift,PLAIN),end-1)
        }
        start,at=end,end
    }
    return symbol_finish(w,&writer,src)
}

@(private="file")
Row :: #simd[4]u32

// Four entries per row, each with an eight-bit fingerprint above a rolling
// 24-bit position. A hit still requires a window check and a byte comparison.
@(private="file")
row_insert :: #force_inline proc "contextless" (w:^Encode_Work,
    mix:u32,at:int,base:u32=0) -> (Row,u32) #no_bounds_check {
    bucket:=base+((mix>>w.hash_shift)&~u32(3))
    tag:=mix<<24
    entry:=(^Row)(&w.head[bucket])
    prev:=intrinsics.unaligned_load(entry)
    next:=intrinsics.simd_shuffle(Row(tag|(u32(at)&0xffffff)),prev,0,4,5,6)
    intrinsics.unaligned_store(entry,next)
    cmp:=intrinsics.simd_lanes_eq(prev&0xff000000,Row(tag))
    return prev,intrinsics.simd_reduce_add_ordered(cmp&Row{1,2,4,8})
}

@(private="file")
row_link :: #force_inline proc "contextless" (w:^Encode_Work,mix:u32,at:int,base:u32) -> u32 {
    row,hits:=row_insert(w,mix,at,base)
    if hits==0 {return 0}
    i:=intrinsics.count_trailing_zeros(hits)
    distance:=(u32(at)-intrinsics.simd_extract(row,uint(i)))&0xffffff
    if distance==0 || distance>u32(min(at,WINDOW)) {return 0}
    return u32(at)+1-distance
}

// Positions with identical four-byte prefixes often have unrelated continuations.
// An independent eight-byte index reaches past those collisions in the row.
@(private="file")
long_insert :: #force_inline proc "contextless" (w:^Encode_Work,
    src:[]u8,at:int) -> int #no_bounds_check {
    word:=u64(intrinsics.unaligned_load((^u64le)(&src[at])))
    index:=(u32(1)<<(32-w.hash_shift))+hash64(word,w.hash_shift+1)
    return fast_index(raw_data(w.head),index,at)
}

// Recent offsets were tried first. Only a longer explicit match can improve their score.
@(private="file")
balanced_price :: #force_inline proc "contextless" (w:^Encode_Work,n,d:int) -> int {
    width:=high_bit(d)-2*int(d&3==0)-2*int(d&15==0)
    return 6*n-15-(0 if w.offset_counts[d]>=2 else width)
}

@(private="file")
balanced_match :: #force_inline proc "contextless" (w:^Encode_Work,src:[]u8,at:int,
    reps:Offsets,common:[2]u32) -> (m:Match,score:int) #no_bounds_check {
    word:=u32(intrinsics.unaligned_load((^u32le)(&src[at])))
    row,candidates:=row_insert(w,hash32(word,0),at)
    limit:=min(len(src)-at,SEARCH_LENGTH)
    from8:=long_insert(w,src,at) if limit>=8 else at
    #unroll for distance in ([5]u32{reps[0],reps[1],reps[2],common[0],common[1]}) {
        r:=int(distance)
        if at<r {continue}
        prefix:=u32(intrinsics.unaligned_load((^u32le)(&src[at-r])))
        if (prefix~word)&0xffffff!=0 {continue}
        n:=match_end(src,at-r,at,3,limit)
        if n>m.length {m,score={n,r},6*n-6}
        if n==limit {return}
    }
    if from8<at && at-from8<=WINDOW && read64(&src[from8])==read64(&src[at]) {
        n:=match_end(src,from8,at,8,limit)
        price:=balanced_price(w,n,at-from8)
        if price>score {m,score={n,at-from8},price}
        if n==limit {return}
    }
    best:=max(3,m.length)
    for candidates!=0 && best<limit {
        index:=intrinsics.count_trailing_zeros(candidates)
        candidates&=candidates-1
        distance:=int((u32(at)-intrinsics.simd_extract(row,uint(index)))&0xffffff)
        if distance==0 || distance>min(at,WINDOW) {continue}
        from:=at-distance
        if src[from+best]!=src[at+best] {continue}
        n:=match_end(src,from,at,0,limit)
        if n>best {
            price:=balanced_price(w,n,distance)
            if price>score {m,score={n,distance},price}
            best=n
        }
    }
    return
}

@(private="file")
parse_balanced :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int) #no_bounds_check {
    w.sequence_count=0
    reps:=INITIAL_OFFSETS
    at,start:=first,first
    // Short record strides and longer row strides compete in separate buckets.
    common:=[2]u32{16,512}
    freq:[2]u16
    last:=len(src)-4
    for at<=last {
        m,score:=balanced_match(w,src,at,reps,common)
        if m.length==0 {
            at+=1+min((at-start)>>6,15)
            continue
        }
        indexed:=at+1
        if m.length<64 {
            for probe in at+1..=min(last,at+2) {
                next,price:=balanced_match(w,src,probe,reps,common)
                indexed+=1
                if price>score+5*(probe-at) {at,m,score=probe,next,price}
            }
        }
        end:=at+m.length
        if m.length==SEARCH_LENGTH {
            end=at+match_end(src,at-m.distance,at,m.length,len(src)-at)
        }
        for at>start && at>m.distance && src[at-1]==src[at-m.distance-1] {at-=1}
        emit(w,at-start,{end-at,m.distance})
        distance:=u32(m.distance)
        w.offset_counts[distance]+=1
        bucket:=int(distance>=256)
        if w.offset_counts[distance]>freq[bucket] {
            common[bucket],freq[bucket]=distance,w.offset_counts[distance]
        }
        reps=offset_push(reps,offset_code(reps,distance),distance)
        for i in max(indexed,end-32)..<min(end,last-3) {long_insert(w,src,i)}
        for i in max(indexed,end-24)..<min(end,last+1) {
            row_insert(w,hash32(read32(&src[i]),0),i)
        }
        start,at=end,end
    }
}

@(private="file")
greedy_match :: proc "contextless" (w:^Encode_Work,src:[]u8,at:int,
    reps:Offsets,$T:typeid) -> Match #no_bounds_check {
    limit:=min(SEARCH_LENGTH,len(src)-at)
    m:Match
    length:=MIN_MATCH-1
    chain:=chain_begin(w.previous,at,12,w.origin,T)
    if chain.next<0 {return {}}
    for length<limit {
        match:=chain_match(&chain,src,at,length,limit)
        if match.length==0 {break}
        m,length=match,match.length
    }
    score:=match_score(m,reps)
    if score<=0 {m={};score=0}
    for distance in reps {
        if int(distance)>at {continue}
        rep:=int(distance)
        n:=match_end(src,at-rep,at,0,limit)
        candidate:=Match{n,rep}
        if n<MIN_MATCH {continue}
        candidate_score:=7*n-7
        if candidate_score>=score {
            m,score=candidate,candidate_score
        }
    }
    return m
}

@(private="file")
match_score :: #force_inline proc "contextless" (m:Match,reps:Offsets) -> int {
    if m.length==0 {return 0}
    slot:=offset_code(reps,u32(m.distance))
    return 7*m.length-12-offset_width(slot)
}

@(private="file")
parse_greedy :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int,$T:typeid) #no_bounds_check {
    w.sequence_count=0
    start,at:=first,first
    reps:=INITIAL_OFFSETS
    last:=len(src)-MIN_MATCH
    for at<=last {
        m:=greedy_match(w,src,at,reps,T)
        if m.length==0 {at+=1;continue}
        if at<last && m.length<32 {
            next:=greedy_match(w,src,at+1,reps,T)
            if match_score(next,reps)>match_score(m,reps)+7 {at+=1;continue}
        }
        if m.length==SEARCH_LENGTH {m.length=match_end(src,at-m.distance,at,m.length,len(src)-at)}
        emit(w,at-start,m)
        distance:=u32(m.distance)
        reps=offset_push(reps,offset_code(reps,distance),distance)
        start=at+m.length
        at=start
    }
}

@(private)
log_cost :: #force_inline proc "contextless" (n:int) -> int {
    bit:=high_bit(n)
    x:=((n<<8)>>uint(bit))-256
    return bit*COST_UNIT+((x*(352-x*3/8)+2048)>>12)
}

@(private="file")
symbol_prices :: proc "contextless" (w:^Encode_Work,encoded:^Entropy_Streams,
    delta:bool) -> Symbol_Cost {
    literal_bytes,length_bytes:=encoded.literals,encoded.length_bytes
    streams:=[Stream][]u8{
        .Tag=w.tags[:w.sequence_count],
        .Length=w.length_extra[:length_bytes],
        .Offset=w.offsets[:w.sequence_count],
        .Literal=w.delta[:literal_bytes] if delta else w.literals[:literal_bytes],
    }
    result:Symbol_Cost
    for stream in Stream {
        counts:[256]int
        for symbol in streams[stream] {counts[symbol]+=1}
        size:=len(streams[stream])
        total:=log_cost(2*(size+16))
        for count,i in counts {
            if stream==.Literal && count==0 {result[stream][i]=10*COST_UNIT;continue}
            price:=max(COST_UNIT/2,total-log_cost(count*2+1))
            if stream==.Length && size<96 {price=8*COST_UNIT}
            result[stream][i]=u16(min(11*COST_UNIT,price))
        }
        // Blend the emitted code lengths into the estimate. A rare symbol
        // should remain affordable if a new parse would shorten its code.
        wire:=encoded.packed[stream]
        if len(wire)>=size || len(wire)<2 || wire[0]==PARTITIONED {continue}
        if wire[0]==0 {wire=wire[1:]}
        weights:[256]u8
        ranks:[HUF_TABLELOG_MAX+1]u32
        _,n,log:=huf_read_stats(wire,&weights,&ranks)
        for weight,i in weights[:n] {
            if weight==0 {continue}
            actual:=u16((log+1-u32(weight))*COST_UNIT)
            result[stream][i]=(actual+result[stream][i]*7)/8
        }
    }
    return result
}

// A lane holds one bit per dictionary entry that can match at that byte.
// Candidates crossing the start or end of the group get the full prefix check.
@(private="file")
Dictionary_Probes :: struct {start:int,masks:[2]Bytes16}

@(private="file")
dictionary_hits :: #force_inline proc "contextless" (group:^Dictionary_Probes,src:[]u8,
    at:int,dict:^Offset_Dictionary) -> u32 #no_bounds_check {
    count:=min(16,dict.count)
    if count==0 || at>len(src)-16 {return (u32(1)<<uint(count))-1}
    if at-group.start>=16 {
        group.start=at
        group.masks={}
        x:=intrinsics.unaligned_load((^Bytes16)(&src[at]))
        for distance,j in dict.distances[:count] {
            from:=at-int(distance)
            if from<=-16 {continue}
            bit:=Bytes16(u8(1)<<uint(j&7))
            if from>=0 {
                y:=intrinsics.unaligned_load((^Bytes16)(&src[from]))
                eq:=intrinsics.simd_lanes_eq(x,y)
                bit&=eq&intrinsics.simd_shuffle(eq,Bytes16(255),
                    1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16)
            }
            group.masks[j>>3]|=bit
        }
    }
    lane:=uint(at-group.start)
    return u32(intrinsics.simd_extract(group.masks[0],lane))|
           u32(intrinsics.simd_extract(group.masks[1],lane))<<8
}

@(private="file")
parse_optimal :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int,
    prices:^Symbol_Cost,dict:^Offset_Dictionary,delta:bool,pitch:int,$T:typeid) #no_bounds_check {
    dictionary_index(dict,true)
    defer dictionary_index(dict,false)
    extent:=len(src)-first
    // The four symbol buffers are idle between estimating prices and writing
    // the selected path. Only the filtered input at the front stays live.
    ptr:=cast([^]u32)raw_data(w.scratch[len(w.filtered):])
    f:=Frontier{costs=ptr[:extent+1]}
    for &c in f.costs {c=max(u32)}
    for &v,s in f.offsets {
        v=prices[.Offset][s]+u16(COST_UNIT*offset_width(s))
    }
    for &line,l in f.small {
        for &v,k in line[MIN_MATCH:] {
            n:=k+MIN_MATCH
            v=prices[.Tag][l<<5|match_code(n)]
            if n>=MATCH_ESCAPE {v+=prices[.Length][n-MATCH_ESCAPE]}
        }
    }
    f.costs[0]=0
    f.paths[0].reps=INITIAL_OFFSETS
    last:=len(src)-MIN_MATCH
    candidates:[ARRIVALS]Arrival
    for &c in candidates {c.cost=max(u32)}
    short:=cast([^]T)raw_data(w.previous)
    end:=extent
    probes:=Dictionary_Probes{start=-16}
    for at:=first;at<=len(src); {
        i:=at-first
        path:=f.paths[i&127]
        candidates[0]={f.costs[i],0,path.reps}
        if f.costs[i]!=max(u32) {
            w.decisions[i]={literals=path.literals,length=path.length,distance=path.reps[0]}
        }
        cheapest:=max(u32)
        #unroll for c in candidates {cheapest=min(cheapest,c.cost)}
        if at==len(src) {
            for c in candidates {
                if c.cost==cheapest {end=i-int(c.literals);break}
            }
            break
        }
        #unroll for j in 0..<ARRIVALS {
            if candidates[j].cost>cheapest+5*COST_UNIT {candidates[j].cost=max(u32)}
        }
        limit:=min(len(src)-at,SEARCH_LENGTH)
        priced:[ARRIVALS]Priced_Match
        best:=MIN_MATCH-1
        if at<=last && short[at-w.origin]!=0 {
            word:=u32(src[at])|u32(src[at+1])<<8|u32(src[at+2])<<16
            REPEATS :: len(Offsets)*ARRIVALS
            hits:=dictionary_hits(&probes,src,at,dict)
            for index:=0;index<REPEATS || hits!=0;index+=1 {
                distance:u32
                if index<REPEATS {
                    j,k:=index/len(Offsets),index%len(Offsets)
                    c:=candidates[j]
                    if c.cost==max(u32) {index+=len(Offsets)-1;continue}
                    distance=c.reps[k]
                    if j>0 && candidates[0].cost!=max(u32) &&
                       distance==candidates[0].reps[k] {continue}
                } else {
                    distance=dict.distances[intrinsics.count_trailing_zeros(hits)]
                    hits&=hits-1
                }
                if int(distance)>at {continue}
                rep:=int(distance)
                prefix:=u32(intrinsics.unaligned_load((^u32le)(&src[at-rep])))
                if prefix&0xffffff!=word {continue}
                // After a long hit, probe the byte that would extend it first.
                if best>=8 && src[at+best]!=src[at-rep+best] {continue}
                n:=match_end(src,at-rep,at,3,limit)
                span:=offer(&f,src,first,at,Match{n,rep},limit,prices,dict,&priced,&candidates)
                best=max(best,span)
                if best>=limit {break}
            }
            for k in 0..<3 {
                if best>=limit || k!=0 && at>len(src)-8 {break}
                // Once eight bytes match, longer candidates share the long key.
                interior:=k==0 || first==0 && k==1
                if interior && best>=8 {continue}
                // A common eight-byte prefix can fill a chain. Search an
                // interior key covering the first byte that failed instead.
                skip:=best-7 if k==2 else 0
                if skip<1 && k==2 {break}
                links:=w.previous if k==0 else w.long_previous
                depth:=20 if k==0 else 24
                chain:=chain_begin(links,at+skip,depth,w.origin,T)
                for best<limit {
                    m:=chain_match(&chain,src,at,best,limit,skip)
                    if m.length==0 {break}
                    best=offer(&f,src,first,at,m,limit,prices,dict,&priced,&candidates)
                    if interior && best>=8 {break}
                }
            }
        }
        if len(src)>WINDOW+1 && best<limit && i<extent {
            distance:=int(w.far_match[i])
            if distance!=0 {
                n:=match_end(src,at-distance,at,8,limit)
                if n>best {
                    best=offer(&f,src,first,at,{n,distance},limit,prices,dict,&priced,&candidates)
                }
            }
        }
        // Restart at the first endpoint offered by the long match.
        if best>=SEARCH_LENGTH {
            at+=best-MATCH_TAIL
            for &c in candidates {c.cost=max(u32)}
            continue
        }
        for j:=ARRIVALS-1;j>=0;j-=1 {
            c:=candidates[j]
            if c.cost==max(u32) {continue}
            symbol:=src[at]
            predictor:=pitch if pitch!=0 else int(c.reps[0])
            if delta && at>=predictor {symbol-=src[at-predictor]}
            c.cost+=u32(prices[.Literal][symbol])
            c.literals+=1
            next:=min(j+1,ARRIVALS-1)
            if j==next || c.cost<candidates[next].cost {candidates[next]=c}
            if j!=next {candidates[j].cost=max(u32)}
        }
        at+=1
    }

    w.sequence_count=0
    for at:=end;at>0; {
        seq:=w.decisions[at]
        w.sequences[w.sequence_count]=seq
        w.sequence_count+=1
        at-=int(seq.length+seq.literals)
    }
    for i in 0..<w.sequence_count/2 {
        j:=w.sequence_count-1-i
        w.sequences[i],w.sequences[j]=w.sequences[j],w.sequences[i]
    }
}

@(private="file")
extension_cost :: #force_inline proc "contextless" (n:int,prices:^Symbol_Cost) -> int {
    cost:=0
    rest:=n
    for rest>=128 {
        cost+=int(prices[.Length][u8(rest)|128])
        rest>>=7
    }
    return cost+int(prices[.Length][rest])
}

@(private="file")
Priced_Match :: struct {
    length:int,
    cost:u32,
}

@(private="file")
offer :: #force_inline proc "contextless" (f:^Frontier,src:[]u8,first,at:int,
    match:Match,limit:int,prices:^Symbol_Cost,dict:^Offset_Dictionary,
    prev:^[ARRIVALS]Priced_Match,candidates:^[ARRIVALS]Arrival) -> int #no_bounds_check {
    i:=at-first
    full:=match.length
    if full==limit && limit<len(src)-at {
        full=match_end(src,at-match.distance,at,limit,len(src)-at)
    }
    for path,j in candidates {
        if path.cost==max(u32) {continue}
        priced:=&prev[j]
        literals:=int(path.literals)
        l:=literal_code(literals)
        extra:=0
        if l==LITERAL_ESCAPE {extra=extension_cost(literals-LITERAL_ESCAPE,prices)}
        distance:=u32(match.distance)
        slot:=offset_code(path.reps,distance,dict)
        // Very short overlapping copies and distant matches cost more to replay.
        tax:=2+int(match.distance<16)+int(match.distance>=65536)
        price:=path.cost+u32(f.offsets[slot])+u32(extra+tax)
        // At a fixed position the tag and extension costs depend only on length.
        // A cheaper distance covering the same prefix already offered those paths.
        begin:=full-MATCH_TAIL if full>=SEARCH_LENGTH else MIN_MATCH
        if price>=priced.cost {
            if full<=priced.length {continue}
            begin=max(begin,priced.length+1)
        }
        if full>=priced.length {priced^={full,price}}
        reps:=offset_push(path.reps,slot,distance)
        if full<=SEARCH_LENGTH {
            for n:=begin;n<=full;n+=1 {
                cost:=price+u32(f.small[l][n])
                save_path(f,i,n,cost,path.literals,reps)
            }
        } else {
            // Every endpoint in a long match's tail uses the same escape tag.
            tag:=u32(prices[.Tag][l<<5|match_code(full)])
            for n:=begin;n<=full;n+=1 {
                cost:=price+tag+u32(extension_cost(n-MATCH_ESCAPE,prices))
                save_path(f,i,n,cost,path.literals,reps)
            }
        }
    }
    return full
}

@(private="file")
save_path :: #force_inline proc "contextless" (f:^Frontier,i,n:int,
    cost,literals:u32,reps:Offsets) #no_bounds_check {
    if cost<f.costs[i+n] {
        f.costs[i+n]=cost
        f.paths[(i+n)&127]={u32(n),literals,reps}
    }
}
