package asset

import "base:intrinsics"
import "core:mem"
import "mirai:std/compressor/data"
import "mirai:std/jobs"

// A whole-load shader stream starts with STREAM_VERSION, SPIRV_FORMAT and the
// decoded size of the instruction columns. A stream of 256 KiB pieces follows.
// The dictionary maps a byte to an exact opcode/length pair. Token 0 copies an
// instruction verbatim, 1 copies a module header. Result IDs are differences from
// the preceding result. Only known ID operands are relative to the current result.
SPIRV_FORMAT :: data.Format(u32('S')|u32('P')<<8|u32('V')<<16|u32('1')<<24)
// A shader bundle is only ever decoded in full.
@(private="file") SPIRV_PIECE :: 256<<10
@(private="file") SPIRV_MAGIC :: 0x07230203
@(private="file") Spirv_Plane :: enum u8 {
    Codes,Raw,Types,Results,First,Second,Rest,Constants,Swizzles,
}
@(private="file") Spirv_Header :: struct {
    sizes:[Spirv_Plane]u32,
    words:[256]u32,
}
@(private="file") Spirv_Mode :: enum u8 {Raw,Plain,Result,Typed,Shuffle,Constant,Decorate}
@(private="file") Spirv_Row :: struct {mode:Spirv_Mode,n,first,args:u8,ids:u16}

@(private="file")
spirv_row :: proc "contextless" (word:u32) -> (row:Spirv_Row) {
    op,n:=word&65535,word>>16
    if op>255 || n==0 || n>16 {return {}}
    mode,ids:=Spirv_Mode.Typed,u16(0)
    switch op {
    case 12:ids=0xfffd // ExtInst: the set and arguments, skipping the instruction number
    case 19..=33,248:mode=.Result
    case 41,42,46,55:
    case 43:if n!=4 {return {}};mode=.Constant
    case 44,57,65,66,77,78,80,83,109..=115,124,126..=152,154..=191,194..=205,207..=215,245:ids=0xffff
    case 54,59:ids=2
    case 61,81:ids=1
    case 62,246:mode,ids=.Plain,3
    case 71,72:mode=.Decorate
    case 79:if n<7 || n>9 {return {}};mode,ids=.Shuffle,3
    case 82:ids=3
    case 247,249,254:mode,ids=.Plain,1
    case 250:mode,ids=.Plain,7
    case 56,252,253,255:mode=.Plain
    case:return {}
    }
    first:=u8(1 if mode==.Plain else 2 if mode==.Result || mode==.Decorate else 3)
    if u8(n)<first {return {}}
    args:=u8(2 if mode==.Shuffle else 0 if mode==.Constant else u8(n)-first)
    return {mode,u8(n),first,args,ids}
}

// Gather tokens and exact plane sizes in one pass. Unsupported shapes, wide
// operands and general shuffles remain whole, including their instruction word.
@(private)
spirv_group :: proc "contextless" (src:[]u8,sizes:[]int,scratch:[]u8) -> (size:int,ok:bool) {
    if len(src)<size_of(Spirv_Header) || len(src)>=PACK_MAX || len(scratch)<len(src) {return}
    h:Spirv_Header
    tokens:[256][17]u8
    next,offset:=2,0
    codes:=scratch[size_of(Spirv_Header):]
    for bytes in sizes {
        if bytes==0 {continue}
        if bytes<20 || bytes%4!=0 || bytes>len(src)-offset || u32_read(&src[offset])!=SPIRV_MAGIC {return}
        end:=offset+bytes
        for at:=offset;at<end; {
            if int(h.sizes[.Codes])>=len(codes) {return}
            word:=u32_read(&src[at])
            n:=5 if at==offset else int(word>>16)
            if n==0 || n>(end-at)/4 {return}
            row:=spirv_row(word)
            if row.mode!=.Raw {
                for k in 1..<n {
                    if row.mode==.Constant && k==3 {break}
                    x:=u32_read(&src[at+4*k])
                    if x>65535 || row.mode==.Shuffle && k>=5 && x>3 {row={};break}
                }
            }
            token:=u8(at==offset)
            if row.mode!=.Raw {
                slot:=&tokens[word&65535][n]
                if slot^==0 && next<len(h.words) {
                    slot^=u8(next)
                    h.words[next]=word
                    next+=1
                }
                token=slot^
            }
            if token<2 {h.sizes[.Raw]+=u32(4*n)}
            else {
                if row.first==3 {h.sizes[.Types]+=2}
                if row.first>=2 {h.sizes[.Results]+=2}
                if row.args>0 {h.sizes[.First]+=2}
                if row.args>1 {h.sizes[.Second]+=2}
                if row.args>2 {h.sizes[.Rest]+=2*u32(row.args-2)}
                if row.mode==.Constant {h.sizes[.Constants]+=4}
                if row.mode==.Shuffle {h.sizes[.Swizzles]+=1}
            }
            codes[h.sizes[.Codes]]=token
            h.sizes[.Codes]+=1
            at+=4*n
        }
        offset=end
    }
    if offset!=len(src) {return}
    size=size_of(Spirv_Header)
    for n in h.sizes {size+=int(n)}
    if size>=len(src) {return 0,false}
    intrinsics.unaligned_store((^Spirv_Header)(raw_data(scratch)),h)
    return size,spirv_columns(scratch[:size],src,true)
}

