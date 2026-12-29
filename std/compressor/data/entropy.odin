package data

import "base:intrinsics"
import "core:mem"

@(private) MIN_HUFF :: 32
@(private) Offsets :: [3]u32
@(private) INITIAL_OFFSETS :: Offsets{1,4,8}
@(private) ALIGN_BITS :: 4
@(private) OFFSET_NORMAL :: 3+WINDOW_BITS
@(private) DICTIONARY_SIZE :: 32
@(private) OFFSET_DICT :: OFFSET_NORMAL+WINDOW_BITS-ALIGN_BITS
@(private) OFFSET_WORDS :: OFFSET_DICT+DICTIONARY_SIZE
@(private) OFFSET_CLASSES :: OFFSET_WORDS+WINDOW_BITS-2
@(private) ALL_CLASSES :: OFFSET_CLASSES+(1<<(FAR_BITS-WINDOW_BITS))-1
@(private) Offset_Dictionary :: struct {
    wide:bool,
    distances:[DICTIONARY_SIZE]u32,
    count:int,
    lookup:[]u16,
    words,vectors:int,
    stride:int,
    priority:bool,
}

// The scratch of a decode. What it decodes depends on nothing the scratch held before: it needs
// no zeroing.
Decode_Work :: struct {
    // Two codes cost at least three output bytes. Extensions cost at least
    // seven other bytes apiece. A full block leaves room for vector padding.
    symbols:[BLOCK_BYTES+BLOCK_BYTES/LITERAL_ESCAPE+32]u8,
    table:Huf_Table,
}

@(private)
Stream :: enum {Tag,Offset,Literal,Length}

@(private)
Symbol_Cost :: [Stream][256]u16

@(private)
LITERAL_ESCAPE :: 7

@(private)
MATCH_ESCAPE :: 31+MIN_MATCH

@(private)
literal_code :: #force_inline proc "contextless" (n:int) -> int {
    return min(n,LITERAL_ESCAPE)
}

@(private)
match_code :: #force_inline proc "contextless" (n:int) -> int {
    return min(n,MATCH_ESCAPE)-MIN_MATCH
}

@(private)
high_bit :: #force_inline proc "contextless" (n:int) -> int {
    return 31-int(intrinsics.count_leading_zeros(u32(n)))
}

// Dropping low zero bits also splits the histogram. Require half of the
// distances to be words, then half the words to be vectors before selecting that grid.
@(private="file")
count_alignment :: #force_inline proc "contextless" (dict:^Offset_Dictionary,d:u32) {
    word:=int(d&3==0)
    dict.words+=2*word-1
    dict.vectors+=2*int(d&15==0)-word
}

@(private="file")
alignment :: #force_inline proc "contextless" (d:u32,dict:^Offset_Dictionary) -> int {
    word:=2*int(d&3==0)*int(dict==nil || dict.words>=0)
    vector:=ALIGN_BITS*int(d&15==0)*int(dict==nil || dict.vectors>=0)
    return max(word,vector)
}

@(private="file")
offset_base :: #force_inline proc "contextless" (shift:int) -> int {
    return OFFSET_NORMAL if shift==ALIGN_BITS else OFFSET_WORDS if shift==2 else 3
}

@(private="file")
offset_shift :: #force_inline proc "contextless" (slot:int) -> int {
    if slot>=OFFSET_CLASSES {return 0}
    if slot>=OFFSET_WORDS {return 2}
    if slot>=OFFSET_NORMAL && slot<OFFSET_DICT {return ALIGN_BITS}
    return 0
}

@(private)
offset_code :: #force_inline proc "contextless" (reps:Offsets,distance:u32,
    dict:^Offset_Dictionary=nil) -> int {
    if dict!=nil && dict.priority && distance<=WINDOW && dict.lookup[distance]!=0 {
        return int(dict.lookup[distance])
    }
    if distance==reps[0] {return 0}
    if distance==reps[1] {return 1}
    if distance==reps[2] {return 2}
    if distance>WINDOW {return OFFSET_CLASSES-1+int(distance>>WINDOW_BITS)}
    if dict!=nil {
        key:=dict.lookup[distance]
        if key!=0 {return int(key)}
    }
    shift:=alignment(distance,dict)
    return offset_base(shift)+high_bit(int(distance>>uint(shift)))
}

