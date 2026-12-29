package data

import "base:runtime"
import "core:mem"
import "core:testing"

@(private="file")
Pattern :: enum {Random,Repeated,Records,Palette}

@(private="file")
next_byte :: proc "contextless" (state:^u32) -> u8 {
    state^~=state^<<13
    state^~=state^>>17
    state^~=state^<<5
    return u8(state^)
}

@(private="file")
fill :: proc "contextless" (bytes:[]u8,pattern:Pattern,seed:u32) {
    state:=seed
    for &byte,i in bytes {
        random:=next_byte(&state)
        switch pattern {
        case .Random: byte=random
        case .Repeated: byte=u8(i%7)
        case .Records:
            field:=i%32
            switch {
            case field<8: byte=u8(i/256+field*17)
            case field<16: byte=u8((i/32+field)%11)
            case field<20: byte=random
            case: byte=0
            }
        case .Palette: byte=random&63
        }
    }
}

@(test)
mdc4_profiles_round_trip_block_extents :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    if !testing.expect_value(t,encoder_init(&e),Error.None) {return}
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    for profile in Profile {
        testing.expect_value(t,format(profile),MDC4)
    }
    for n in ([?]int{0,-1,MAX_BYTES+1}) {testing.expect_value(t,bound(n),0)}
    for n in ([?]int{1,131071,131072,131073,262144,262145,MAX_BYTES}) {
        testing.expect_value(t,bound(n),n+1+4*((n-1)/131072))
    }
    source:=make([]u8,2*BLOCK_BYTES+1)
    dest:=make([]u8,len(source))
    packed:=make([]u8,bound(len(source)))
    again:=make([]u8,len(packed))
    defer {
        delete(source)
        delete(dest)
        delete(packed)
        delete(again)
    }
    sizes:=[]int{0,1,3,4,31,63,4<<10,(32<<10)-1,32<<10,64<<10,
        BLOCK_BYTES,BLOCK_BYTES+1,2*BLOCK_BYTES,2*BLOCK_BYTES+1}
    for n in sizes {
        raw:=source[:n]
        for pattern in Pattern {
            fill(raw,pattern,1)
            for profile in Profile {
                encoded,err:=encode(&e,profile,raw,packed[:bound(n)])
                if !testing.expectf(t,err==.None,"%d %v %v: %v",n,pattern,profile,err) {return}
                wire:=packed[:encoded]
                decoded:=decode(&d,MDC4,wire,dest[:n])
                if !testing.expectf(t,decoded==.None && string(dest[:n])==string(raw),
                    "%d %v %v: %v",n,pattern,profile,decoded) {return}
                written,rewrite:=encode(&e,profile,raw,again[:bound(n)])
                if !testing.expectf(t,rewrite==.None && string(wire)==string(again[:written]),
                    "%d %v %v must be deterministic",n,pattern,profile) {return}
            }
        }
    }
}

@(test)
entropy_pays_for_its_header :: proc(t:^testing.T) {
    e:Encoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    raw:=make([]u8,16<<10)
    wire:=make([]u8,bound(len(raw)))
    defer {delete(raw);delete(wire)}

    cases:=[?]struct{profile:Profile,pattern:Pattern,mode:Block_Mode}{
        {.Fast,.Random,.Raw},
        {.Fast,.Repeated,.Entropy},
        {.Fast,.Palette,.Entropy},
        {.Balanced,.Repeated,.Entropy},
        {.Balanced,.Palette,.Entropy},
        {.Ultra,.Palette,.Entropy},
    }
    for c in cases {
        fill(raw,c.pattern,3)
        n,error:=encode(&e,c.profile,raw,wire)
        if !testing.expect_value(t,error,Error.None) {return}
        testing.expect_value(t,Block_Mode(wire[0]),c.mode)
        if c.mode==.Entropy {testing.expect(t,n*100<=len(raw)*98)}
    }
}

@(test)
malformed_data_stays_inside_both_buffers_with_reused_scratch :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    raw:=make([]u8,4096)
    guarded:=make([]u8,len(raw)+2)
    out:=guarded[1:len(guarded)-1]
    packed:=make([]u8,bound(len(raw)))
    mutated:=make([]u8,len(packed))
    defer {delete(raw);delete(guarded);delete(packed);delete(mutated)}

    guarded[0],guarded[len(guarded)-1]=0xa5,0x5a
    state:=u32(71)
    patterns:=[?]Pattern{.Repeated,.Palette,.Records,.Random}
    for pattern in patterns {
        fill(raw,pattern,19)
        n,err:=encode(&e,.Balanced,raw,packed)
        if !testing.expect_value(t,err,Error.None) {return}
        for cut in 0..<n {
            prefix:=make([]u8,cut)
            copy(prefix,packed[:cut])
            rejected:=decode(&d,MDC4,prefix,out)==.Corrupt
            delete(prefix)
            if !testing.expectf(t,rejected,"%v: cut at %d of %d",pattern,cut,n) {return}
        }
        for sample in 0..<4096 {
            copy(mutated,packed[:n])
            for _ in 0..<4 {
                i:=(int(next_byte(&state))<<8|int(next_byte(&state)))%n
                mutated[i]~=next_byte(&state)|1
            }
            if sample%4==0 {
                for &byte in mutated[:n] {byte=next_byte(&state)}
            }
            decode(&d,MDC4,mutated[:n],out)
        }
        testing.expect_value(t,guarded[0],u8(0xa5))
        testing.expect_value(t,guarded[len(guarded)-1],u8(0x5a))
        testing.expect_value(t,decode(&d,MDC4,packed[:n],out[:len(out)-1]),Error.Corrupt)
        testing.expect_value(t,decode(&d,MDC4,packed[:n],out),Error.None)
        testing.expect_value(t,string(out),string(raw))
    }
}

@(test)
invalid_commands_and_unavailable_scratch_report_errors :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    allocator:=runtime.nil_allocator()
    testing.expect_value(t,decoder_init(&d,allocator),Error.Out_Of_Memory)
    encoder_init(&e,allocator)
    defer encoder_destroy(&e)
    raw,dst:[32]u8
    wire:[33]u8
    unsupported_formats:=[?]Format{
        Format(0x3143444d),Format(0x3243444d),Format(0x3343444d),
        Format(0x4454535a),Format(0x48345a4c),Format(1),
    }
    for unsupported in unsupported_formats {
        testing.expect_value(t,decode(&d,unsupported,nil,nil),Error.Unknown_Format)
    }
    testing.expect_value(t,decode(&d,MDC4,wire[:1],nil),Error.Corrupt)
    testing.expect_value(t,decode(&d,MDC4,nil,nil),Error.None)
    _,unknown:=encode(&e,Profile(3),raw[:],wire[:])
    testing.expect_value(t,unknown,Error.Unknown_Format)
    _,small:=encode(&e,.Fast,raw[:],wire[:32])
    testing.expect_value(t,small,Error.Output_Too_Small)
    _,memory:=encode(&e,.Fast,raw[:],wire[:])
    testing.expect_value(t,memory,Error.Out_Of_Memory)
    _,overlap:=encode(&e,.Fast,wire[:32],wire[:])
    testing.expect_value(t,overlap,Error.Corrupt)
    testing.expect_value(t,decode(&d,MDC4,wire[:],wire[1:]),Error.Corrupt)

    testing.expect_value(t,decoder_init(&d),Error.None)
    defer decoder_destroy(&d)
    cases:=[?][]u8{
        {0x80,0},
        {u8(Block_Mode.Entropy),1,0,1,1,0,0,0,31,0},
        {u8(Block_Mode.Entropy),1,0,1,1,0,0,0,0,255},
        {u8(Block_Mode.Entropy),1,1,1,1,1,0,0,60,255,0},
        {u8(Block_Mode.Entropy),1,1,1,1,1,0,0,60,OFFSET_DICT,0},
        {u8(Block_Mode.Raw)|WORD_ROWS,1},
        {3,1},
    }
    for src in cases {
        testing.expect_value(t,decode(&d,MDC4,src,dst[:]),Error.Corrupt)
    }
}