@(private="file") Spirv_Cursor :: struct {p:[^]u8,remaining:int,high:[^]u8}

// Each 16-bit plane stores all the low bytes before the high bytes. Folding
// signed differences around zero leaves most of the high bytes zero.
@(private="file")
spirv_id :: #force_inline proc "contextless" (lane:^Spirv_Cursor,word:[^]u8,base:u16,$WRITE:bool) -> (v:u16,ok:bool) {
    if lane.remaining<2 {return}
    when WRITE {
        v=u16(u32_read(word))
        delta:=v-base
        if base!=0 {delta=(delta<<1)~u16(i16(delta)>>15)}
        lane.p[0],lane.high[0]=u8(delta),u8(delta>>8)
    } else {
        delta:=u16(lane.p[0])|u16(lane.high[0])<<8
        if base!=0 {delta=(delta>>1)~(0-(delta&1))}
        v=base+delta
        u32_write(word,u32(v))
    }
    lane.p=lane.p[1:]
    lane.high=lane.high[1:]
    lane.remaining-=2
    return v,true
}

@(private="file")
spirv_literal :: #force_inline proc "contextless" (lane:^Spirv_Cursor,words:[^]u8,n:int,$WRITE:bool) -> bool {
    if n>lane.remaining {return false}
    when WRITE {copy(lane.p[:n],words[:n])} else {copy(words[:n],lane.p[:n])}
    lane.p=lane.p[n:]
    lane.remaining-=n
    return true
}

