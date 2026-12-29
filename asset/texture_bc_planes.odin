package asset

import "base:intrinsics"
import "core:mem"

// A BPTC level holds a population for each bucket, packed raster-order tags,
// then the planes of each bucket in tag order. The four common BC7 buckets
// need two tag bits. All other mixtures fit in a nibble.
TEXTURE_FIELD_MODES :: len(BC6H_MODES)+1 // including the reserved prefix bucket
TEXTURE_FIELD_PLANES :: 4
TEXTURE_FIELD_SPANS :: 32 // upper bound on endpoint spans of two-subset BC6H

// The uploader uses the bucket count to distinguish BC6H from BC7.
#assert(BC7_BUCKETS<TEXTURE_FIELD_MODES && TEXTURE_FIELD_MODES<=16)

Texture_Field_Counts :: [TEXTURE_FIELD_MODES]u32

Texture_Field_Mode :: struct {
    widths:[TEXTURE_FIELD_PLANES]u32, // bytes per block in each plane
    prefix,precision:u32, // endpoint reconstruction for the BC6H shader
}

Texture_Field_Layout :: struct {
    format:Texture_Format,
    modes:int, // zero for BC1 and BC5
    mode:[TEXTURE_FIELD_MODES]Texture_Field_Mode,
}

texture_field_layout :: proc "contextless" (format:Texture_Format) -> (l:Texture_Field_Layout) {
    l.format=format
    #partial switch format {
    case .BC1,.BC5:
        widths:=BC1_FIELD_SIZE if format==.BC1 else BC5_FIELD_SIZE
        for w,i in widths {l.mode[0].widths[i]=u32(w)}
    case .BC7:
        l.modes=BC7_BUCKETS
        l.mode[BC7_SOLID].widths={3,1,0,0}
        l.mode[BC7_SEPARATE].widths={6,2,4,4}
        l.mode[BC7_LINE].widths={6,2,8,0}
        l.mode[BC7_SPLIT].widths={12,1,6,0}
        l.mode[BC7_FLAT].widths={3,2,0,4}
        for m in BC7_NATIVE..<BC7_BUCKETS {l.mode[m].widths={8,8,0,0}}
    case .BC6H:
        l.modes=len(BC6H_MODES)+1
        for s,m in BC6H_MODES {
            l.mode[m].prefix=texture_bc6h_mode_prefix(m)
            l.mode[m].precision=u32(s.epb)
            if s.ns==1 {l.mode[m].widths={3,3,3,8}}
            else {l.mode[m].widths={4,4,4,8}}
        }
        l.mode[len(BC6H_MODES)].widths={8,8,0,0}
    }
    return
}

// Cumulative counts at row boundaries let the uploader take any range of
// complete rows without decoding the rows before it.
Texture_Field_Index :: struct {
    counts:Texture_Field_Counts,
    offsets:[TEXTURE_FIELD_MODES][TEXTURE_FIELD_PLANES]int,
    tags:[]u8,
    count:int,
    bits:uint,
    green:bool, // subtract green from red and blue in BC7
}

texture_field_tag :: #force_inline proc "contextless" (index:^Texture_Field_Index,i:int) -> int {
    if index==nil || i<0 || i>=index.count || (index.bits!=2 && index.bits!=4) {return -1}
    if i>int(max(i32)) || uint(i)*index.bits>>3>=uint(len(index.tags)) {return -1}
    return field_tag(index,i)
}

@(private="file")
field_tag :: #force_inline proc "contextless" (index:^Texture_Field_Index,i:int) -> int {
    bit:=uint(i)*index.bits
    return int((index.tags[bit>>3]>>(bit&7))&((1<<index.bits)-1))
}

@(private)
fields_mode :: #force_inline proc "contextless" (format:Texture_Format,block:[^]u8) -> int {
    if format==.BC7 {return bc7_bucket(block)}
    return min(texture_bc6h_mode(block[0]),len(BC6H_MODES))
}

@(private)
fields_count :: proc "contextless" (format:Texture_Format,
    blocks:[]u8) -> (counts:Texture_Field_Counts) {
    for i in 0..<len(blocks)/16 {counts[fields_mode(format,raw_data(blocks)[i*16:])]+=1}
    return
}

@(private)
field_offsets :: proc "contextless" (l:^Texture_Field_Layout,index:^Texture_Field_Index,
    n:int) -> int {
    index.count=n
    index.bits=2
    for m in 4..<l.modes {
        if index.counts[m]!=0 {index.bits=4;break}
    }
    at:=(1+l.modes)*4+(n*int(index.bits)+7)/8
    for m in 0..<l.modes {
        for w,p in l.mode[m].widths {
            index.offsets[m][p]=at
            at+=int(w)*int(index.counts[m])
        }
    }
    return at
}

@(private)
texture_fields_bounds :: proc "contextless" (format:Texture_Format) -> (header,low,high:int) {
    if format!=.BC6H && format!=.BC7 {
        return 0,texture_block_bytes(format),texture_block_bytes(format)
    }
    l:=texture_field_layout(format)
    low=max(int)
    for m in l.mode[:l.modes] {
        stride:=0
        for w in m.widths {stride+=int(w)}
        low,high=min(low,stride),max(high,stride)
    }
    return (1+l.modes)*4,low,high
}