@(test)
matches_copy_exactly_across_overlap_and_end :: proc(t:^testing.T) {
    for distance in 1..=30 {
        for length in MIN_MATCH..=64 {
            expected,out:[30+64+51]u8
            fill(expected[:30],.Random,11)
            for at in 30..<30+length {expected[at]=expected[at-distance]}
            for tail in ([3]int{0,19,51}) {
                actual:=out[:30+length+tail]
                copy(actual,expected[:30])
                copy_match(actual,30,distance,length)
                if !testing.expectf(t,string(actual[:30+length])==string(expected[:30+length]),
                    "distance %d length %d tail %d",distance,length,tail) {return}
            }
        }
    }
}

@(test)
vector_replay_tiles_every_short_distance_and_length :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    raw:=make([]u8,BLOCK_BYTES)
    wire:=make([]u8,bound(len(raw)))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(wire);delete(out)}
    _,err:=encode(&e,.Balanced,raw,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    fill(raw,.Random,328)
    at:=0
    e.mdc.sequence_count=0
    for length in MIN_MATCH..=64 {
        for distance in 1..=32 {
            n:=(distance*17+length)%65
            if at==0 {n=64}
            e.mdc.sequences[e.mdc.sequence_count]={
                literals=u32(n),length=u32(length),distance=u32(distance),
            }
            e.mdc.sequence_count+=1
            at+=n
            for j in at..<at+length {raw[j]=raw[j-distance]}
            at+=length
        }
    }
    streams:=build_symbols(e.mdc,raw,0)
    n:=write_entropy(e.mdc,&streams,wire,raw,0,.Fast)
    if !testing.expect(t,n>0) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    testing.expect(t,string(out)==string(raw))

    // Each residual vector can use the previous vector written by the same run.
    for pitch in ([?]int{1,4,15,16,17,31,32,48,64}) {
        for ll in 0..=64 {
            expected,actual:[192]u8
            residual:[64]u8
            fill(expected[:],.Random,u32(33+ll))
            copy(actual[:64],expected[:64])
            subtract_literals(residual[:ll],expected[:],64,pitch)
            at:=64+ll
            for k in at..<at+64 {expected[k]=expected[k-3]}
            key:=int(copy_key(3))
            if !copy_short_sequence(actual[:],residual[:],64,0,ll,64,key,pitch,true) {
                testing.expect(t,copy_sequence_tail(actual[:],residual[:],64,0,ll,64,3,pitch,true))
            }
            if !testing.expectf(t,string(actual[:at+64])==string(expected[:at+64]),
                "pitch %d, literal run %d",pitch,ll) {return}
        }
    }
}

@(test)
a_multiblock_frame_requires_exact_extents :: proc(t:^testing.T) {
    e:Encoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    input:=make([]u8,BLOCK_BYTES+1)
    wire:=make([]u8,bound(len(input)))
    out:=make([]u8,len(input))
    defer {delete(input);delete(wire);delete(out)}
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    n,err:=encode(&e,.Fast,input,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    testing.expect_value(t,decode(&d,MDC4,wire[:n-1],out),Error.Corrupt)
    testing.expect_value(t,decode(&d,MDC4,wire[:n+1],out),Error.Corrupt)
    wire[0],wire[1],wire[2]=0,0,0
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.Corrupt)
    wire[0],wire[1],wire[2]=0xff,0xff,0xff
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.Corrupt)
}

@(test)
entropy_uses_three_repeat_slots_and_decodes_without_an_allocator :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    raw,out:[320]u8
    for &byte in raw {byte=41}
    wire:[len(raw)+1]u8
    if _,err:=encode(&e,.Ultra,raw[:],wire[:]);err!=.None {
        testing.expect_value(t,err,Error.None)
        return
    }
    choices:=[?]Sequence{
        {literals=32,length=3,distance=11},
        {literals=1,length=7,distance=1},
        {literals=2,length=8,distance=4},
        {literals=0,length=14,distance=4},
        {literals=6,length=238,distance=11},
    }
    copy(e.mdc.sequences[:],choices[:])
    e.mdc.sequence_count=len(choices)
    streams:=build_symbols(e.mdc,raw[:],0)
    slots:=[?]u8{6,1,2,0,2}
    testing.expect_value(t,string(e.mdc.offsets[:len(choices)]),string(slots[:]))
    size:=write_entropy(e.mdc,&streams,wire[:],raw[:],0,.Fast)
    if !testing.expect(t,size>0) {return}

    allocator:=context.allocator
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    context.allocator=mem.tracking_allocator(&tracking)
    result:=decode(&d,MDC4,wire[:size],out[:])
    context.allocator=allocator
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
    testing.expect_value(t,result,Error.None)
    testing.expect_value(t,string(out[:]),string(raw[:]))
}

@(test)
delta_literals_use_the_previous_distance :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    raw,out:[1024]u8
    wire:[len(raw)+1]u8
    if _,err:=encode(&e,.Ultra,raw[:],wire[:]);err!=.None {
        testing.expect_value(t,err,Error.None)
        return
    }
    sequences:=[?]Sequence{
        {literals=151,length=41,distance=16},
        {literals=61,length=16,distance=8},
        {literals=61,length=24,distance=16},
        {literals=61,length=40,distance=16},
    }
    pos,rep:=0,int(INITIAL_OFFSETS[0])
    for sequence in sequences {
        for _ in 0..<sequence.literals {
            raw[pos]=1
            if pos>=rep {raw[pos]+=raw[pos-rep]}
            pos+=1
        }
        rep=int(sequence.distance)
        for _ in 0..<sequence.length {
            raw[pos]=raw[pos-rep]
            pos+=1
        }
    }
    for i in pos..<len(raw) {raw[i]=1+raw[i-rep]}
    copy(e.mdc.sequences[:],sequences[:])
    e.mdc.sequence_count=len(sequences)
    streams:=build_symbols(e.mdc,raw[:],0)
    size:=write_entropy(e.mdc,&streams,wire[:],raw[:],0,.Ultra)
    if !testing.expect(t,size>0) {return}
    testing.expect_value(t,Block_Mode(wire[0]),Block_Mode.Delta)
    testing.expect_value(t,decode(&d,MDC4,wire[:size],out[:]),Error.None)
    testing.expect_value(t,string(out[:]),string(raw[:]))
    for cut in 0..<size {
        testing.expect_value(t,decode(&d,MDC4,wire[:cut],out[:]),Error.Corrupt)
    }
}