@(private)
offset_width :: #force_inline proc "contextless" (slot:int) -> int {
    if slot>=OFFSET_CLASSES {return WINDOW_BITS}
    if slot<OFFSET_NORMAL {return max(0,slot-3)}
    if slot<OFFSET_DICT {return slot-OFFSET_NORMAL}
    return max(0,slot-OFFSET_WORDS)
}

@(private)
offset_push :: #force_inline proc "contextless" (reps:Offsets,slot:int,distance:u32) -> Offsets {
    return {
        distance,
        reps[0] if slot!=0 else reps[1],
        reps[1] if slot>1 else reps[2],
    }
}

@(private)
pack_simple :: proc "contextless" (w:^Huff_Work,src,dst:[]u8,saving:int) -> []u8 {
    if len(src)<MIN_HUFF {return src}
    if len(src)<96 {
        for b in src[1:] {if b!=src[0] {return src}}
        return src[:1]
    }
    log:=u32(9 if len(src)<4096 else 11)
    n,err:=huf_compress(w,src,dst,log)
    return dst[:n] if err==.None && n>0 && n<=len(src)-saving else src
}

@(private)
unpack_simple :: proc "contextless" (w:^Decode_Work,src,dst:[]u8) -> ([]u8,bool) {
    if len(src)==len(dst) {return src,true}
    if len(src)==0 || len(src)>len(dst) || len(dst)<MIN_HUFF {return nil,false}
    if len(src)==1 {
        value:=src[0]
        for &byte in dst {byte=value}
        return dst,true
    }
    return dst,huf_decompress(&w.table,src,dst)
}

@(private="file")
offset_dictionary :: proc "contextless" (w:^Encode_Work,counted:bool) -> (dict:Offset_Dictionary) {
    seqs:=w.sequences[:w.sequence_count]
    for s in seqs {
        if s.distance>WINDOW {dict.wide=true;continue}
        if !counted {w.offset_counts[s.distance]+=1}
        count_alignment(&dict,s.distance)
    }
    dict.lookup=w.offset_counts
    scores:[len(dict.distances)]int
    frequent:=0
    for s in seqs {
        if s.distance>WINDOW {continue}
        count:=int(w.offset_counts[s.distance])
        if count==0 {continue}
        w.offset_counts[s.distance]=0
        if s.distance>=2 && s.distance<=128 && count>frequent {
            frequent,dict.stride=count,int(s.distance)
        }
        score:=(count-1)*max(0,high_bit(int(s.distance))-1)
        if score<32 {continue}
        for old,i in scores {
            if score<=old {continue}
            for j:=len(scores)-1;j>i;j-=1 {
                scores[j]=scores[j-1]
                dict.distances[j]=dict.distances[j-1]
            }
            scores[i]=score
            dict.distances[i]=s.distance
            dict.count=min(dict.count+1,len(scores))
            break
        }
    }
    // Concentrating one frequent distance in a single symbol can be cheaper
    // than spreading it over the three possible positions in the history.
    dict.priority=dict.count>=6 && scores[0]*2>=w.sequence_count
    return dict
}

@(private)
Entropy_Streams :: struct {
    literals,length_bytes,offset_bytes:int,
    dictionary:Offset_Dictionary,
    pitch:int,
    packed:[Stream][]u8,
}

@(private)
Symbol_Writer :: struct {
    streams:Entropy_Streams,
    length_at:int,
    distances:Bit_Writer,
    reps:Offsets,
    pos,count:int,
    samples:[256]u32,
}

@(private)
symbol_writer :: #force_inline proc "contextless" (w:^Encode_Work,first:int) -> Symbol_Writer {
    return {distances={bytes=raw_data(w.offset_bits[:])},
        reps=INITIAL_OFFSETS,pos=first}
}

@(private)
Offset_Mode :: enum {Direct,Learn,Indexed}