texture_fields_size :: proc "contextless" (format:Texture_Format,blocks:[]u8) -> int {
    if format!=.BC6H && format!=.BC7 {return len(blocks)}
    if len(blocks)%16!=0 || len(blocks)/16>int(max(i32)) {return 0}
    l:=texture_field_layout(format)
    index:=Texture_Field_Index{counts=fields_count(format,blocks)}
    return field_offsets(&l,&index,len(blocks)/16)
}

@(private)
field_load :: #force_inline proc "contextless" (p:[^]u8,$T:typeid) -> T {
    return intrinsics.unaligned_load((^T)(p))
}

@(private)
field_store :: #force_inline proc "contextless" (p:[^]u8,x:$T) {
    intrinsics.unaligned_store((^T)(p),x)
}

@(private)
field_read3 :: #force_inline proc "contextless" (p:[^]u8) -> u64 {
    return u64(field_load(p,u16le))|u64(p[2])<<16
}

@(private)
field_read6 :: #force_inline proc "contextless" (p:[^]u8) -> u64 {
    return u64(field_load(p,u32le))|u64(field_load(p[4:],u16le))<<32
}

@(private)
field_write6 :: #force_inline proc "contextless" (p:[^]u8,x:u64) {
    field_store(p,u32le(x))
    field_store(p[4:],u16le(x>>32))
}

@(private)
Field_Planes :: [TEXTURE_FIELD_PLANES][^]u8

@(private)
field_planes :: #force_inline proc "contextless" (index:^Texture_Field_Index,
    planes:[]u8,m:int) -> (p:Field_Planes) {
    #unroll for j in 0..<TEXTURE_FIELD_PLANES {p[j]=raw_data(planes)[index.offsets[m][j]:]}
    return
}

texture_fields_index :: proc "contextless" (l:^Texture_Field_Layout,planes:[]u8,n:int,
    rows:[]Texture_Field_Counts=nil) -> (index:Texture_Field_Index,ok:bool) {
    if l==nil || (l.format!=.BC6H && l.format!=.BC7) || n<0 || n>len(planes)/4 {return}
    layout:=texture_field_layout(l.format)
    if l^!=layout {return}
    header:=(1+l.modes)*4
    data:=raw_data(planes)
    if header>len(planes) {return}
    word:=u32(field_load(data,u32le))
    index.green=word>>31!=0
    if int(word&0x7fff_ffff)!=n || index.green && l.format!=.BC7 {return}
    count:=0
    for m in 0..<l.modes {
        k:=u32(field_load(data[4*(m+1):],u32le))
        if int(k)>n-count {return}
        index.counts[m]=k
        count+=int(k)
    }
    if count!=n || field_offsets(l,&index,n)!=len(planes) {return}
    index.tags=planes[header:index.offsets[0][0]]
    tail:=uint(n)*index.bits&7
    if tail>0 && index.tags[len(index.tags)-1]>>tail!=0 {return}
    found:Texture_Field_Counts
    row_size:=n
    if len(rows)>0 {
        if len(rows)<2 || n==0 || n%(len(rows)-1)!=0 || len(rows)-1>n {return}
        row_size=n/(len(rows)-1)
    }
    for start:=0;start<n;start+=row_size {
        if len(rows)>0 {rows[start/row_size]=found}
        for i in start..<start+row_size {
            m:=field_tag(&index,i)
            if m>=l.modes {return}
            found[m]+=1
        }
    }
    if found!=index.counts {return}
    for m in 0..<l.modes {
        k:=int(found[m])
        if k==0 {continue}
        p:=field_planes(&index,planes,m)
        if l.format==.BC7 {
            if !bc7_planes_valid(p,m,k) {return}
        } else if !bc6h_planes_valid(p,m,k) {return}
    }
    if len(rows)>0 {rows[len(rows)-1]=found}
    return index,true
}

@(private)
fields_modes_move :: proc "contextless" (format:Texture_Format,blocks,planes:[]u8,join:bool) -> bool {
    if len(blocks)%16!=0 || len(blocks)/16>int(max(i32)) {return false}
    n:=len(blocks)/16
    l:=texture_field_layout(format)
    index:Texture_Field_Index
    if join {
        ok:bool
        if index,ok=texture_fields_index(&l,planes,n);!ok {return false}
    } else {
        index.counts=fields_count(format,blocks)
        if field_offsets(&l,&index,n)!=len(planes) {return false}
        data:=raw_data(planes)
        index.green=format==.BC7 && bc7_use_green(blocks)
        field_store(data,u32le(n)|u32le(index.green)<<31)
        for m in 0..<l.modes {field_store(data[(m+1)*4:],u32le(index.counts[m]))}
        index.tags=planes[(1+l.modes)*4:index.offsets[0][0]]
        mem.zero_slice(index.tags)
    }
    p:[TEXTURE_FIELD_MODES]Field_Planes
    for m in 0..<l.modes {p[m]=field_planes(&index,planes,m)}
    rank:Texture_Field_Counts
    for i in 0..<n {
        b:=raw_data(blocks)[i*16:]
        m:int
        if join {m=field_tag(&index,i)}
        else {
            m=fields_mode(format,b)
            bit:=uint(i)*index.bits
            index.tags[bit>>3]|=u8(m)<<(bit&7)
        }
        k:=int(rank[m])
        rank[m]+=1
        if format==.BC7 {bc7_planes_move(b,p[m],m,k,join,index.green)}
        else {bc6h_planes_move(b,p[m],m,k,join)}
    }
    return true
}