@(test)
entropy_can_match_beyond_two_mebibytes :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    ring:=(WINDOW+1)/BLOCK_BYTES+1
    for blocks in ([?]int{(2<<20)/BLOCK_BYTES+1,ring,2*ring+1}) {
        first:=blocks*BLOCK_BYTES
        raw:=make([]u8,first+4096)
        out:=make([]u8,len(raw))
        wire:=make([]u8,bound(len(raw)))
        defer {delete(raw);delete(out);delete(wire)}
        previous:=max(64,first-WINDOW)
        if first<WINDOW {
            fill(raw[:first],.Random,19)
        } else {
            // The full-window match begins in the preceding lap of the ring.
            fill(raw[previous:][:4096],.Random,19)
        }
        copy(raw[first:],raw[previous:][:4096])

        for profile in ([?]Profile{.Balanced,.Ultra}) {
            size,err:=encode(&e,profile,raw,wire)
            if !testing.expect_value(t,err,Error.None) {return}
            at:=0
            for _ in 0..<blocks {
                extent:=int(wire[at])|int(wire[at+1])<<8|int(wire[at+2])<<16
                at+=3+extent
            }
            mode:=Block_Mode(wire[at])
            testing.expect(t,mode==.Entropy || mode==.Delta)
            testing.expect(t,size-at<len(raw)-first)
            testing.expect_value(t,decode(&d,MDC4,wire[:size],out),Error.None)
            testing.expect_value(t,string(out),string(raw))
            testing.expect_value(t,decode(&d,MDC4,wire[at:size],out[first:]),Error.Corrupt)
        }
    }
}

@(private="file")
Allocation_Budget :: struct {
    backing:runtime.Allocator,
    remaining:int,
}

@(private="file")
allocate_budget :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,
    old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    b:=cast(^Allocation_Budget)data
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
        if b.remaining==0 {return nil,.Out_Of_Memory}
        b.remaining-=1
    }
    a:=b.backing
    return a.procedure(a.data,mode,size,alignment,old_memory,old_size,loc)
}

@(test)
workspace_growth_retries_each_allocation_and_reuses_capacity :: proc(t:^testing.T) {
    raw:=make([]u8,32<<10)
    packed:=make([]u8,bound(len(raw)))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(packed);delete(out)}
    fill(raw,.Records,17)
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    for profile in Profile {
        for warm in ([2]bool{false,true}) {
            done:=false
            for limit in 0..=16 {
                budget:=Allocation_Budget{context.allocator,32}
                e:Encoder
                encoder_init(&e,{allocate_budget,&budget})
                defer encoder_destroy(&e)
                if warm {
                    _,err:=encode(&e,.Ultra,raw[:256],packed)
                    if !testing.expect_value(t,err,Error.None) {return}
                }
                budget.remaining=limit
                n,err:=encode(&e,profile,raw,packed)
                if err==.Out_Of_Memory {
                    testing.expect_value(t,n,0)
                    budget.remaining=32
                    n,err=encode(&e,profile,raw,packed)
                } else {
                    done=true
                }
                if !testing.expect_value(t,err,Error.None) {return}
                budget.remaining=0
                again,reuse:=encode(&e,profile,raw,packed)
                testing.expect_value(t,reuse,Error.None)
                testing.expect_value(t,again,n)
                testing.expect_value(t,decode(&d,MDC4,packed[:n],out),Error.None)
                testing.expect_value(t,string(out),string(raw))
                if done {break}
            }
            testing.expect(t,done)
        }
    }
}

@(test)
frame_bytes_ignore_workspace_history :: proc(t:^testing.T) {
    raw:=make([]u8,BLOCK_BYTES+(32<<10)+1)
    a:=make([]u8,bound(len(raw)))
    b:=make([]u8,len(a))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(a);delete(b);delete(out)}
    warm:Encoder
    d:Decoder
    encoder_init(&warm)
    defer encoder_destroy(&warm)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    fill(raw,.Repeated,7)
    for p in Profile {
        _,err:=encode(&warm,p,raw,a)
        if !testing.expect_value(t,err,Error.None) {return}
    }
    sizes:=[?]int{2,7,8,9,15,16,17,63,64,95,96,127,128,1535,1536,2047,2048,
        4095,4096,16383,16384,16385,65535,65536,65537,BLOCK_BYTES-1,BLOCK_BYTES+17,len(raw)}
    fill(raw,.Records,39)
    for n in sizes {
        if n<=BLOCK_BYTES {testing.expect_value(t,bound(n),n+1)}
        for p in Profile {
            fresh:Encoder
            encoder_init(&fresh)
            defer encoder_destroy(&fresh)
            x,err:=encode(&fresh,p,raw[:n],a[:bound(n)])
            y,other:=encode(&warm,p,raw[:n],b[:bound(n)])
            if !testing.expectf(t,err==.None && other==.None && x==y &&
                string(a[:x])==string(b[:y]),"%v %d bytes, %v %v",p,n,err,other) {return}
            if !testing.expectf(t,decode(&d,MDC4,b[:y],out[:n])==.None &&
                string(out[:n])==string(raw[:n]),"%v %d bytes",p,n) {return}
        }
    }
}

@(test)
every_filter_inverts_partial_rows_and_vectors :: proc(t:^testing.T) {
    residuals:=make([]u8,BLOCK_BYTES)
    want:=make([]u8,len(residuals))
    got:=make([]u8,len(residuals))
    defer {delete(residuals);delete(want);delete(got)}
    fill(residuals,.Random,73)
    boundary:=BLOCK_BYTES/2
    for n in ([?]int{9,15,16,17,31,32,47,48,63,64,65,255,256,257,527,
                     boundary,boundary+1,BLOCK_BYTES-1,BLOCK_BYTES}) {
        for planes in ([?]int{1,2,3,4,16}) {
            for stride in ([?]int{0,1,2,3,4,6,7,8,12,13,15,16,17,20,24,31,32,56,127,128}) {
                if n>=boundary && stride!=0 && stride!=planes && stride!=7 &&
                   stride!=128 && stride!=3*planes {continue}
                for order in 1..=2 {
                    if stride==0 && (planes==1 || order==2) {continue}
                    rows:=n/planes
                    for &v,i in want[:n] {
                        j:=(i%planes)*rows+i/planes if i<rows*planes else i
                        v=residuals[j]
                    }
                    if planes==2 && stride==2 && order==1 {
                        for i:=2;i+1<n;i+=2 {
                            a:=u16(want[i])|u16(want[i+1])<<8
                            prev:=u16(want[i-2])|u16(want[i-1])<<8
                            value:=a+prev-128
                            want[i],want[i+1]=u8(value),u8(value>>8)
                        }
                    } else if stride!=0 {
                        for _ in 0..<order {
                            for i in stride..<n {want[i]+=want[i-stride]}
                        }
                    }
                    copy(got[:n],residuals[:n])
                    input:=got[:n] if planes==1 else residuals[:n]
                    undo_filter(input,got[:n],{stride,planes,order==2})
                    if !testing.expectf(t,string(got[:n])==string(want[:n]),
                        "%d bytes, %d planes, stride %d, order %d",n,planes,stride,order) {return}
                }
            }
        }
    }
}

