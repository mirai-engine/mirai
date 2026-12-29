#+private
package data

import "base:intrinsics"

HUF_LOOKUP :: 11
Huf_Table :: [1<<HUF_LOOKUP]u16

huf_decompress :: proc "contextless" (table:^Huf_Table,src,dst:[]u8,prior:[]u8=nil) -> bool {
    if prior!=nil {
        if len(dst)>=HUF_EIGHT {return huf_read_table(table,src,dst,8,prior)}
        return huf_read_table(table,src,dst,4,prior)
    }
    if src[0]==0 {return len(dst)>=64 && huf_read_table(table,src[1:],dst,8)}
    return huf_read_table(table,src,dst,4)
}

@(private="file")
huf_read_table :: proc "contextless" (table:^Huf_Table,src,dst:[]u8,$N:int,prior:[]u8=nil) -> bool {
    weights:[256]u8
    ranks:[HUF_TABLELOG_MAX+1]u32
    head,n,log:=huf_read_stats(prior if prior!=nil else src,&weights,&ranks)
    if prior!=nil && head!=0 {head=2}
    if head==0 || log>HUF_LOOKUP || head+3*N-2>len(src) {return false}

    width:=u32(9 if log<=9 else HUF_LOOKUP)
    scale:=width-log
    first:=0
    for i in 1..=int(log) {
        count:=int(ranks[i])<<uint(i-1+int(scale))
        ranks[i]=u32(first)
        first+=count
    }
    if first!=1<<width {return false}
    for weight,symbol in weights[:n] {
        if weight==0 {continue}
        code:=u16(symbol)<<8|u16(log+1-u32(weight))
        start:=ranks[weight]
        end:=start+(1<<uint(u32(weight)-1+scale))
        for &value in table[start:end] {value=code}
        ranks[weight]=end
    }

    low,bits:[N]int
    at:=head+2*(N-1)
    for j in 0..<N {
        count:=len(src)-at
        if j<N-1 {count=int(read16(raw_data(src[head+2*j:])))}
        if count<1 || count>len(src)-at {return false}
        low[j]=at*8
        at+=count
        last:=src[at-1]
        if last==0 {return false}
        bits[j]=(at-1)*8+high_bit(int(last))
    }
    if log<=9 {return huf_unpack(table,src,dst,low,bits,9)}
    return huf_unpack(table,src,dst,low,bits,HUF_LOOKUP)
}

// All lanes read backwards, from their end markers to their exact first bits.
// The weights and jump table occupy at least seven bytes before lane zero.
@(private="file")
huf_unpack :: #force_no_inline proc "contextless" (table:^Huf_Table,src,dst:[]u8,
    low,end:[$N]int,$WIDTH:int) -> bool #no_bounds_check {
    bits:=end
    stride:=(len(dst)+N-1)/N
    common:=len(dst)-(N-1)*stride
    STEP :: 56/WIDTH
    shift :: uint(64-WIDTH)
    word:[N]u64
    cursor:[N]int
    #unroll for j in 0..<N {
        if bits[j]<=low[j] {return false}
        cursor[j]=(bits[j]+7)>>3
        word[j]=(read64(&src[cursor[j]-8])|1)<<uint(-bits[j]&7)
    }
    pos:=0
    for pos+STEP<=common {
        left:=cursor[0]
        #unroll for j in 1..<N {left=min(left,cursor[j])}
        steps:=min((common-pos)/STEP,(left-8)/7)
        if steps==0 {break}
        stop:=pos+steps*STEP
        for ;pos<stop;pos+=STEP {
            #unroll for k in 0..<STEP {
                #unroll for j in 0..<N {
                    entry:=table[word[j]>>shift]
                    dst[j*stride+pos+k]=u8(entry>>8)
                    word[j]<<=uint(entry&63)
                }
            }
            #unroll for j in 0..<N {
                consumed:=int(intrinsics.count_trailing_zeros(word[j]))
                cursor[j]-=consumed>>3
                word[j]=(read64(&src[cursor[j]-8])|1)<<uint(consumed&7)
            }
        }
    }
    #unroll for j in 0..<N {
        bits[j]=cursor[j]*8-int(intrinsics.count_trailing_zeros(word[j]))
    }
    for j in 0..<N {
        for i in pos..<(common if j==N-1 else stride) {
            if bits[j]<=low[j] {return false}
            last:=(bits[j]+7)>>3
            word:=read64(&src[last-8])<<uint(-bits[j]&7)
            entry:=table[word>>shift]
            dst[j*stride+i]=u8(entry>>8)
            bits[j]-=int(entry&15)
        }
        if bits[j]!=low[j] {return false}
    }
    return true
}
