package data

import "base:intrinsics"

// A run shares transformed history. Its final inverse restores the ordinary
// history before the first untransformed block can refer to it.
@(private) X86_BRANCH :: u8(64)
@(private) ARM_BRANCH :: X86_BRANCH|WORD_ROWS
@(private) BYTE_ROWS :: X86_BRANCH|FILTERED
@(private) RUN_MASK :: X86_BRANCH|WORD_ROWS|FILTERED
@(private) RUN_LIMIT :: 128<<20

@(private)
run_kind :: proc "contextless" (src:[]u8,prior:u8=0) -> u8 {
    if is_word_stream(src) {return WORD_ROWS}
    if is_record_stream(src) {return BYTE_ROWS}
    if len(src)<4096 {return 0}
    calls,arm,prefix:Bytes16
    for i in 0..<16 {
        base:=(i*((len(src)-68)/15))&~3
        #unroll for j in 0..<4 {
            at:=base+16*j
            x:=intrinsics.unaligned_load((^Bytes16)(&src[at]))
            hi:=intrinsics.unaligned_load((^Bytes16)(&src[at+4]))
            prefix-=intrinsics.simd_lanes_eq(x&0xfb,Bytes16(0x48))
            calls-=intrinsics.simd_lanes_eq(x&0xfe,Bytes16(0xe8))&
                   intrinsics.simd_lanes_lt(hi+8,Bytes16(16))
            arm-=intrinsics.simd_lanes_eq(x&0x7f,Bytes16(0x14))|
                 intrinsics.simd_lanes_eq(x&0x7f,Bytes16(0x17))
        }
    }
    n:=sample_sum(calls)
    if n>=5 || sample_sum(prefix)>=32 && (prior==X86_BRANCH || n!=0) {return X86_BRANCH}
    if sample_sum(arm&Bytes16{0,0,0,255,0,0,0,255,0,0,0,255,0,0,0,255})>=12 {
        return ARM_BRANCH
    }
    return 0
}

@(private)
branch_targets :: proc "contextless" (src:[]u8,kind:u8,$READ:bool) #no_bounds_check {
    if kind==ARM_BRANCH {
        V :: #simd[4]u32
        pc:=V{0,1,2,3}
        for i:=0;i+16<=len(src);i+=16 {
            p:=(^V)(&src[i])
            x:=intrinsics.unaligned_load(p)
            op:=intrinsics.simd_lanes_eq(x&0x7c000000,V(0x14000000))
            y:=x-pc if READ else x+pc
            intrinsics.unaligned_store(p,x~((x~y)&op&0x03ffffff))
            pc+=4
        }
        return
    }
    // E8/E9, near conditional branches and RIP-relative loads or stores.
    // Always consume the displacement, even on an out-of-range value.
    // The final high byte is in 00..07 or f8..ff after a translation.
    // It cannot be a two-byte prefix, so the next direct branch may use it.
    skip:=0
    for i:=0;i+69<=len(src);i+=64 {
        hits:u64
        #unroll for j in 0..<4 {
            x:=intrinsics.unaligned_load((^Bytes16)(&src[i+16*j]))
            y:=intrinsics.unaligned_load((^Bytes16)(&src[i+16*j+1]))
            direct:=intrinsics.simd_lanes_eq(y&0xfe,Bytes16(0xe8))
            near:=intrinsics.simd_lanes_eq(x,Bytes16(0x0f))&
                  intrinsics.simd_lanes_eq(y&0xf0,Bytes16(0x80))
            rip:=intrinsics.simd_lanes_eq(x&0xf9,Bytes16(0x89))&
                 intrinsics.simd_lanes_eq(y&0xc7,Bytes16(5))
            hits|=u64(transmute(u16)intrinsics.simd_extract_msbs(direct|near|rip))<<uint(j*16)
        }
        hits&=~u64(0)<<uint(skip&63)
        last:=0
        for hits!=0 {
            lane:=int(intrinsics.count_trailing_zeros(hits))
            hits&=~u64(31)<<uint(lane&63)
            last=lane+6
            end:=i+last
            p:=(^u32)(&src[end-4])
            v:=intrinsics.unaligned_load(p)
            // Modular translation of signed 28-bit values is a bijection
            // on that range. All other operands stay outside it.
            z:=v-u32(end) if READ else v+u32(end)
            v=u32(i32(z<<4)>>4) if v+0x08000000<0x10000000 else v
            intrinsics.unaligned_store(p,v)
        }
        skip=max(0,last-65)
    }
}

@(private)
undo_run :: proc "contextless" (bytes:[]u8,kind:u8,w:^Decode_Work) {
    if kind==X86_BRANCH || kind==ARM_BRANCH {
        branch_targets(bytes,kind,true)
        return
    }
    for i:=0;i<len(bytes);i+=BLOCK_BYTES {
        block:=bytes[i:min(len(bytes),i+BLOCK_BYTES)]
        if kind==WORD_ROWS {
            ungroup_words(block,w.symbols[:len(block)+4])
        } else {
            tmp:=w.symbols[:len(block)]
            copy(tmp,block)
            record_columns(tmp,block,true)
        }
    }
}

@(private="file")
encode_run :: proc(e:^Encoder,profile:Profile,src,best:[]u8,kind:u8,more:bool) -> ([]u8,Error) {
    w,n:=e.mdc,len(src)
    trial:=best
    block:[]u8
    if n<=BLOCK_BYTES {
        block=w.filtered[:n]
    } else {
        if grow_scratch(&w.transformed,n+len(best),e.allocator)!=.None {return nil,.Out_Of_Memory}
        block=w.transformed[:n]
        trial=w.transformed[n:n+len(best)]
    }
    if kind==X86_BRANCH || kind==ARM_BRANCH {
        copy(block,src)
        branch_targets(block,kind,false)
    } else {
        for i:=0;i<n;i+=BLOCK_BYTES {
            end:=min(n,i+BLOCK_BYTES)
            if kind==WORD_ROWS {
                group_words(src[i:end],w.literals[:end-i],block[i:end])
            } else {
                record_columns(src[i:end],block[i:end],false)
            }
        }
    }
    index_begin(w,n,profile)
    size:=0
    for i:=0;i<n;i+=BLOCK_BYTES {
        end:=min(i+BLOCK_BYTES,n)
        prefix:=3*int(more || end<n)
        if size+prefix>=len(trial) {return best,.None}
        dst:=trial[size+prefix:]
        m:=encode_block(w,profile,block[:end],i,dst[:min(len(dst),end-i+1)])
        if m==0 {return best,.None}
        if prefix!=0 {write_size(trial[size:],m)}
        dst[0]|=kind
        size+=prefix+m
    }
    return trial[:size],.None
}

@(private)
filter_runs :: proc(e:^Encoder,profile:Profile,src,dst:[]u8) -> (int,Error) {
    at,out:=0,0
    for first:=0;first<len(src); {
        last:=min(first+BLOCK_BYTES,len(src))
        kind:=run_kind(src[first:last])
        start:=at
        for {
            if last==len(src) {at=len(dst);break}
            at+=3+read_size(dst[at:])
            if kind==0 || last-first>=RUN_LIMIT {break}
            next:=min(last+BLOCK_BYTES,len(src))
            if next-last!=BLOCK_BYTES || run_kind(src[last:next],kind)!=kind {break}
            last=next
        }
        best:=dst[start:at]
        if kind!=0 {
            err:Error
            best,err=encode_run(e,profile,src[first:last],best,kind,last<len(src))
            if err!=.None {return 0,err}
        }
        out+=copy(dst[out:],best)
        first=last
    }
    return out,.None
}