@(test)
word_columns_invert_partial_rows_and_wrapping_deltas :: proc(t:^testing.T) {
    storage:=make([]u8,3*BLOCK_BYTES+5)
    defer delete(storage)
    raw:=storage[1:][:BLOCK_BYTES]
    grouped:=storage[1+BLOCK_BYTES:][:BLOCK_BYTES]
    tmp:=storage[1+2*BLOCK_BYTES:]
    widths:=[?]u16{1,2,3,4,5,8,9,10,15,32,33,65535,0}
    fill(raw,.Random,271)
    for n in ([?]int{1,2,4,7,8,9,11,16,31,32,49,127,511,513,BLOCK_BYTES/4-1,BLOCK_BYTES/4}) {
        src,encoded:=raw[:4*n],grouped[:4*n]
        // Whole words with unrecognized lengths are singleton rows.
        for i in 0..<n {
            k:=widths[i%len(widths)]
            src[4*i],src[4*i+2],src[4*i+3]=u8(i%3),u8(k),u8(k>>8)
        }
        group_words(src,tmp[:4*n],encoded)
        ungroup_words(encoded,tmp[:4*n+4])
        if !testing.expectf(t,string(encoded)==string(src),"%d words",n) {return}
    }
}

@(test)
word_rows_restore_cross_block_history_and_check_headers :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    src:=make([]u8,BLOCK_BYTES+16384)
    dst:=make([]u8,len(src))
    wire:=make([]u8,bound(len(src)))
    defer {delete(src);delete(dst);delete(wire)}
    for i,row:=0,0;i+6<BLOCK_BYTES/4;row+=1 {
        width:=3+row%4
        put_column(src,i,u32(width<<16|row%16))
        for j in 1..<width {put_column(src,i+j,u32(i+j))}
        i+=width
    }
    copy(src[BLOCK_BYTES:],src[64<<10:])
    if !testing.expect(t,is_word_stream(src[:BLOCK_BYTES])) {return}
    n,err:=encode(&e,.Ultra,src,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    first:=read_size(wire)
    if !testing.expect(t,wire[3]&WORD_ROWS!=0) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.None)
    testing.expect_value(t,string(src),string(dst))
    testing.expect_value(t,decode(&d,MDC4,wire[3+first:n],dst[BLOCK_BYTES:]),Error.Corrupt)

    chunk:=src[:8192]
    grouped:=e.mdc.filtered[:len(chunk)]
    group_words(chunk,e.mdc.literals[:len(chunk)],grouped)
    index_begin(e.mdc,len(chunk),.Balanced)
    size:=encode_block(e.mdc,.Balanced,grouped,0,wire[:len(chunk)])
    if !testing.expect(t,size>0) {return}
    wire[0]|=WORD_ROWS
    frame,out:=wire[:size],dst[:len(chunk)]
    original:=context.allocator
    context.allocator=runtime.nil_allocator()
    result:=decode(&d,MDC4,frame,out)
    context.allocator=original
    testing.expect_value(t,result,Error.None)
    testing.expect_value(t,string(out),string(chunk))
    for cut in ([?]int{1,2,size/2,size-1}) {
        testing.expect_value(t,decode(&d,MDC4,frame[:cut],out),Error.Corrupt)
    }
    testing.expect_value(t,decode(&d,MDC4,frame,out[1:]),Error.Corrupt)
    frame[0]|=FILTERED
    testing.expect_value(t,decode(&d,MDC4,frame,out),Error.Corrupt)
}

@(test)
invalid_filter_headers_and_offsets_are_refused :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    out:[128]u8
    mode:=u8(Block_Mode.Entropy)
    invalid:=[?][]u8{
        {FILTERED,1,1,0},
        {mode|FILTERED,129,1,0},
        {mode|FILTERED,0,1,0},
        {mode|FILTERED,1,5,0},
        {mode|FILTERED,0,132,0},
        {u8(Block_Mode.Entropy)|FIXED_PITCH,0,0,0,0,0,0,0},
        {u8(Block_Mode.Entropy),1,0,1,1,0,0,0,0,OFFSET_DICT},
        {u8(Block_Mode.Entropy),1,0,1,1,0,0,0,0,OFFSET_CLASSES},
    }
    for bad in invalid {
        testing.expect_value(t,decode(&d,MDC4,bad,out[:]),Error.Corrupt)
    }
}

@(test)
length_extensions_fit_beside_full_literal_streams :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    raw:=make([]u8,BLOCK_BYTES)
    out:=make([]u8,len(raw))
    wire:=make([]u8,bound(len(raw)))
    defer {delete(raw);delete(out);delete(wire)}
    fill(raw,.Palette,97)
    _,err:=encode(&e,.Balanced,raw,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    // Each 256-byte record needs two length bytes but has only one free byte
    // between the two symbol streams, its literals and the end of the block.
    w:=e.mdc
    w.sequence_count=len(raw)/256
    for &s,i in w.sequences[:w.sequence_count] {
        s={literals=253,length=3,distance=1}
        for &x in raw[256*i+253:][:3] {x=raw[256*i+252]}
    }
    streams:=build_symbols(w,raw,0)
    testing.expect_value(t,streams.length_bytes,2*w.sequence_count)
    size:=write_entropy(w,&streams,wire,raw,0,.Fast)
    if !testing.expect(t,size>0 && wire[0]&PACKED_LENGTHS!=0) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:size],out),Error.None)
    testing.expect_value(t,string(out),string(raw))
}

@(test)
huffman_lanes_check_each_jump_and_end_marker :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    work:Huff_Work
    raw,buf,out:[8193]u8
    for n in ([?]int{1024,1535,1536,4095,4096,8193}) {
        fill(raw[:n],.Records,31)
        packed:=pack_symbols(&work,raw[:n],buf[:n],1)
        if !testing.expect(t,len(packed)>1 && len(packed)<n) {return}
        marker:=int(packed[0]==0)
        lanes:=4<<uint(marker)
        testing.expect_value(t,lanes,8 if n>=1536 else 4)
        weights:[256]u8
        ranks:[HUF_TABLELOG_MAX+1]u32
        head,_,_:=huf_read_stats(packed[marker:],&weights,&ranks)
        jump:=marker+head
        at:=jump+2*(lanes-1)
        for lane in 0..<lanes {
            if lane<lanes-1 {
                j:=jump+2*lane
                amount:=int(packed[j])|int(packed[j+1])<<8
                for bad in ([?]u8{0,255}) {
                    packed[j],packed[j+1]=bad,bad
                    _,ok:=unpack_symbols(d.mdc,packed,out[:n])
                    testing.expect(t,!ok)
                }
                packed[j],packed[j+1]=u8(amount),u8(amount>>8)
                at+=amount
            } else {
                at=len(packed)
            }
            last:=packed[at-1]
            packed[at-1]=0
            _,ok:=unpack_symbols(d.mdc,packed,out[:n])
            testing.expect(t,!ok)
            packed[at-1]=last
        }
        _,ok:=unpack_symbols(d.mdc,packed,out[:n])
        testing.expect(t,ok && string(out[:n])==string(raw[:n]))
    }
}

@(test)
mutated_frames_and_weight_headers_allocate_nothing :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    raw,out:[8195]u8
    packed,mutated:[len(raw)+1]u8
    state:=u32(0x156cda91)
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    original:=context.allocator
    for p in Profile {
        for pattern in ([?]Pattern{.Records,.Palette}) {
            fill(raw[:],pattern,887)
            n,err:=encode(&e,p,raw[:],packed[:])
            if !testing.expect_value(t,err,Error.None) {return}
            context.allocator=mem.tracking_allocator(&tracking)
            for trial in 0..<20000 {
                copy(mutated[:n],packed[:n])
                sample:=int(next_byte(&state))<<8|int(next_byte(&state))
                size:=n if trial%3!=0 else 1+sample%n
                index:=int(next_byte(&state))<<8|int(next_byte(&state))
                at:=index%(min(128,size) if trial%2==0 else size)
                mutated[at]~=1<<uint(trial&7)
                if trial%5==0 {mutated[0]=u8(trial>>1)}
                extent:=len(raw) if trial%4!=0 else sample%len(raw)
                decode(&d,MDC4,mutated[:size],out[:extent])
            }
            result:=decode(&d,MDC4,packed[:n],out[:])
            context.allocator=original
            testing.expect_value(t,result,Error.None)
            testing.expect_value(t,string(out[:]),string(raw[:]))
        }
    }
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
}

