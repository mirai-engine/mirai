#+private
package data

import "base:intrinsics"

HUF_GROUPS :: 1

huf_read_stats :: proc "contextless" (src:[]u8,weights:^[256]u8,
    ranks:^[HUF_TABLELOG_MAX+1]u32) -> (head:int,n,log:u32) {
    if len(src)<2 {return 0,0,0}
    size:=int(src[0])
    count:=0
    if size==HUF_GROUPS {
        count=int(src[1])
        if count==0 {return 0,0,0}
        size=2+(count+15)/16
        if size>len(src) || ((count-1)&8==0 && src[size-1]>=16) {return 0,0,0}
        for i:=0;i<count;i+=8 {
            code:=(src[2+i/16]>>uint((i/2)&4))&15
            if code==0 {continue}
            lo,width:=code&3,int(code>>2)
            if code==15 {lo,width=0,4}
            // A jump table follows even a short group.
            if len(src)-size<4 {return 0,0,0}
            word:=u32(intrinsics.unaligned_load((^u32le)(&src[size])))
            mask:=(u32(1)<<uint(width))-1
            #unroll for j in 0..<8 {weights[i+j]=lo+u8((word>>uint(j*width))&mask)}
            size+=width
        }
        for v in weights[count:(count+7)&~7] {if v!=0 {return 0,0,0}}
        size-=1
    } else if size>=3 {
        count=size-2
        size=(count+1)/2
        if size>=len(src) || (count&1!=0 && src[size]&15!=0) {return 0,0,0}
        for i in 0..<count {
            weights[i]=(src[1+i/2]>>uint(4-4*(i&1)))&15
        }
    } else {
        return 0,0,0
    }

    total:=0
    for weight in weights[:count] {
        if weight>HUF_TABLELOG_MAX {return 0,0,0}
        ranks[weight]+=1
        total+=(1<<weight)>>1
    }
    if total==0 {return 0,0,0}
    log=u32(high_bit(total)+1)
    if log>HUF_TABLELOG_MAX {return 0,0,0}
    rest:=(1<<log)-total
    if rest&(rest-1)!=0 {return 0,0,0}
    last:=high_bit(rest)+1
    weights[count]=u8(last)
    ranks[last]+=1
    if ranks[1]<2 || ranks[1]&1!=0 {return 0,0,0}
    return size+1,u32(count+1),log
}