// A tag holds a three-bit literal count and five bits of match length above
// MIN_MATCH. Saturated counts consume extensions in that order. A parallel
// byte names a recent distance, a dictionary entry, or a class with suffix bits.
@(private)
symbol_write :: #force_inline proc "contextless" (w:^Encode_Work,b:^Symbol_Writer,src:[]u8,
    ll,ml:int,distance:u32,$MODE:Offset_Mode) #no_bounds_check {
    l,m:=literal_code(ll),match_code(ml)
    slot:=0
    when MODE==.Indexed {
        slot=offset_code(b.reps,distance,&b.streams.dictionary)
        if slot>=3 && (slot<OFFSET_DICT || slot>=OFFSET_WORDS) {
            width:=offset_width(slot)
            shift:=offset_shift(slot)
            bit_write(&b.distances,int(distance>>uint(shift))&((1<<uint(width))-1),width)
        }
    } else {
        d,width,normal:int
        when MODE==.Direct {
            d=int(distance)
            width=high_bit(d)
            normal=width+3
        } else {
            dict:=&b.streams.dictionary
            count_alignment(dict,distance)
            shift:=alignment(distance,dict)
            d=int(distance>>uint(shift))
            width=high_bit(d)
            normal=width+offset_base(shift)
            // Learn useful explicit distances in the same pass as the Fast parse.
            // The low byte holds a hit count until the bucket earns a permanent slot.
            bucket:=(distance*0x9e3779b1)>>24
            entry:=b.samples[bucket]
            hits:=int(entry&255) if entry>>8==distance else 0
            if hits==4 && width>=6 && dict.count<DICTIONARY_SIZE {
                hits=OFFSET_DICT+dict.count
                b.samples[bucket]=distance<<8|u32(hits)
                dict.distances[dict.count]=distance
                dict.count+=1
            }
            if hits>=OFFSET_DICT {
                normal,width=hits,0
            } else if entry&255<OFFSET_DICT {
                b.samples[bucket]=distance<<8|u32(min(4,hits+1))
            }
        }
        slot=2 if b.reps[2]==distance else normal
        if b.reps[1]==distance {slot=1}
        if b.reps[0]==distance {slot=0}
        if slot<3 {width=0}
        bit_write(&b.distances,d&((1<<uint(width))-1),width)
    }
    w.tags[b.count]=u8(l<<5|m)
    w.offsets[b.count]=u8(slot)
    b.count+=1
    if ll>=LITERAL_ESCAPE {
        b.length_at+=length_write(w.length_extra[b.length_at:],ll-LITERAL_ESCAPE)
    }
    if ml>=MATCH_ESCAPE {
        b.length_at+=length_write(w.length_extra[b.length_at:],ml-MATCH_ESCAPE)
    }
    b.reps=offset_push(b.reps,slot,distance)
    if ll<=16 && b.pos<=len(src)-16 {
        word:=intrinsics.unaligned_load((^Bytes16)(&src[b.pos]))
        intrinsics.unaligned_store((^Bytes16)(&w.literals[b.streams.literals]),word)
    } else {
        copy(w.literals[b.streams.literals:],src[b.pos:][:ll])
    }
    b.streams.literals+=ll
    b.pos+=ll+ml
}

@(private)
symbol_finish :: #force_inline proc "contextless" (w:^Encode_Work,b:^Symbol_Writer,
    src:[]u8) -> Entropy_Streams {
    w.sequence_count=b.count
    b.streams.literals+=copy(w.literals[b.streams.literals:],src[b.pos:])
    b.streams.length_bytes=b.length_at
    b.streams.offset_bytes=bit_finish(&b.distances)
    return b.streams
}

@(private)
dictionary_index :: proc "contextless" (dict:^Offset_Dictionary,$SET:bool) {
    for d,i in dict.distances[:dict.count] {
        dict.lookup[d]=u16(OFFSET_DICT+i) if SET else 0
    }
}

@(private)
build_symbols :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int,
    counted:=false) -> Entropy_Streams {
    writer:=symbol_writer(w,first)
    writer.streams.dictionary=offset_dictionary(w,counted)
    dictionary_index(&writer.streams.dictionary,true)
    defer dictionary_index(&writer.streams.dictionary,false)
    for s in w.sequences[:w.sequence_count] {
        symbol_write(w,&writer,src,int(s.literals),int(s.length),s.distance,.Indexed)
    }
    return symbol_finish(w,&writer,src)
}

@(private)
literal_deltas :: proc "contextless" (w:^Encode_Work,src:[]u8,
    first,count,literals,pitch:int) {
    out,lit:=first,0
    rep:=pitch if pitch!=0 else int(INITIAL_OFFSETS[0])
    for sequence in w.sequences[:count] {
        n:=int(sequence.literals)
        subtract_literals(w.delta[lit:][:n],src,out,rep)
        lit+=n
        out+=n+int(sequence.length)
        if pitch==0 {rep=int(sequence.distance)}
    }
    subtract_literals(w.delta[lit:literals],src,out,rep)
}

