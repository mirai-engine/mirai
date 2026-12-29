package store

import "base:runtime"

// A chunk is the unit the store holds: 1 to CHUNK_MAX bytes named by their
// address. External bytes are cut where their content says (FastCDC 2020 with
// normalized chunking, level 1); a native asset is cut where its writer says.
// The cut function and GEAR are part of the store's layout: changing either
// changes the address of every object.

CHUNK_MIN :: 32<<10
CHUNK_AVG :: 64<<10
CHUNK_MAX :: 256<<10

// Before CHUNK_AVG a cut needs 17 zero bits, after it 15; the bits are spread
// over the high part of the gear hash, which depends on the last 48 bytes.
@(private)
MASK_SMALL :: u64(0x924924a492490000)
@(private)
MASK_LARGE :: u64(0x9124489224890000)

// splitmix64 from the seed 0x6b6169, frozen.
@(private,rodata)
GEAR := [256]u64{
    0xf0d8d6e4fd510eb7,0x840545b9875cccee,0x8780c4dc1d153a04,0xcf87bdb58adcc2c8,
    0x93cddbbb942992c1,0xbdcdf708bb672d01,0x72fe325735a14f7a,0xf9e7c3ba9e2a8304,
    0x9602a44d7e48d4d6,0x863050f5d13d14fd,0x3000183d0171b845,0xfc968104a6831871,
    0xa3d98f8dd5c585de,0x1ad089aef8861d73,0x3ea0d65dffcdb14f,0xa9661977b24d3821,
    0x22d6133b7dafe282,0x636b13d4cb18b1f6,0xd899bb2aeead5ceb,0x6fc9338f89bdde04,
    0xcd6cf5615bbf6d15,0x3f23b137455154b0,0xce4401f38a77d5f5,0xd80be2cb16318efe,
    0x4f749d637e832453,0xd4a1fad64da45215,0x37ed9d9f4ac5104d,0x1566f1c6860a45f2,
    0xe38a21887fb78fb6,0x7051260721ea4d0e,0x4fadc15a8b10ba10,0xd1a2f204b7cb9594,
    0x7ce0711b34290d0f,0x712880c983b74b7b,0x031cb893d3665bbf,0x79e0b1eb6288c74d,
    0x092f5da0e0dc1ae1,0x5ffd6b2795f957a2,0x79a2e5a198526b94,0x7582c2ae407856e8,
    0x5b609270bd01f383,0xaab127cd0bef982c,0x61b5bd99c1a3d260,0xb035656958223df8,
    0xcce042269a6aaba4,0xce439d4c4b0af2dc,0x36f9696dc6ba457d,0x43b5daa1dc20b8c4,
    0x26445b89e270bc28,0x37ac50e0ed5e09b2,0x934796da29703cbe,0x642253e228f6ed71,
    0x9e6819154252fabf,0xdeb0de2238c6aed4,0x16fcc3af5aad3dbb,0xd3abdb4564d1cba7,
    0x2b0ee6610099e8b3,0xe271fabcde48f90a,0xa36908ac39486f3c,0xd2b5844952e83f18,
    0x0febcd4f47180d97,0xd76a334f5a06a553,0xc1a59139713c3013,0x1af82962fc08ee17,
    0xdb227dd44b95e397,0x05a118010b09bd60,0x30dbd50d9b870777,0xdf737e3fb984dc97,
    0x21d8834f2eab860e,0x9017e699b2dd0b0d,0x865bc25144caa259,0xff262770efa811fd,
    0xe167d9ee3d500946,0x4668b1bf04723580,0x6f7c1a489c9cc23f,0x86346442a53ab85c,
    0x5e055936bdc7b8f0,0x93b4f7bd76d39779,0xc9e25682d87787d2,0xa11c3571ae6ab8a1,
    0x3eb8881e762f5459,0xa3b3df48c30aeb75,0x1f29958c11ea06d8,0x2a84a2c60fbbb1e0,
    0x99bcb67490b6ab4e,0x932fe5ee5f82975b,0x2e7835120e2b9193,0x369a960d1269a225,
    0x90458d55f2445908,0xa4028d9798aac134,0xb7d95cea8c91abc5,0x16559d6bafe55034,
    0x7d339f707ad86392,0x497753f5a5c88e4c,0xbafc847b517e561c,0xd707dfe655137f7d,
    0xeca31cd314368630,0x025c9155afe86f38,0x8575ec0bedaf2d55,0xd5d600fca7df093a,
    0x25023012191a50c6,0x7e78177ca8ff84ce,0xff94a1fe7bca48cd,0xf7a1860f588466c9,
    0xae73453c5d7a8a32,0xfc7ebeb26b94e5d0,0x25535c7cdbc7e3c3,0x5da6dbf78b049852,
    0x3c0ea10e76e2f4e4,0x381851c9f17e5841,0xa3631b01fcffb9ae,0xc814d084835383d3,
    0x1a9789a9ee7964ae,0xcc69ea8b5777533b,0x7747c6bb5c4db564,0x40a21566ed6965fa,
    0x3d7c552295e776f9,0xa9d0c5a0930f1f83,0x244d506caa7c0f4e,0x20a5c08315457fd2,
    0xdb092d7a2b537a26,0x7e689f27011db872,0xcc0f22272a459a3f,0xbc0936c975f1f738,
    0x556b134abcec7edf,0xcad13d3e83146edf,0x34ace07c5422701b,0x4364dc6d96458cbc,
    0x0dc5aeef0dbb3171,0x8dbdb3c8c3eddb26,0x7a55bd97df47dcbb,0xfdc65393b38a7ab6,
    0x155b24c9c2967a07,0x15cd0d3bbfe2e8f4,0x59078bf6a747e7cc,0x86343cab1a0af0fd,
    0x50e67d9dba53addd,0x90fbc4965930ff09,0xb328dc1a99f36b0e,0x1aa1c1c2e20aafba,
    0x51526ed182db3c63,0x214ce68114b83956,0xbf60cb840bb77c62,0xa73232bc499b46ce,
    0x51e16738cbca4c28,0xf0c23d82b3694c52,0xca87b08c6bc9fcba,0xdca288ce0cd5addb,
    0xddb8e1b705f2cf53,0xe010b1b448b2a9c8,0x8808edb46a6df366,0x55465d7a7791e4db,
    0x26e2c0e23287fb05,0x08ebbe158746205e,0xe6a0befc40d43290,0x5d1b52b61666a09e,
    0xb303103a03aada0e,0xd51c797f03c4327c,0xcda97fe6933630fb,0x7b3c6f81e5f3dc0c,
    0xbf3e8d1774ee4fc9,0x86bdc346908ef0ab,0x528536e56824591c,0x77518dfc14eded3c,
    0xa866ec8c23ab3859,0x8c29d445bbaf6fa4,0x77286cc42b15f59d,0x6b02586224786fac,
    0xbb70741124284b92,0x639a9f1d557b737c,0xc63e788b5feecc6d,0x08438e0147e5a11a,
    0x45e25681c049581f,0x2c1dc3f8ad279ddd,0x9bfa81973f6838e2,0x12eeef5671516e77,
    0x59b50da8ff4ceb66,0x87bfb304e4f0e762,0x4a2c16361bffa902,0x32b975a26e1b5b1a,
    0x5af1a78983173493,0x0bc1d760025caf64,0xcc0703a0a15ffe9c,0xc68411267f84bded,
    0x4de495bf5959adda,0x148cfb03cddbc00c,0xfc0d3267a45d2c37,0xfbf3fa92dbdbfd35,
    0xac58bd75870cda59,0x19c0d88a9fa56196,0x6f9c950d9d2143f7,0x18bdf5bfd017cacb,
    0xad45f5bb13f98bda,0xae9e4ec25d427ee2,0x49ff1c8a1baff16c,0x81edb6449d73ca58,
    0x7ecc9bd9f9755b69,0x481c9c2da506a9c8,0xb61d992d1aac0d14,0x7b9cd1d1beea83b2,
    0xe2438818c40d02a3,0x8a837182af7de5c1,0xba9e5983243dbe18,0x99750c1bcb717e97,
    0xd153a8f08e789f8a,0x3f64e8848fc4b182,0x0f9e4c54e192a2f3,0x74c78d2ce0078895,
    0xdb6ab677e0055a8a,0x7e311776f4840dd0,0x7516b99d7a447bb1,0x1512f1751c01f170,
    0x72b92f90c7b63d32,0xd73e8a15035c02be,0xf3954af94d67fca8,0x5bb7e86df49a79f8,
    0x057fa2f10e695c0d,0x8619e702291d2319,0x0a41cd715c4c3389,0x4caa4452d7c4e813,
    0xf8d4a5e9a5113508,0xf740a972c26d074b,0x49617b62a7219147,0x43efe0b933ddd1cd,
    0x9740c228b896098d,0x46aa3a206c1683b5,0xedefe3f0c60732eb,0x125d818045814456,
    0x020839c967eb3289,0xf7b8ba72ef2ea0b8,0x042866baa988ba19,0x78bfcccaef82f86f,
    0x025123f4c0bb6a91,0x7074b6b1f9d41b70,0x74485693397ccff1,0x8a555f4fb22351f5,
    0x7f276e78d3e53f5c,0x1bdbf83572e7ed03,0xc4b11e420ee158d2,0x73ff512f2b85f628,
    0x321b45ea3338a5af,0xd669e76d49e3339d,0xfec0f7825121cbd9,0x53fbf0904cd29d08,
    0x95c5ca92067848f4,0xebe0b06d30260ba0,0xb440f0da9cb91e94,0x743e1bfb594de77c,
    0xb845d106201c0bca,0xf5efa4948e39aaf4,0x4b8f8615f285fd66,0xb00215d39e116208,
    0xe5f55990fddb0de9,0xd1f84c5d93e40873,0xe0cbf1d715a9417e,0xfd1b21095479662a,
}

