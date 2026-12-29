package data

@(private="file")
Block_Pair_Entry :: struct {
    header,bits:[]u8,
    streams:Entropy_Streams,
    count,size,prefix:int,
}

// Form a common tree from both histograms. The first block carries it and the
// next one uses the same code lengths, including any new symbols in that block.
@(private="file")
join_stream :: proc "contextless" (w:^Encode_Work,pair:^[2]Block_Pair_Entry,
    kind:Stream,space:[]u8) -> int {
    raw:[2][]u8
    trial:[2][]u8
    total,cost,base:=0,0,0
    for &b,i in pair {
        stream:=b.streams.packed[kind]
        size:=b.count
        if kind==.Literal {size=b.streams.literals}
        if kind==.Length {size=b.streams.length_bytes}
        if len(stream)>=size || len(stream)<=1 || stream[0]==PARTITIONED {return 0}
        raw[i]=w.scratch[total:][:size]
        if !huf_decompress(&w.huff.wksps.decode,stream,raw[i]) {return 0}
        total+=size
        cost+=len(stream)+length_size(len(stream))
        base+=len(stream)
    }
    head,err:=huf_make_table(&w.huff,w.scratch[:total],space[:base],HUF_LOOKUP)
    if err!=.None || head<=1 {return 0}
    at:=0
    for data,i in raw {
        n:=huf_payload(&w.huff,data,space[at:base],head if i==0 else 0)
        if n==0 {return 0}
        trial[i]=space[at:][:n]
        at+=n
        cost-=length_size(n)
    }
    if at>=cost {return 0}
    for &b,i in pair {b.streams.packed[kind]=trial[i]}
    return at
}

@(private="file")
join_pair :: proc "contextless" (w:^Encode_Work,pair:^[2]Block_Pair_Entry,wire:[]u8) -> []u8 {
    for &b in pair {
        ctrl:=b.header[0]
        if ctrl&3==0 {return wire}
        n:=3 if ctrl&(X86_BRANCH|FILTERED)==FILTERED else 1
        body:=b.header[n:]
        b.header=b.header[:n]
        ok:bool
        b.count,ok=read_entropy(&b.streams,body,b.size,ctrl&PACKED_LENGTHS!=0,
            ctrl&FIXED_PITCH!=0,ctrl&WIDE!=0)
        if !ok {return wire}
        b.bits=body[len(body)-b.streams.offset_bytes:]
    }
    data:=w.scratch[2*(BLOCK_BYTES+4):]
    used:=0
    for stream in Stream {used+=join_stream(w,pair,stream,data[used:])}
    if used==0 {return wire}
    at:=0
    for &b in pair {
        start:=at+b.prefix
        size:=len(b.header)-1
        dst:=w.scratch[start:]
        n:=emit_entropy(&b.streams,b.bits,dst[size:],b.count,Block_Mode(b.header[0]&3))
        if n==0 || n+size>b.size+1 {return wire}
        copy(dst,b.header)
        if b.prefix!=0 {write_size(w.scratch[at:],n+size)}
        at=start+n+size
    }
    return w.scratch[:at] if at<len(wire) else wire
}

// The first two block spans in scratch hold unpacked symbols, then the
// replacement pair. Accepted streams fit in the next two spans.
@(private)
join_tables :: proc "contextless" (w:^Encode_Work,size:int,wire:[]u8) -> int {
    out,at:=0,0
    for first:=0;first+BLOCK_BYTES<size;first+=2*BLOCK_BYTES {
        pair:[2]Block_Pair_Entry
        start:=at
        for &b,i in pair {
            left:=size-first-i*BLOCK_BYTES
            b.size=min(BLOCK_BYTES,left)
            n:=len(wire)-at
            if left>BLOCK_BYTES {n=read_size(wire[at:]);b.prefix=3;at+=3}
            b.header=wire[at:][:n]
            at+=n
        }
        best:=join_pair(w,&pair,wire[start:at])
        out+=copy(wire[out:],best)
    }
    return out+copy(wire[out:],wire[at:])
}