@(private)
write_entropy :: proc "contextless" (w:^Encode_Work,streams:^Entropy_Streams,dst:[]u8,
    src:[]u8,first:int,profile:Profile,refine:=false,required:^int=nil) -> int {
    literal_bytes:=streams.literals
    streams.pitch=0
    length_bytes,offset_bytes:=streams.length_bytes,streams.offset_bytes
    dict:=&streams.dictionary
    count:=w.sequence_count
    split:=profile!=.Fast
    tags:=pack_symbols(&w.huff,w.tags[:count],w.packed[:count],1,split)
    offsets:=pack_symbols(&w.huff,w.offsets[:count],
        w.packed[count:][:count],1,split)
    saving:=max(1,literal_bytes/(19 if profile==.Balanced else 50))
    primary:=w.packed[2*count:][:literal_bytes]
    literals:=pack_symbols(&w.huff,w.literals[:literal_bytes],primary,saving,split)
    mode:=Block_Mode.Entropy
    if profile!=.Fast && literal_bytes>=MIN_HUFF && count>0 {
        // A live sequence covers at least three bytes. Unused sequence slots
        // can therefore hold a residual byte for every remaining literal.
        w.delta=mem.slice_to_bytes(w.sequences[count:])[:literal_bytes]
        // Every offset uses at most 22 bits for at least three matched bytes.
        // Unused offset space therefore holds a full candidate literal stream.
        spare:=w.offset_bits[offset_bytes:][:literal_bytes]
        // Zero uses the previous match. Charge extra for a fixed predictor,
        // which also has to reconstruct long literal runs.
        row:=int(dict.distances[0]) if dict.count!=0 else 16
        for pitch,i in ([3]int{0,row,dict.stride}) {
            tax:=literal_bytes/200
            if i>0 {
                if profile==.Ultra && !refine || literal_bytes<512 ||
                   len(literals)<=literal_bytes/2 {break}
                if pitch==0 || i==2 && pitch==row {continue}
                tax=length_size(pitch)+literal_bytes/100
                // A short pitch can serialize the additions within a vector.
                if profile==.Balanced && pitch<16 {tax+=literal_bytes/16}
            }
            literal_deltas(w,src,first,count,literal_bytes,pitch)
            coded:=pack_symbols(&w.huff,w.delta,spare,saving,split)
            if len(coded)+tax>=len(literals) {continue}
            literals,mode,streams.pitch=coded,.Delta,pitch
            spare,primary=primary,spare
        }
    }
    lengths:=w.length_extra[:length_bytes]
    // Extensions cover at least seven source bytes each. Their packed copy
    // therefore fits beside the originals in the one-third block reserved for lengths.
    if length_bytes>=64 {
        space:=w.length_extra[length_bytes:]
        saving:=length_size(length_bytes)+1
        if profile!=.Ultra {saving=max(saving,length_bytes/8)}
        lengths=pack_symbols(&w.huff,lengths,space[:length_bytes],saving)
    }
    streams.packed={.Tag=tags,.Offset=offsets,.Literal=literals,.Length=lengths}
    return emit_entropy(streams,w.offset_bits[:offset_bytes],dst,count,mode,required)
}

@(private)
emit_entropy :: proc "contextless" (streams:^Entropy_Streams,suffix,dst:[]u8,
    count:int,mode:Block_Mode,required:^int=nil) -> int {
    tags,offsets:=streams.packed[.Tag],streams.packed[.Offset]
    literals,lengths:=streams.packed[.Literal],streams.packed[.Length]
    literal_bytes,length_bytes:=streams.literals,streams.length_bytes
    dict:=&streams.dictionary
    // The dictionary descriptor fits in one byte even with a word-unit flag.
    bits:=u32(0)
    for d in dict.distances[:dict.count] {bits|=d}
    shift:=2*uint(bits!=0 && bits&3==0)
    desc:=dict.count|int(shift)<<5
    header:=[?]int{count,literal_bytes,len(tags),len(offsets),len(literals),desc,length_bytes}
    size:=1+len(tags)+len(offsets)+len(literals)+len(lengths)+len(suffix)
    if len(lengths)<length_bytes {size+=length_size(len(lengths))}
    for n in header {size+=length_size(n)}
    for d in dict.distances[:dict.count] {size+=length_size(int(d>>shift))}
    if streams.pitch!=0 {size+=length_size(streams.pitch)}
    if required!=nil {required^=size}
    if size>=len(dst) {return 0}
    dst[0]=u8(mode)
    if dict.wide {dst[0]|=WIDE}
    at:=1
    for n in header {at+=length_write(dst[at:],n)}
    if len(lengths)<length_bytes {
        dst[0]|=PACKED_LENGTHS
        at+=length_write(dst[at:],len(lengths))
    }
    if streams.pitch!=0 {
        dst[0]|=FIXED_PITCH
        at+=length_write(dst[at:],streams.pitch)
    }
    for d in dict.distances[:dict.count] {at+=length_write(dst[at:],int(d>>shift))}
    at+=copy(dst[at:],tags)
    at+=copy(dst[at:],offsets)
    at+=copy(dst[at:],literals)
    at+=copy(dst[at:],lengths)
    return at+copy(dst[at:],suffix)
}