// Each row is validated once. A row consumes exactly its number of words on
// one side and independently bounded planes on the other.
@(private)
spirv_columns :: proc "contextless" (columns,program:[]u8,$WRITE:bool) -> bool #no_bounds_check {
    if len(columns)<size_of(Spirv_Header) {return false}
    h:=intrinsics.unaligned_load((^Spirv_Header)(raw_data(columns)))
    rows:[256]Spirv_Row
    for word,i in h.words {rows[i]=spirv_row(word)}
    lanes:[Spirv_Plane]Spirv_Cursor
    pos:=size_of(Spirv_Header)
    for &lane,i in lanes {
        n:=int(h.sizes[i])
        if n>len(columns)-pos || i>=.Types && i<=.Rest && n%2!=0 {return false}
        lane={raw_data(columns[pos:]),n,raw_data(columns[pos+n/2:])}
        pos+=n
    }
    if pos!=len(columns) {return false}
    last,member:=u16(0),u16(0)
    at:=0
    codes,raw:=lanes[.Codes],&lanes[.Raw]
    for token in codes.p[:codes.remaining] {
        if len(program)-at<4 {return false}
        ins:=raw_data(program[at:])
        if at==0 && token!=1 {return false}
        if token<2 {
            if raw.remaining<4 {return false}
            head:=u32_read(ins if WRITE else raw.p)
            if token==1 && head!=SPIRV_MAGIC {return false}
            bytes:=20 if token==1 else int(head>>16)*4
            if bytes==0 || bytes>len(program)-at {return false}
            spirv_literal(raw,ins,bytes,WRITE) or_return
            at+=bytes
            continue
        }
        row:=rows[token]
        if row.mode==.Raw || 4*int(row.n)>len(program)-at {return false}
        when !WRITE {u32_write(ins,h.words[token])}
        at+=4*int(row.n)
        if row.first==3 {spirv_id(&lanes[.Types],ins[4:],0,WRITE) or_return}
        if row.mode==.Decorate {
            member=spirv_id(&lanes[.Results],ins[4:],member,WRITE) or_return
        } else if row.first>=2 {
            last=spirv_id(&lanes[.Results],ins[4*int(row.first-1):],last,WRITE) or_return
        }
        if row.mode==.Constant {
            spirv_literal(&lanes[.Constants],ins[12:],4,WRITE) or_return
            continue
        }
        if row.mode==.Shuffle {
            p:=&lanes[.Swizzles]
            if p.remaining<1 {return false}
            when WRITE {
                v:=u8(0)
                for i in 5..<int(row.n) {v|=u8(u32_read(ins[4*i:]))<<uint(2*(i-5))}
                p.p[0]=v
            } else {
                v:=p.p[0]
                for i in 5..<int(row.n) {u32_write(ins[4*i:],u32(v&3));v>>=2}
                if v!=0 {return false}
            }
            p.p=p.p[1:]
            p.remaining-=1
        }
        for i in 0..<int(row.args) {
            plane:=Spirv_Plane.First if i==0 else Spirv_Plane.Second if i==1 else Spirv_Plane.Rest
            base:=last if row.ids&(1<<uint(i))!=0 else u16(0)
            spirv_id(&lanes[plane],ins[4*(int(row.first)+i):],base,WRITE) or_return
        }
    }
    for p,i in lanes {if i!=.Codes && p.remaining!=0 {return false}}
    return at==len(program)
}

// Shader stages load together. Metal sources, tiny bundles and unrecognized
// inputs use the ordinary stream. Scratch is the caller's cache check buffer.
// The three buffers must be disjoint. The stage sizes are in bytes.
pack_stages :: proc(e:^Stream_Encoder,profile:data.Profile,src:[]u8,sizes:[]int,
        dst,scratch:[]u8,worker:=jobs.Worker_Ref{}) -> (size:int,error:Error) {
    if len(src)>=PACK_MAX {return 0,.Too_Large}
    if len(dst)<pack_bound(len(src)) || e==nil || e.allocator.procedure==nil {return 0,.Invalid}
    n,ok:=spirv_group(src,sizes,scratch)
    if !ok || stream_bound(n,SPIRV_PIECE)>len(dst)-STREAM_HEAD {return pack(e,profile,.Compressed,src,dst,worker)}
    stream_head_write(dst,SPIRV_FORMAT,n)
    written:=stream_pack(e,profile,.Compressed,scratch[:n],dst[STREAM_HEAD:],worker,SPIRV_PIECE) or_return
    return STREAM_HEAD+written,.None
}

// Decode a whole shader bundle. pack_stages can also produce an ordinary
// stream for Metal and stages that do not benefit from instruction columns.
unpack_stages :: proc(d:^Stream_Decoder,src,dst:[]u8) -> Error {
    if d==nil {return .Invalid}
    if len(src)<STREAM_HEAD || src[0]!=STREAM_VERSION || data.Format(u32_read(&src[1]))!=SPIRV_FORMAT {
        return unpack(d,src,dst)
    }
    n:=int(u32_read(&src[5]))
    if n<size_of(Spirv_Header) || n>=len(dst) || len(dst)>=PACK_MAX || len(dst)%4!=0 {return .Corrupt}
    payload:=src[STREAM_HEAD:]
    s:=stream_read(payload,n,step=SPIRV_PIECE) or_return
    if s.format==SPIRV_FORMAT || s.format==STORED {return .Corrupt}
    if d.allocator.procedure==nil {return .Invalid}
    columns,allocation:=mem.alloc_bytes_non_zeroed(n,16,d.allocator)
    if allocation!=nil {return .Out_Of_Memory}
    defer mem.free_bytes(columns,d.allocator)
    stream_decode_pieces(d,stream_run(s,0,s.count),payload[s.first:],columns,SPIRV_PIECE) or_return
    return .None if spirv_columns(columns,dst,false) else .Corrupt
}