// The length of the first chunk of data, which holds every byte up to the end
// of what is cut: it reads at most CHUNK_MAX bytes.
chunk_cut :: proc "contextless" (data:[]u8) -> int {
    n:=len(data)
    if n<=CHUNK_MIN {return n}
    if n>CHUNK_MAX {n=CHUNK_MAX}
    center:=min(n,CHUNK_AVG)
    hash:u64
    bytes:=([^]u8)(raw_data(data))
    gear:=([^]u64)(&GEAR[0])
    i:=CHUNK_MIN
    for i<center {
        hash=(hash<<1)+gear[bytes[i]]
        i+=1
        if hash&MASK_SMALL==0 {return i}
    }
    for i<n {
        hash=(hash<<1)+gear[bytes[i]]
        i+=1
        if hash&MASK_LARGE==0 {return i}
    }
    return n
}

// Cuts a stream that arrives in pieces of any size with the same cuts as
// chunk_cut over the whole stream: a cut is decided only with CHUNK_MAX bytes
// ahead or at the end. The owner gives bytes with chunker_feed, marks the end
// with chunker_end and takes chunks with chunker_next until it returns false.
// It holds a window of 2*CHUNK_MAX bytes and allocates nothing per chunk.
Chunker :: struct {
    window:[]u8,
    head,length:int, // bytes carried in window[head:][:length]
    input:[]u8,      // bytes fed and not yet cut or carried
    ended:bool,
    allocator:runtime.Allocator,
}