@(private="file")
Bit_Writer :: struct {bytes:[^]u8,at,width:int,value:u32}

@(private="file")
bit_write :: #force_inline proc "contextless" (w:^Bit_Writer,value,width:int) #no_bounds_check {
    combined:=w.value|u32(value)<<uint(w.width)
    total:=w.width+width
    intrinsics.unaligned_store((^u32le)(&w.bytes[w.at]),u32le(combined))
    w.at+=total>>3
    w.value=combined>>uint(total&~7)
    w.width=total&7
}

@(private="file")
bit_finish :: proc "contextless" (w:^Bit_Writer) -> int {
    if w.width==0 {return w.at}
    w.bytes[w.at]=u8(w.value)
    return w.at+1
}

@(private="file")
bit_end :: #force_inline proc "contextless" (bits:[]u8,at:int) -> bool {
    if (at+7)/8!=len(bits) {return false}
    return at&7==0 || bits[len(bits)-1]>>uint(at&7)==0
}

@(private)
read_entropy :: proc "contextless" (s:^Entropy_Streams,src:[]u8,extent:int,
    packed,fixed,wide:bool) -> (int,bool) {
    at:=0
    count:=length_read(src,&at)
    raw:=length_read(src,&at)
    nt,no,nl:=length_read(src,&at),length_read(src,&at),length_read(src,&at)
    dict:=&s.dictionary
    dict.wide=wide
    desc:=length_read(src,&at)
    if desc<0 || desc>64+DICTIONARY_SIZE || desc==64 {return 0,false}
    shift:=uint(desc>>6)*2
    dict.count=desc&63
    length_bytes:=length_read(src,&at)
    wire_length:=length_bytes
    if packed {
        wire_length=length_read(src,&at)
        if wire_length<1 || wire_length>=length_bytes {return 0,false}
    }
    if dict.count>len(dict.distances) {return 0,false}
    pitch:=0
    if fixed {
        pitch=length_read(src,&at)
        if pitch<=0 || pitch>WINDOW {return 0,false}
    }
    for &distance in dict.distances[:dict.count] {
        value:=length_read(src,&at)
        if value<=0 || value>WINDOW>>shift {return 0,false}
        distance=u32(value)<<shift
    }
    if count<0 || raw<0 || count>(extent-raw)/MIN_MATCH || raw>extent ||
       nt<0 || no<0 || nl<0 || length_bytes<0 || nt+no+nl+wire_length>len(src)-at {return 0,false}
    if length_bytes>(extent-MIN_MATCH*count)/LITERAL_ESCAPE {return 0,false}
    s.literals,s.length_bytes,s.pitch=raw,length_bytes,pitch
    for n,i in ([Stream]int{.Tag=nt,.Offset=no,.Literal=nl,.Length=wire_length}) {
        s.packed[i]=src[at:][:n]
        at+=n
    }
    s.offset_bytes=len(src)-at
    return count,true
}

