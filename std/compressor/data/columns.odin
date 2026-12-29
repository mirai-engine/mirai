package data

import "base:intrinsics"

// Length-prefixed word records. The high half of the first word gives
// the width, the low byte chooses the group. Unrecognized words stand alone.
@(private="file")
row_width :: #force_inline proc "contextless" (head:u32,remaining:int) -> int {
    width:=int(head>>16)
    return min(remaining,width) if width>=1 && width<=32 else 1
}

@(private)
column_word :: #force_inline proc "contextless" (src:[]u8,i:int) -> u32 {
    return u32(intrinsics.unaligned_load((^u32le)(&src[i*4])))
}

@(private)
put_column :: #force_inline proc "contextless" (dst:[]u8,i:int,x:u32) {
    intrinsics.unaligned_store((^u32le)(&dst[i*4]),u32le(x))
}

@(private)
is_word_stream :: proc "contextless" (src:[]u8) -> bool {
    if len(src)<2048 || len(src)%4!=0 {return false}
    valid:=0
    for i in 0..<4 {
        start:=len(src)/16*i
        at:=0
        for at<128 {
            head:=column_word(src,start+at)
            width:=row_width(head,128-at)
            if width>1 && head&65535<1024 {valid+=width}
            at+=width
        }
    }
    return valid>=384
}

// Seven operands have independent cursors. Longer records share the
// last cursor for everything after the seventh. A whole block fits in u16.
#assert(BLOCK_BYTES/4<=max(u16))
@(private="file")
Columns :: [256*8]u16

@(private="file")
Steps :: #simd[8]u16

@(private="file")
column_steps :: #force_inline proc "contextless" (width:int) -> Steps {
    x:=Steps(u16(width))
    return -intrinsics.simd_lanes_lt(Steps{1,2,3,4,5,6,7,8},x)
}

// The same census bounds all cursors. No part of the wire is trusted
// to supply a start position, length or destination.
@(private="file")
column_starts :: proc "contextless" (src:[]u8,offsets:^Columns,$READ:bool) -> int #no_bounds_check {
    n:=len(src)/4
    count:=0
    for at:=0;at<n; {
        word:=column_word(src,count if READ else at)
        width:=row_width(word,n-at)
        base:=int(word&255)*8
        prev:=intrinsics.unaligned_load((^Steps)(&offsets[base]))
        next:=prev+column_steps(width)
        intrinsics.unaligned_store((^Steps)(&offsets[base]),next)
        offsets[base+7]+=u16(max(0,width-9))
        at+=width
        count+=1
    }
    end:=u16(count)
    for i in 0..<256 {
        a:=intrinsics.unaligned_load((^Steps)(&offsets[i*8]))
        a+=intrinsics.simd_shuffle(Steps{},a,7,8,9,10,11,12,13,14)
        a+=intrinsics.simd_shuffle(Steps{},a,6,7,8,9,10,11,12,13)
        a+=intrinsics.simd_shuffle(Steps{},a,4,5,6,7,8,9,10,11)
        a+=Steps(end)
        x:=intrinsics.simd_shuffle(Steps(end),a,7,8,9,10,11,12,13,14)
        intrinsics.unaligned_store((^Steps)(&offsets[i*8]),x)
        end=intrinsics.simd_extract(a,7)
    }
    return count
}

@(private)
group_words :: proc "contextless" (src,tmp,dst:[]u8) {
    offsets:Columns
    count:=column_starts(src,&offsets,false)
    at,i:=0,0
    n:=len(src)/4
    for at<n {
        word:=column_word(src,at)
        put_column(dst,i,word)
        i+=1
        width:=row_width(word,n-at)
        base:=int(word&255)*8
        for j in 1..<width {
            k:=base+min(j-1,7)
            put_column(tmp,int(offsets[k]),column_word(src,at+j))
            offsets[k]+=1
        }
        at+=width
    }
    prev:=u32(0)
    for j in count..<n {
        x:=column_word(tmp,j)
        d:=x-prev
        put_column(tmp,j,(d<<1)~(0-(d>>31)))
        prev=x
    }
    reorder(tmp[count*4:],dst[count*4:],4,false,0,false)
}

@(private)
ungroup_words :: proc "contextless" (dst,tmp:[]u8) #no_bounds_check {
    offsets:Columns
    count:=column_starts(dst,&offsets,true)
    copy(tmp[:count*4],dst[:count*4])
    reorder(dst[count*4:],tmp[count*4:len(dst)],4,true,0,false)
    n:=len(dst)/4
    i:=count
    V :: #simd[4]u32
    carry:V
    for ;i+4<=n;i+=4 {
        z:=intrinsics.unaligned_load((^V)(&tmp[i*4]))
        x:=intrinsics.simd_shr(z,1)~(-(z&1))
        x+=intrinsics.simd_shuffle(V{},x,3,4,5,6)
        x+=intrinsics.simd_shuffle(V{},x,2,3,4,5)
        x+=carry
        carry=intrinsics.simd_shuffle(x,x,3,3,3,3)
        intrinsics.unaligned_store((^V)(&tmp[i*4]),x)
    }
    prev:=intrinsics.simd_extract(carry,0)
    for ;i<n;i+=1 {
        z:=column_word(tmp,i)
        prev+=(z>>1)~(0-(z&1))
        put_column(tmp,i,prev)
    }
    at:=0
    for j in 0..<count {
        head:=column_word(tmp,j)
        put_column(dst,at,head)
        width:=row_width(head,n-at)
        base:=int(head&255)*8
        if at+5<=n && width<=9 {
            // Every offset is at most n. The extra word is padding for unused columns.
            #unroll for k in 0..<4 {
                put_column(dst,at+k+1,column_word(tmp,int(offsets[base+k])))
            }
            for k in 5..<width {
                put_column(dst,at+k,column_word(tmp,int(offsets[base+k-1])))
            }
            a:=intrinsics.unaligned_load((^Steps)(&offsets[base]))
            intrinsics.unaligned_store((^Steps)(&offsets[base]),a+column_steps(width))
            at+=width
            continue
        }
        for k in 1..<width {
            idx:=base+min(k-1,7)
            put_column(dst,at+k,column_word(tmp,int(offsets[idx])))
            offsets[idx]+=1
        }
        at+=width
    }
}