@(test)
weight_groups_check_widths_truncation_and_padding :: proc(t:^testing.T) {
    // A nonzero constant floor and eight three-bit differences above that floor.
    for wire in ([?][]u8{{1,8,1,0,0,0,0},{1,8,13,0,0x90,0xb0,0}}) {
        weights:[256]u8
        ranks:[HUF_TABLELOG_MAX+1]u32
        head,count,log:=huf_read_stats(wire,&weights,&ranks)
        testing.expect_value(t,head,3 if wire[2]==1 else 6)
        testing.expect_value(t,count,u32(9))
        testing.expect_value(t,log,u32(4 if wire[2]==1 else 6))
        testing.expect_value(t,weights[7],u8(1 if wire[2]==1 else 6))
        testing.expect_value(t,weights[8],u8(4))
    }
    // Eight one-bit weights, four two-bit weights, a zero group, a four-bit
    // weight and a final implicit symbol. The tree covers exactly 32 entries.
    wire:=[?]u8{HUF_GROUPS,255,0x84,0xf0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0xff,0xaa,0,4,0,0,0}
    n:=len(wire)
    for cut in 0..=n {
        weights:[256]u8
        ranks:[HUF_TABLELOG_MAX+1]u32
        head,count,log:=huf_read_stats(wire[:cut],&weights,&ranks)
        if cut<n {
            testing.expect_value(t,head,0)
        } else {
            testing.expect_value(t,head,n)
            testing.expect_value(t,count,u32(256))
            testing.expect_value(t,log,u32(5))
            testing.expect(t,ranks[1]==8 && ranks[2]==4 && ranks[4]==2)
        }
    }
    for c in ([?][2]u8{{1,0},{1,23},{1,24},{2,255},{21,15}}) {
        bad:=wire
        bad[c[0]]=c[1]
        weights:[256]u8
        ranks:[HUF_TABLELOG_MAX+1]u32
        head,_,_:=huf_read_stats(bad[:n],&weights,&ranks)
        testing.expect_value(t,head,0)
    }
}

@(test)
symbol_partitions_bound_every_substream :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    work:Huff_Work
    raw,buf,out:[8193]u8
    fill(raw[2400:4432],.Palette,151)
    fill(raw[4432:],.Random,71)
    packed:=pack_symbols(&work,raw[:],buf[:],1,true)
    if !testing.expect(t,len(packed)>3 && len(packed)<len(raw) && packed[0]==2) {return}
    parts:=packed[1]
    testing.expect(t,parts>=2 && parts<=8)
    cursor:=2
    first:=length_read(packed,&cursor)
    testing.expect(t,first>2350 && first<2450)
    // A single byte by itself is a valid RLE part. The frame fixes
    // the extent of the entire array, including the final part.
    wire:[len(raw)+1]u8
    wire[0]=u8(Block_Mode.Entropy)
    at:=1
    for n in ([?]int{0,len(raw),0,0,len(packed),0,0}) {
        at+=length_write(wire[at:],n)
    }
    at+=copy(wire[at:],packed)
    for cut in 0..<at {
        if !testing.expect_value(t,decode(&d,MDC4,wire[:cut],out[:]),Error.Corrupt) {return}
    }
    testing.expect_value(t,decode(&d,MDC4,wire[:at],out[:]),Error.None)
    testing.expect_value(t,string(out[:]),string(raw[:]))
    for bad in ([?]u8{0,1,9,255}) {
        packed[1]=bad
        _,ok:=unpack_symbols(d.mdc,packed,out[:])
        testing.expect(t,!ok)
    }
    packed[1]=parts
    _,ok:=unpack_symbols(d.mdc,packed,out[:])
    testing.expect(t,ok && string(out[:])==string(raw[:]))
    // A part must be nonempty, fit its output extent, and use a single table.
    for bad in ([?][]u8{
        {2,8,0,4,5},{2,8,1,4},{2,8,129,0,4,5},{2,8,2,2,8,5},{2,8,255,255,127,1,2},
    }) {
        _,ok:=unpack_symbols(d.mdc,bad,out[:])
        testing.expect(t,!ok)
    }
}

@(test)
huffman_sort_covers_every_dominant_frequency_bucket :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    work:Huff_Work
    raw:=make([]u8,256<<10)
    encoded:=make([]u8,len(raw))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(encoded);delete(out)}
    for dominant in ([?]int{131072,163840,196608,229376,len(raw)-1,len(raw)}) {
        for &x,i in raw {x=0 if i<dominant else u8(1+i%255)}
        packed:=pack_symbols(&work,raw,encoded,1,true)
        _,ok:=unpack_symbols(d.mdc,packed,out)
        if !testing.expectf(t,ok && len(packed)<len(raw) && string(out)==string(raw),
            "dominant frequency %d",dominant) {return}
    }
}

@(test)
fixed_residuals_reconstruct_a_nearly_full_literal_block :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    raw:=make([]u8,BLOCK_BYTES)
    wire:=make([]u8,bound(len(raw)))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(wire);delete(out)}
    _,error:=encode(&e,.Ultra,raw,wire)
    if !testing.expect_value(t,error,Error.None) {return}

    // A minimal match leaves only three bytes for both codes and an extension.
    middle:=BLOCK_BYTES/2+1
    state:=u32(913)
    for &v,i in raw {
        v=next_byte(&state)
        if i>=16 {v=raw[i-16]+(v&3)}
        if i>=middle && i<middle+3 {v=raw[i-1]}
    }
    e.mdc.sequences[0]={literals=u32(middle),length=3,distance=1}
    e.mdc.sequence_count=1
    streams:=build_symbols(e.mdc,raw,0)
    testing.expect(t,streams.literals==BLOCK_BYTES-3)
    n:=write_entropy(e.mdc,&streams,wire,raw,0,.Ultra,true)
    if !testing.expect(t,n>0 && wire[0]==u8(Block_Mode.Delta)|FIXED_PITCH) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    testing.expect_value(t,string(out),string(raw))
    for cut in ([?]int{1,n/2,n-2,n-1}) {
        testing.expect_value(t,decode(&d,MDC4,wire[:cut],out),Error.Corrupt)
    }
    at:=1
    for _ in 0..<7 {length_read(wire,&at)}
    testing.expect_value(t,wire[at],u8(16))
    for pitch in ([?]int{0,WINDOW+1}) {
        length_write(wire[at:],pitch)
        testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.Corrupt)
    }
    wire[at]=128
    testing.expect_value(t,decode(&d,MDC4,wire[:at+1],out),Error.Corrupt)
}