@(private)
decode_entropy :: proc "contextless" (w:^Decode_Work,src,dst:[]u8,first:int,
    delta,packed,fixed,wide:bool,history:^[Stream][]u8) -> bool {
    s:Entropy_Streams
    count,valid:=read_entropy(&s,src,len(dst)-first,packed,fixed,wide)
    if !valid {return false}
    raw,length_bytes,pitch:=s.literals,s.length_bytes,s.pitch
    tags,offsets:=s.packed[.Tag],s.packed[.Offset]
    literals,lengths:=s.packed[.Literal],s.packed[.Length]
    if count==0 {
        if wide || delta || packed || length_bytes!=0 || len(tags)+len(offsets)!=0 ||
           raw!=len(dst)-first || s.offset_bytes!=0 {return false}
        history[.Tag],history[.Offset],history[.Length]=nil,nil,nil
        values,ok:=unpack_symbols(w,literals,dst[first:],&history[.Literal])
        if ok && len(literals)==raw {copy(dst[first:],values)}
        return ok
    }
    storage:=w.symbols[:]
    meta:=storage[raw:]
    ok:bool
    tags,ok=unpack_symbols(w,tags,meta[:count],&history[.Tag])
    if !ok {return false}
    offsets,ok=unpack_symbols(w,offsets,meta[count:][:count],&history[.Offset])
    if !ok {return false}
    direct:=len(literals)==raw
    literals,ok=unpack_symbols(w,literals,storage[:raw],&history[.Literal])
    if !ok {return false}
    if direct {copy(storage,literals)}
    extra:=meta[2*count:][:length_bytes+1]
    if packed {
        _,ok=unpack_symbols(w,lengths,extra[:length_bytes],&history[.Length])
        if !ok {return false}
    } else {
        history[.Length]=nil
        copy(extra,lengths)
    }
    extra[length_bytes]=128 // A missing extension enters the checked reader.
    offset_at:=(len(src)-s.offset_bytes)*8
    if delta {
        return execute_entropy(tags,offsets,storage,extra,src,raw,offset_at,
            dst,first,&s.dictionary,true,pitch)
    }
    return execute_entropy(tags,offsets,storage,extra,src,raw,offset_at,
        dst,first,&s.dictionary,false,0)
}

// The upper bits give the distance to a complete vector. The low nibble
// selects the tile for a short repeat, or the identity for distances >= 16.
@(private)
copy_key :: #force_inline proc "contextless" (d:u32) -> u32 {
    return d<<4|15 if d>=16 else 255+d
}

@(private="file")
copy_distance :: #force_inline proc "contextless" (key:u32) -> int {
    return int(key>>4)+int(key&15)-15
}

@(private="file")
read_extension :: #force_inline proc "contextless" (src:[]u8,at:^int) -> int #no_bounds_check {
    value:=int(src[at^])
    if value>=128 {return length_read(src[:len(src)-1],at)}
    at^+=1
    return value
}

