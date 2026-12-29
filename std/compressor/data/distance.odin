package data

import "base:intrinsics"

@(private="file") SAMPLE_BITS :: 1

@(private)
far_entries :: proc "contextless" (size:int) -> int {
    return 1<<uint(min(FAR_BITS-1,high_bit(size))-SAMPLE_BITS)
}

// A sliding eight-byte fingerprint selects the same sparse positions in both
// copies, independent of alignment. Extend back to the start of the useful run.
@(private)
index_far :: proc "contextless" (w:^Encode_Work,src:[]u8,first:int) #no_bounds_check {
    if len(src)>WINDOW+1 {
        intrinsics.mem_zero(raw_data(w.far_match),(len(src)-first)*size_of(u32))
    }
    covered:=first
    for i:=first;i+8<=len(src);i+=1 {
        h:=hash64(read64(&src[i]),0)
        if h&((1<<SAMPLE_BITS)-1)!=0 {continue}
        slot:=h>>w.far_shift
        entry:=w.far_table[slot]
        // Six tag bits leave the position modulo the full 64 MiB window.
        tag:=h<<24&~u32(FAR_WINDOW)
        w.far_table[slot]=(u32(i)&FAR_WINDOW)|tag
        distance:=(u32(i)-entry)&FAR_WINDOW
        from:=i-int(distance)
        if len(src)<=WINDOW+1 || from<0 || distance<=2*BLOCK_BYTES || i<covered ||
           entry&~u32(FAR_WINDOW)!=tag || read64(&src[i])!=read64(&src[from]) {continue}
        start:=i
        for start>max(first,int(distance)) && src[start-1]==src[start-1-int(distance)] {start-=1}
        w.far_match[start-first]=distance
        covered=i+match_end(src,from,i,8,len(src)-i)
    }
}