chunker_init :: proc(c:^Chunker,allocator:=context.allocator) -> Error {
    window,error:=make([]u8,2*CHUNK_MAX,allocator)
    if error!=nil {return .Out_Of_Memory}
    c^={window=window,allocator=allocator}
    return .None
}

chunker_destroy :: proc(c:^Chunker) {
    delete(c.window,c.allocator)
    c^={}
}

// Starts a new stream with the same window.
chunker_reset :: proc "contextless" (c:^Chunker) {
    c.head,c.length,c.input,c.ended=0,0,nil,false
}

// Gives the next bytes of the stream; the previous ones must have been taken:
// chunker_next returned false since they were fed.
chunker_feed :: proc "contextless" (c:^Chunker,data:[]u8) -> Error {
    if len(c.input)>0 || c.ended {return .Invalid_Argument}
    c.input=data
    return .None
}

chunker_end :: proc "contextless" (c:^Chunker) {
    c.ended=true
}

// The next chunk, valid until the next call; false when the bytes fed so far
// decide no more cuts, or at the end of the stream.
chunker_next :: proc "contextless" (c:^Chunker) -> (chunk:[]u8,ok:bool) {
    for {
        if c.length==0 {
            if len(c.input)>=CHUNK_MAX || (c.ended && len(c.input)>0) {
                n:=chunk_cut(c.input)
                chunk,c.input=c.input[:n],c.input[n:]
                return chunk,true
            }
            if len(c.input)==0 {return nil,false}
            c.head=0
        } else if c.length>=CHUNK_MAX || (c.ended && len(c.input)==0) {
            n:=chunk_cut(c.window[c.head:][:c.length])
            chunk=c.window[c.head:][:n]
            c.head+=n
            c.length-=n
            return chunk,true
        } else if len(c.input)==0 {
            return nil,false
        }
        if c.head+CHUNK_MAX>len(c.window) {
            copy(c.window,c.window[c.head:][:c.length])
            c.head=0
        }
        n:=copy(c.window[c.head+c.length:],c.input)
        c.length+=n
        c.input=c.input[n:]
    }
}

// The chunks the store keeps of a container chunk of a native asset, whose
// writer names the cut points between its independent pieces: consecutive
// pieces are merged up to CHUNK_MAX, and a larger piece is cut at CHUNK_MAX
// offsets from its start, its remainder merging with the pieces after it.
Native_Cuts :: struct {
    data:[]u8,
    cuts:[]int, // strictly ascending, inside (0, len(data))
    at:int,     // the first byte not yet given
    next:int,   // the first cut after at
}

native_cuts :: proc "contextless" (data:[]u8,cuts:[]int) -> (n:Native_Cuts,error:Error) {
    previous:=0
    for cut in cuts {
        if cut<=previous || cut>=len(data) {return {},.Invalid_Argument}
        previous=cut
    }
    return {data=data,cuts=cuts},.None
}

native_next :: proc "contextless" (n:^Native_Cuts) -> (chunk:[]u8,ok:bool) {
    if n.at>=len(n.data) {return nil,false}
    end:=n.next<len(n.cuts)?n.cuts[n.next]:len(n.data)
    if end-n.at>CHUNK_MAX {
        end=n.at+CHUNK_MAX
    } else {
        for n.next<len(n.cuts) {
            following:=n.next+1<len(n.cuts)?n.cuts[n.next+1]:len(n.data)
            if following-n.at>CHUNK_MAX {break}
            n.next+=1
            end=following
        }
        if n.next<len(n.cuts) && n.cuts[n.next]==end {n.next+=1}
    }
    chunk=n.data[n.at:end]
    n.at=end
    return chunk,true
}