@(private="file")
execute_entropy :: #force_no_inline proc "contextless" (
    tags,offsets,literals,lengths,offset_bits:[]u8,literal_end,offset_start:int,dst:[]u8,
    first:int,dict:^Offset_Dictionary,$DELTA:bool,pitch:int,
) -> bool #no_bounds_check {
    length_at:=0
    length_end:=len(lengths)-1
    offset_at:=u32(offset_start)
    // An unused slot has a zero base and is rejected by the distance check.
    // The low word holds the extra bit count, alignment shift and mask.
    slots:[256]u64
    #assert(ALL_CLASSES<=len(slots))
    // A repeat moves its lane to the front. Explicit distances use a constant shuffle.
    History :: #simd[4]u32
    recent:History
    #unroll for d,i in INITIAL_OFFSETS {recent=intrinsics.simd_replace(recent,uint(i),copy_key(d))}
    pick:=[3]Bytes16{
        {0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15},
        {4,5,6,7,0,1,2,3,8,9,10,11,12,13,14,15},
        {8,9,10,11,0,1,2,3,4,5,6,7,12,13,14,15},
    }
    #unroll for i in 3..<OFFSET_CLASSES-DICTIONARY_SIZE {
        slot:=i if i<OFFSET_DICT else i+DICTIONARY_SIZE
        shift:=offset_shift(slot)
        width:=offset_width(slot)
        base:=u32(1)<<uint(width+shift)
        mask:=(u64(1)<<uint(width))-1
        // A class never straddles 16. Its suffix affects either the tile or the distance.
        adjust:=shift+4*int(base>=16)
        slots[slot]=u64(copy_key(base))<<32|mask<<9|u64(adjust)<<5|u64(width)
    }
    if dict.wide {
        for slot in OFFSET_CLASSES..<ALL_CLASSES {
            base:=u32(slot-OFFSET_CLASSES+1)<<WINDOW_BITS
            slots[slot]=u64(copy_key(base))<<32|u64(WINDOW)<<9|4<<5|WINDOW_BITS
        }
    }
    for distance,i in dict.distances[:dict.count] {slots[OFFSET_DICT+i]=u64(copy_key(distance))<<32}
    lit,out:=0,first
    for token,i in tags {
        literal,match:=int(token>>5),int(token&31)+MIN_MATCH
        slot:=int(offsets[i])
        if literal==LITERAL_ESCAPE {
            extra:=read_extension(lengths,&length_at)
            if extra<0 {return false}
            literal+=extra
        }
        if match==MATCH_ESCAPE {
            extra:=read_extension(lengths,&length_at)
            if extra<0 {return false}
            match+=extra
        }
        code:=slots[slot]
        key:=u32(code>>32)
        // The validated header precedes the bits. Clamp even a corrupt cursor
        // to a complete word, then require an exact final bit count.
        byte:=min(offset_at>>3,u32(len(offset_bits)-4))
        word:=u32(intrinsics.unaligned_load((^u32le)(&offset_bits[byte])))
        extra:=word>>uint((offset_at-byte*8)&31)
        key+=(extra&(u32(code)>>9))<<uint(code>>5&15)
        offset_at+=u32(code&31)
        rep:=pitch if pitch!=0 else copy_distance(intrinsics.simd_extract(recent,0))
        if slot<3 {
            recent=transmute(History)intrinsics.simd_runtime_swizzle(
                transmute(Bytes16)recent,pick[slot])
            key=intrinsics.simd_extract(recent,0)
        } else {
            recent=intrinsics.simd_shuffle(History(key),recent,0,4,5,6)
        }
        if !copy_short_sequence(dst,literals,out,lit,literal,match,int(key),rep,DELTA) {
            distance:=copy_distance(key)
            if !copy_sequence_tail(dst,literals,out,lit,literal,match,distance,rep,DELTA) {
                return false
            }
        }
        lit+=literal
        out+=literal+match
    }
    if length_at!=length_end || !bit_end(offset_bits,int(offset_at)) ||
       literal_end-lit!=len(dst)-out {return false}
    when DELTA {
        rep:=pitch if pitch!=0 else copy_distance(intrinsics.simd_extract(recent,0))
        add_literals(dst,literals,out,lit,literal_end-lit,rep)
    } else {
        copy(dst[out:],literals[lit:literal_end])
    }
    return true
}

@(private)
subtract_literals :: #force_inline proc "contextless" (dst,src:[]u8,
    start,rep:int) #no_bounds_check {
    out:=0
    for ;start+out<rep && out<len(dst);out+=1 {dst[out]=src[start+out]}
    for ;out+16<=len(dst);out+=16 {
        lit:=intrinsics.unaligned_load((^Bytes16)(&src[start+out]))
        prev:=intrinsics.unaligned_load((^Bytes16)(&src[start+out-rep]))
        intrinsics.unaligned_store((^Bytes16)(&dst[out]),lit-prev)
    }
    for ;out<len(dst);out+=1 {dst[out]=src[start+out]-src[start+out-rep]}
}

@(private)
add16 :: #force_inline proc "contextless" (dst,src:[^]u8,out,lit,rep:int) {
    residual:=intrinsics.unaligned_load((^Bytes16)(&src[lit]))
    reference:=intrinsics.unaligned_load((^Bytes16)(&dst[out-rep]))
    intrinsics.unaligned_store((^Bytes16)(&dst[out]),residual+reference)
}

@(private)
add_literals :: proc "contextless" (dst,src:[]u8,out,lit,count,rep:int) #no_bounds_check {
    i:=0
    if out<rep {
        i=min(rep-out,count)
        if i>0 {intrinsics.mem_copy_non_overlapping(&dst[out],&src[lit],i)}
    }
    if rep>=16 {
        // Intermediate runs may use the same bounded vector tail as match copies.
        limit:=count-15
        if out+count+15<=len(dst) && lit+count+15<=len(src) {limit=count}
        for ;i<limit;i+=16 {add16(raw_data(dst),raw_data(src),out+i,lit+i,rep)}
    }
    for ;i<count;i+=1 {dst[out+i]=src[lit+i]+dst[out+i-rep]}
}
