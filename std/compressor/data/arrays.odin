package data

@(private) PARTITIONED :: 2
@(private="file") TILES :: 8

// Find which adjacent tiles should share a table, including the cost of
// describing it. Then slide each surviving boundary by up to half a tile.
@(private="file")
array_cuts :: proc "contextless" (src:[]u8,ends:^[TILES]int) -> int {
    totals:[TILES][256]u32
    for &tile,i in totals {
        for b in src[i*len(src)/TILES:(i+1)*len(src)/TILES] {tile[b]+=1}
    }
    costs:[TILES+1]int
    masks:[TILES+1]u8
    for last in 1..=TILES {
        counts:[256]u32
        costs[last]=max(int)
        for first:=last-1;first>=0;first-=1 {
            size:=last*len(src)/TILES-first*len(src)/TILES
            bits:=size*log_cost(size)
            used:=0
            for &n,j in counts {
                n+=totals[first][j]
                if n==0 {continue}
                used+=1
                bits-=int(n)*log_cost(int(n))
            }
            header:=(40+used/3)*(8*COST_UNIT)
            price:=costs[first]+min(bits+header,size*(8*COST_UNIT))
            if price<costs[last] {
                costs[last]=price
                masks[last]=masks[first]
                if first>0 {masks[last]|=1<<uint(first-1)}
            }
        }
    }
    if masks[TILES]==0 {return 1}
    left:[256]int
    n,start:=0,0
    for last in 1..=TILES {
        if last!=TILES && masks[TILES]&(1<<uint(last-1))==0 {continue}
        end:=last*len(src)/TILES
        right:[256]int
        for tile in totals[start:last] {
            for count,j in tile {right[j]+=int(count)}
        }
        total:=log_cost(end-start*len(src)/TILES+128)
        for &count in right {count=min(11*COST_UNIT,total-log_cost(2*count+1)+COST_UNIT)}
        if n>0 {
            mid:=ends[n-1]
            radius:=len(src)/(2*TILES)-MIN_HUFF
            // Moving a symbol from right to left costs its price difference.
            best,price:=0,0
            for i in mid..<mid+radius {
                b:=src[i]
                price+=left[b]-right[b]
                if price<best {best,ends[n-1]=price,i+1}
            }
            price=0
            for i:=mid-1;i>=mid-radius;i-=1 {
                b:=src[i]
                price+=right[b]-left[b]
                if price<best {best,ends[n-1]=price,i}
            }
        }
        ends[n]=end
        n+=1
        left,start=right,last
    }
    return n
}

@(private)
pack_symbols :: proc "contextless" (w:^Huff_Work,src,dst:[]u8,saving:int,split:=false) -> []u8 {
    base:=pack_simple(w,src,dst,saving)
    if !split || len(src)<4096 || len(base)<96 {return base}
    ends:[TILES]int
    count:=array_cuts(src,&ends)
    if count==1 {return base}
    header:[2+6*(TILES-1)]u8
    header[0],header[1]=PARTITIONED,u8(count)
    start,at,h:=0,0,2
    for end in ends[:count] {
        part:=src[start:end]
        encoded:=pack_simple(w,part,dst[at:][:len(part)],1)
        if end!=len(src) {
            h+=length_write(header[h:],len(part))
            h+=length_write(header[h:],len(encoded))
        }
        at+=copy(dst[at:],encoded)
        start=end
    }
    if at+h+max(24,saving/8)<len(base) && at+h<=len(src)-saving {
        copy(dst[h:],dst[:at])
        copy(dst,header[:h])
        return dst[:h+at]
    }
    if len(base)==len(src) {return src}
    return pack_simple(w,src,dst,saving)
}

@(private)
unpack_symbols :: proc "contextless" (w:^Decode_Work,src,dst:[]u8,
    previous:^[]u8=nil) -> ([]u8,bool) {
    if previous!=nil {
        if len(src)<len(dst) && len(src)>1 && src[0]!=PARTITIONED {
            if src[0]==0 && src[1]==0 {
                if previous^==nil || len(dst)<MIN_HUFF {return nil,false}
                return dst,huf_decompress(&w.table,src,dst,previous^)
            }
            previous^=src[int(src[0]==0):]
        } else {previous^=nil}
    }
    if len(src)>=len(dst) || len(src)<2 || src[0]!=PARTITIONED {
        return unpack_simple(w,src,dst)
    }
    count:=int(src[1])
    if count<2 || count>TILES || len(dst)<4096 {return nil,false}
    raw,wire:[TILES]int
    at,left,used:=2,len(dst),0
    for i in 0..<count-1 {
        raw[i]=length_read(src,&at)
        wire[i]=length_read(src,&at)
        if raw[i]<1 || raw[i]>=left || wire[i]<1 || wire[i]>raw[i] {return nil,false}
        used+=wire[i]
        left-=raw[i]
    }
    if used>=len(src)-at {return nil,false}
    raw[count-1],wire[count-1]=left,len(src)-at-used
    out:=0
    for n,i in wire[:count] {
        part:=dst[out:][:raw[i]]
        decoded,ok:=unpack_simple(w,src[at:][:n],part)
        if !ok {return nil,false}
        if n==len(part) {copy(part,decoded)}
        at+=n
        out+=raw[i]
    }
    return dst,true
}