@(test)
word_prediction_wraps_and_preserves_an_odd_tail :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    raw:=make([]u8,BLOCK_BYTES-1)
    wire:=make([]u8,bound(len(raw)))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(wire);delete(out)}
    value,state:=u16(65534),u32(413)
    for i:=0;i+1<len(raw);i+=2 {
        write16(&raw[i],value)
        value+=u16(next_byte(&state))-128
    }
    raw[len(raw)-1]=203
    n,err:=encode(&e,.Balanced,raw,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    testing.expect(t,wire[0]&FILTERED!=0 && wire[1]==2 && wire[2]==2)
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    testing.expect(t,string(out)==string(raw))
    for cut in ([?]int{1,2,3,n/2,n-1}) {
        testing.expect_value(t,decode(&d,MDC4,wire[:cut],out),Error.Corrupt)
    }
}

@(test)
fast_frame_switches_hash_width_and_resets_the_index_after_prediction :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    raw:=make([]u8,3*BLOCK_BYTES+17)
    wire:=make([]u8,bound(len(raw)))
    out:=make([]u8,len(raw))
    defer {delete(raw);delete(wire);delete(out)}
    value,state:=u16(65534),u32(413)
    for &x in raw[:BLOCK_BYTES] {x=' '+next_byte(&state)%95}
    for i:=BLOCK_BYTES;i<2*BLOCK_BYTES;i+=2 {
        write16(&raw[i],value)
        value+=u16(next_byte(&state))-128
    }
    fill(raw[2*BLOCK_BYTES:],.Records,39)
    n,err:=encode(&e,.Fast,raw,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    header:=3+read_size(wire)
    second:=wire[header+3:]
    testing.expect(t,second[0]&FILTERED!=0 && second[1]==2 && second[2]==2)
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    testing.expect(t,string(out)==string(raw))
}

@(private="file")
branch_sample :: proc "contextless" (src:[]u8,kind:u8) {
    for at:=0;at+8<=len(src);at+=8 {
        i:=at/8
        target:=0x40000+(i%7)*64
        if kind==ARM_BRANCH {
            op:=u32(0x14000000)|u32(i&1)<<31
            put_column(src,i*2,op|(u32(target-at/4)&0x03ffffff))
            put_column(src,i*2+1,0xd503201f)
        } else {
            src[at],src[at+1]=0x90,0xe8|u8(i&1)
            put_column(src[at+2:],0,u32(target-at-6))
            src[at+6],src[at+7]=0x90,0x90
        }
    }
}

@(test)
relative_branches_wrap_at_instruction_and_vector_boundaries :: proc(t:^testing.T) {
    storage,original:[4098]u8
    for kind in ([2]u8{X86_BRANCH,ARM_BRANCH}) {
        for n in ([?]int{0,1,4,15,16,17,63,64,65,68,69,129,133,4096}) {
            src:=storage[1:][:n]
            fill(storage[:],.Random,u32(n+1))
            branch_sample(src,kind)
            original=storage
            branch_targets(src,kind,false)
            if n>=69 {
                if kind==ARM_BRANCH {testing.expect_value(t,column_word(src,2),u32(0x94040040))}
                else {testing.expect_value(t,column_word(src[2:],0),u32(0x40000))}
            }
            branch_targets(src,kind,true)
            testing.expect(t,storage==original)
        }
    }
    for i in 58..=66 {
        for v in ([?]u32{0,0x07ffffff,0x08000000,0xf7ffffff,0xf8000000,0xffffffff}) {
            storage={}
            storage[i],storage[i+1]=0x0f,0x86
            put_column(storage[i+2:],0,v)
            storage[i+6]=0xe9
            storage[i+11],storage[i+12]=0x8d,0x05
            original=storage
            branch_targets(storage[:],X86_BRANCH,false)
            shifted:=u32(i32((v+u32(i+6))<<4)>>4) if v+0x08000000<0x10000000 else v
            testing.expect_value(t,column_word(storage[i+2:],0),shifted)
            testing.expect_value(t,column_word(storage[i+7:],0),u32(i+11))
            testing.expect_value(t,column_word(storage[i+13:],0),u32(i+17))
            branch_targets(storage[:],X86_BRANCH,true)
            testing.expect(t,storage==original)
        }
    }
}

@(test)
branch_runs_share_history_reset_and_retry_allocation :: proc(t:^testing.T) {
    src:=make([]u8,2*BLOCK_BYTES+16384)
    dst:=make([]u8,len(src))
    wire:=make([]u8,bound(len(src)))
    defer {delete(src);delete(dst);delete(wire)}
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    for kind in ([2]u8{X86_BRANCH,ARM_BRANCH}) {
        branch_sample(src[:2*BLOCK_BYTES],kind)
        copy(src[2*BLOCK_BYTES:],src[8192:])
        if !testing.expect_value(t,run_kind(src[:BLOCK_BYTES]),kind) {return}
        budget:=Allocation_Budget{context.allocator,32}
        e:Encoder
        encoder_init(&e,{allocate_budget,&budget})
        defer encoder_destroy(&e)
        _,warm:=encode(&e,.Fast,src[:BLOCK_BYTES+1],wire)
        if !testing.expect_value(t,warm,Error.None) {return}
        budget.remaining=0
        size,failed:=encode(&e,.Fast,src,wire)
        testing.expect_value(t,failed,Error.Out_Of_Memory)
        testing.expect_value(t,size,0)
        budget.remaining=32
        for p in Profile {
            n,err:=encode(&e,p,src,wire)
            if !testing.expect_value(t,err,Error.None) {return}
            next:=3+read_size(wire)
            for start in ([2]int{3,next+3}) {
                testing.expect_value(t,wire[start]&RUN_MASK,kind)
            }
            if !testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.None) {return}
            testing.expect(t,string(src)==string(dst))
            for cut in ([?]int{2,3,next,next+3,n-1}) {
                testing.expect_value(t,decode(&d,MDC4,wire[:cut],dst),Error.Corrupt)
            }
        }
    }
}

@(test)
large_window_match_needs_an_explicit_header_and_retries_oom :: proc(t:^testing.T) {
    first:=WINDOW+1+BLOCK_BYTES
    src:=make([]u8,first+(32<<10))
    dst:=make([]u8,len(src))
    wire:=make([]u8,bound(len(src)))
    defer {delete(src);delete(dst);delete(wire)}
    fill(src[37:][:len(src)-first],.Random,3003)
    copy(src[first:],src[37:])
    budget:=Allocation_Budget{context.allocator,32}
    e:Encoder
    encoder_init(&e,{allocate_budget,&budget})
    defer encoder_destroy(&e)
    _,warm:=encode(&e,.Ultra,src[:WINDOW+1],wire)
    if !testing.expect_value(t,warm,Error.None) {return}
    testing.expect(t,e.mdc.far_table==nil && e.mdc.far_match==nil)
    for remaining in ([2]int{0,1}) {
        budget.remaining=remaining
        n,err:=encode(&e,.Ultra,src,wire)
        testing.expect_value(t,err,Error.Out_Of_Memory)
        testing.expect_value(t,n,0)
    }
    budget.remaining=32
    n,err:=encode(&e,.Ultra,src,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    start:=0
    for _ in 0..<first/BLOCK_BYTES {start+=3+read_size(wire[start:])}
    if !testing.expect(t,wire[start]&WIDE!=0 && n-start<64) {return}
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.None)
    testing.expect(t,string(src)==string(dst))
    wire[start]&=~WIDE
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.Corrupt)
    budget.remaining=0
    m,again:=encode(&e,.Ultra,src,wire)
    testing.expect_value(t,again,Error.None)
    testing.expect_value(t,m,n)
    testing.expect_value(t,decode(&d,MDC4,wire[:m],dst),Error.None)
    testing.expect(t,string(src)==string(dst))
}

@(private="file")
wide_sample :: proc "contextless" (wire:[]u8,blocks,distance:int) -> int {
    at:=0
    for i in 0..<blocks {
        start:=at+3
        at=start+copy(wire[start:],[]u8{1,1,1,1,1,1,0,3,63,0,u8(i%251+1)})
        at+=length_write(wire[at:],BLOCK_BYTES-1-MATCH_ESCAPE)
        write_size(wire[start-3:],at-start)
    }
    slot:=u8(OFFSET_CLASSES-1+(distance>>WINDOW_BITS))
    at+=copy(wire[at:],[]u8{1|WIDE,1,0,1,1,0,0,0,22,slot})
    write_size(wire[at:],distance&WINDOW)
    return at+3
}

@(test)
wide_distance_limits_and_small_frames_use_one_decoder_allocation :: proc(t:^testing.T) {
    blocks:=(FAR_WINDOW+1)/BLOCK_BYTES
    wire:=make([]u8,20*blocks)
    out:=make([]u8,FAR_WINDOW+26)
    defer {delete(wire);delete(out)}
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    d:Decoder
    tracker:=mem.tracking_allocator(&tracking)
    if !testing.expect_value(t,decoder_init(&d,tracker),Error.None) {return}
    defer decoder_destroy(&d)
    testing.expect_value(t,size_of(Decode_Work),153924)
    allocations:=tracking.total_allocation_count
    testing.expect_value(t,allocations,i64(1))
    n:=wide_sample(wire,blocks,FAR_WINDOW)
    for _ in 0..<3 {
        block:=wire[3:][:read_size(wire)]
        testing.expect_value(t,decode(&d,MDC4,block,out[:BLOCK_BYTES]),Error.None)
    }
    testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.None)
    for b in out[FAR_WINDOW+1:] {testing.expect_value(t,b,u8(1))}
    for index in ([?]int{n-4,n-1}) {
        old:=wire[index]
        wire[index]=255
        testing.expect_value(t,decode(&d,MDC4,wire[:n],out),Error.Corrupt)
        wire[index]=old
    }
    m:=wide_sample(wire,(WINDOW+1)/BLOCK_BYTES,WINDOW+2)
    short:=out[:WINDOW+26]
    testing.expect_value(t,decode(&d,MDC4,wire[:m],short),Error.Corrupt)
    for cut in 1..=4 {testing.expect_value(t,decode(&d,MDC4,wire[:m-cut],short),Error.Corrupt)}
    testing.expect_value(t,tracking.total_allocation_count,allocations)
}

@(test)
integer_columns_preserve_partial_records_and_wrapping_deltas :: proc(t:^testing.T) {
    src,buf,out:[8195]u8
    fill(src[:],.Random,13)
    for n in ([?]int{0,1,2,3,4,5,8,12,16,63,64,128,513,len(src)}) {
        for stride in ([?]int{1,2,3,6,7,32}) {
            field_deltas(src[:n],buf[:n],stride,false)
            field_deltas(buf[:n],out[:n],stride,true)
            testing.expect(t,string(out[:n])==string(src[:n]))
        }
        for i:=0;i<n/4;i+=4 {put_column(src[:],i,u32((i%17+3)*4))}
        m:=n&~3
        record_columns(src[:m],buf[:m],false)
        record_columns(buf[:m],out[:m],true)
        testing.expect(t,string(out[:m])==string(src[:m]))
    }
}

@(test)
word_dictionary_validates_units_and_descriptor :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    out:[20]u8
    wire:=[?]u8{1,1,4,1,1,4,65,0,1,4<<5|13,OFFSET_DICT,'a','b','c','d'}
    testing.expect_value(t,decode(&d,MDC4,wire[:],out[:]),Error.None)
    testing.expect_value(t,string(out[:]),"abcdabcdabcdabcdabcd")
    for index in ([?]int{0,6,8,10}) {
        bad:=wire
        bad[index]=255
        testing.expect_value(t,decode(&d,MDC4,bad[:],out[:]),Error.Corrupt)
    }
    for desc in ([?]u8{33,63,64,97,127}) {
        wire[6]=desc
        testing.expect_value(t,decode(&d,MDC4,wire[:],out[:]),Error.Corrupt)
    }
}

@(test)
fixed_integer_rows_restore_original_cross_block_history :: proc(t:^testing.T) {
    src:=make([]u8,BLOCK_BYTES+16384)
    dst:=make([]u8,len(src))
    wire:=make([]u8,bound(len(src)))
    defer {delete(src);delete(dst);delete(wire)}
    for i in 0..<BLOCK_BYTES/16 {
        put_column(src,4*i,u32(4<<16|i%16))
        for j in 1..=3 {put_column(src,4*i+j,u32(i*3+j))}
    }
    copy(src[BLOCK_BYTES:],src[64<<10:])
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    n,err:=encode(&e,.Ultra,src,wire)
    if !testing.expect_value(t,err,Error.None) {return}
    if !testing.expect(t,wire[3]&FILTERED!=0 && wire[5]==FIELD_DELTAS) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.None)
    testing.expect(t,string(src)==string(dst))
    tail:=wire[3+read_size(wire):n]
    testing.expect_value(t,decode(&d,MDC4,tail,dst[BLOCK_BYTES:]),Error.Corrupt)
    for bad in ([?]u8{0,1,3,6,127,129}) {
        wire[4]=bad
        testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.Corrupt)
    }
}

@(private="file")
shared_literals :: proc(e:^Encoder,src,wire:[]u8) -> (int,int) {
    _,err:=encode(e,.Fast,src[:BLOCK_BYTES],wire)
    if err!=.None {return 0,0}
    w:=e.mdc
    w.sequence_count=0
    at:=0
    for first:=0;first<len(src);first+=BLOCK_BYTES {
        block:=src[first:][:BLOCK_BYTES]
        copy(w.literals,block)
        more:=first+BLOCK_BYTES<len(src)
        body:=at+3*int(more)
        s:=Entropy_Streams{literals=BLOCK_BYTES}
        n:=write_entropy(w,&s,wire[body:][:BLOCK_BYTES+1],block,0,.Ultra)
        if n==0 {return 0,0}
        if more {write_size(wire[at:],n)}
        at=body+n
    }
    return join_tables(w,len(src),wire[:at]),at
}

@(test)
joint_huffman_tree_includes_symbols_first_seen_in_the_next_block :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    encoder_init(&e)
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    src:=make([]u8,2*BLOCK_BYTES)
    dst:=make([]u8,len(src))
    wire:=make([]u8,bound(len(src)))
    defer {delete(src);delete(dst);delete(wire)}
    fill(src[:BLOCK_BYTES],.Palette,4001)
    copy(src[BLOCK_BYTES:],src[:BLOCK_BYTES])
    for &v in src {if v>=62 {v=0}}
    src[0],src[BLOCK_BYTES],src[len(src)-1]=62,62,63
    n,old:=shared_literals(&e,src,wire)
    if !testing.expectf(t,n>0 && n<old,"joint %d separate %d",n,old) {return}
    second:=3+read_size(wire)
    s:Entropy_Streams
    _,valid:=read_entropy(&s,wire[second+1:n],BLOCK_BYTES,false,false,false)
    if !testing.expect(t,valid) {return}
    lit:=s.packed[.Literal]
    if !testing.expect(t,len(lit)>16 && lit[0]==0 && lit[1]==0) {return}
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.None)
    testing.expect(t,string(src)==string(dst))
    testing.expect_value(t,decode(&d,MDC4,wire[second:n],dst[BLOCK_BYTES:]),Error.Corrupt)
    for cut in ([?]int{1,second-1,second,second+1,n-1}) {
        testing.expect_value(t,decode(&d,MDC4,wire[:cut],dst),Error.Corrupt)
    }
    lit[2],lit[3]=0,0
    testing.expect_value(t,decode(&d,MDC4,wire[:n],dst),Error.Corrupt)
}

@(test)
repeat_huffman_requires_a_valid_table_and_exact_lane_endpoints :: proc(t:^testing.T) {
    d:Decoder
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)
    w:Huff_Work
    raw,buf,repeated,out,check:[4096]u8
    fill(raw[:],.Palette,39)
    for n in ([?]int{512,HUF_EIGHT-1,HUF_EIGHT,len(raw)}) {
        first,err:=huf_compress(&w,raw[:n],buf[:],11)
        if !testing.expect(t,err==.None && first>2) {return}
        m:=huf_payload(&w,raw[:n],repeated[:],0)
        if !testing.expect(t,m>2 && m<first) {return}
        prior:[]u8
        _,missing:=unpack_symbols(d.mdc,repeated[:m],out[:n],&prior)
        testing.expect(t,!missing)
        _,valid:=unpack_symbols(d.mdc,buf[:first],out[:n],&prior)
        if !testing.expect(t,valid) {return}
        for cut in ([?]int{2,3,7,m-1}) {
            _,ok:=unpack_symbols(d.mdc,repeated[:cut],out[:n],&prior)
            if ok {
                // A shorter last lane can encode a different complete sequence.
                written:=huf_payload(&w,out[:n],check[:],0)
                testing.expect(t,cut==m-1 && written==cut &&
                    string(repeated[:cut])==string(check[:cut]))
            }
        }
        last:=repeated[m-1]
        repeated[m-1]=0
        _,invalid:=unpack_symbols(d.mdc,repeated[:m],out[:n],&prior)
        testing.expect(t,!invalid)
        repeated[m-1]=last
        out={}
        _,ok:=unpack_symbols(d.mdc,repeated[:m],out[:n],&prior)
        testing.expect(t,ok && string(raw[:n])==string(out[:n]))
        unpack_symbols(d.mdc,raw[:n],out[:n],&prior)
        _,stale:=unpack_symbols(d.mdc,repeated[:m],out[:n],&prior)
        testing.expect(t,!stale)
    }
}

@(test)
multiblock_shared_tables_runs_and_wide_offsets_survive_hostile_mutations :: proc(t:^testing.T) {
    e:Encoder
    d:Decoder
    if !testing.expect_value(t,encoder_init(&e),Error.None) {return}
    defer encoder_destroy(&e)
    if !testing.expect_value(t,decoder_init(&d),Error.None) {return}
    defer decoder_destroy(&d)

    // 1. Multi-block shared-table frame (2 blocks) + multi-block x86 branch run (2 blocks).
    two_blocks:=make([]u8,2*BLOCK_BYTES)
    guarded:=make([]u8,len(two_blocks)+2)
    out:=guarded[1:len(guarded)-1]
    packed:=make([]u8,bound(len(two_blocks)))
    mutated:=make([]u8,len(packed))
    defer {delete(two_blocks);delete(guarded);delete(packed);delete(mutated)}
    guarded[0],guarded[len(guarded)-1]=0xa5,0x5a

    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    original:=context.allocator
    state:=u32(0x71b39e5d)

    // Case A: adjacent blocks that share a joint Huffman literal table.
    fill(two_blocks[:BLOCK_BYTES],.Palette,4001)
    copy(two_blocks[BLOCK_BYTES:],two_blocks[:BLOCK_BYTES])
    for &v in two_blocks {if v>=62 {v=0}}
    two_blocks[0],two_blocks[BLOCK_BYTES],two_blocks[len(two_blocks)-1]=62,62,63
    na,err:=encode(&e,.Ultra,two_blocks,packed)
    if !testing.expect(t,err==.None && na>0) {return}

    // Case B: multi-block x86-64 branch-filtered run.
    for i:=0;i+8<=len(two_blocks);i+=8 {
        two_blocks[i]=0x48
        two_blocks[i+1]=0x89
        two_blocks[i+2]=0xe5
        two_blocks[i+3]=0xe8
        rel:=u32(0x1000-i)
        two_blocks[i+4]=u8(rel)
        two_blocks[i+5]=u8(rel>>8)
        two_blocks[i+6]=u8(rel>>16)
        two_blocks[i+7]=u8(rel>>24)
    }
    packed_b:=make([]u8,bound(len(two_blocks)))
    defer delete(packed_b)
    nb,err_b:=encode(&e,.Balanced,two_blocks,packed_b)
    if !testing.expect(t,err_b==.None && nb>0) {return}

    // Case C: >4 MiB frame exercising wide LDM offsets (>WINDOW).
    wide_len:=WINDOW+2*BLOCK_BYTES
    wide_src:=make([]u8,wide_len)
    wide_out:=make([]u8,wide_len)
    wide_packed:=make([]u8,bound(wide_len))
    wide_mut:=make([]u8,len(wide_packed))
    defer {delete(wide_src);delete(wide_out);delete(wide_packed);delete(wide_mut)}
    for i in 0..<wide_len {wide_src[i]=u8((i*73+19)~(i>>7))}
    // Copy a 64 KiB block from start to past 4 MiB so LDM emits wide offsets.
    copy(wide_src[WINDOW+BLOCK_BYTES:][:65536],wide_src[:65536])
    nw,err_w:=encode(&e,.Ultra,wide_src,wide_packed)
    if !testing.expect(t,err_w==.None && nw>0) {return}

    // Mutate all three multi-block frames under zero-allocation tracking.
    context.allocator=mem.tracking_allocator(&tracking)
    for trial in 0..<4096 {
        src_wire:=packed[:na] if trial&1==0 else packed_b[:nb]
        n:=len(src_wire)
        copy(mutated[:n],src_wire)
        s0:=int(next_byte(&state))<<8|int(next_byte(&state))
        size:=n if trial%4!=0 else 1+s0%n
        for _ in 0..<3 {
            idx:=(int(next_byte(&state))<<16|int(next_byte(&state))<<8|int(next_byte(&state)))%size
            mutated[idx]~=next_byte(&state)|1
        }
        decode(&d,MDC4,mutated[:size],out)
    }
    for trial in 0..<512 {
        copy(wide_mut[:nw],wide_packed[:nw])
        s0:=int(next_byte(&state))<<8|int(next_byte(&state))
        size:=nw if trial%3!=0 else 1+s0%nw
        for _ in 0..<4 {
            idx:=(int(next_byte(&state))<<16|int(next_byte(&state))<<8|int(next_byte(&state)))%size
            wide_mut[idx]~=next_byte(&state)|1
        }
        decode(&d,MDC4,wide_mut[:size],wide_out)
    }
    res_w:=decode(&d,MDC4,wide_packed[:nw],wide_out)
    context.allocator=original

    testing.expect_value(t,guarded[0],u8(0xa5))
    testing.expect_value(t,guarded[len(guarded)-1],u8(0x5a))
    testing.expect_value(t,res_w,Error.None)
    testing.expect(t,string(wide_out)==string(wide_src))
    testing.expect_value(t,tracking.total_allocation_count,i64(0))
}
