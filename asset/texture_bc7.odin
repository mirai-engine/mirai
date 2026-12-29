package asset

import "base:intrinsics"
import "core:math/bits"
import "core:simd"

// BC7 (BPTC): 4x4 texels in 16 bytes, in one of eight modes that trade
// subsets (pieces of the block, each with its two endpoints), endpoint
// precision and index bits, with alpha in the endpoints or apart. What a
// block decodes to follows the Khronos Data Format Specification. BC6H
// shares its partitions of two subsets, their anchors and its weights.

// A mode, with the field names of the specification. This file is the description of the block
// format: what encodes blocks (cook/textures) reads these tables.
Bc7_Mode :: struct {
    ns:u8,  // subsets: 1 to 3, by a partition of the block
    pb:u8,  // partition bits
    rb:u8,  // rotation bits (modes 4 and 5): the color channel alpha swaps with
    isb:u8, // index selection bit (mode 4): which of the two index sets is the color's
    cb:u8,  // color bits per endpoint and channel, before a p-bit
    ab:u8,  // alpha bits; 0: alpha is 255
    epb:u8, // 1: a low bit of its own for each endpoint
    spb:u8, // 1: a low bit shared by the two endpoints of a subset
    ib:u8,  // index bits
    ib2:u8, // of the second index set of modes 4 and 5
}

BC7_MODES :: [8]Bc7_Mode{
    // ns,pb,rb,isb,cb,ab,epb,spb,ib,ib2
    {3,4,0,0,4,0,1,0,3,0},
    {2,6,0,0,6,0,0,1,3,0},
    {3,6,0,0,5,0,0,0,2,0},
    {2,6,0,0,7,0,1,0,2,0},
    {1,0,2,1,5,6,0,0,2,3},
    {1,0,2,0,7,8,0,0,2,2},
    {1,0,0,0,7,7,1,0,4,0},
    {2,6,0,0,5,5,1,0,2,0},
}

// The weight of the second endpoint, out of 64, for each index, by the bits of the index: 2, 3
// and 4.
@(rodata)
BC7_WEIGHTS := [5][16]u8{
    {},{},{0,21,43,64,0,0,0,0,0,0,0,0,0,0,0,0},{0,9,18,27,37,46,55,64,0,0,0,0,0,0,0,0},
    {0,4,9,13,17,21,26,30,34,38,43,47,51,55,60,64},
}

// The subset of each texel, row by row, for the 64 partitions of two and of
// three subsets.
@(rodata)
BC7_PARTITIONS_2 := [64][16]u8{
    {0,0,1,1,0,0,1,1,0,0,1,1,0,0,1,1},
    {0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1},
    {0,1,1,1,0,1,1,1,0,1,1,1,0,1,1,1},
    {0,0,0,1,0,0,1,1,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,1,0,0,0,1,0,0,1,1},
    {0,0,1,1,0,1,1,1,0,1,1,1,1,1,1,1},
    {0,0,0,1,0,0,1,1,0,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,1,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,0,0,0,0,1,0,0,1,1},
    {0,0,1,1,0,1,1,1,1,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,1,0,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,0,0,0,0,1,0,1,1,1},
    {0,0,0,1,0,1,1,1,1,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1},
    {0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1},
    {0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1},
    {0,0,0,0,1,0,0,0,1,1,1,0,1,1,1,1},
    {0,1,1,1,0,0,0,1,0,0,0,0,0,0,0,0},
    {0,0,0,0,0,0,0,0,1,0,0,0,1,1,1,0},
    {0,1,1,1,0,0,1,1,0,0,0,1,0,0,0,0},
    {0,0,1,1,0,0,0,1,0,0,0,0,0,0,0,0},
    {0,0,0,0,1,0,0,0,1,1,0,0,1,1,1,0},
    {0,0,0,0,0,0,0,0,1,0,0,0,1,1,0,0},
    {0,1,1,1,0,0,1,1,0,0,1,1,0,0,0,1},
    {0,0,1,1,0,0,0,1,0,0,0,1,0,0,0,0},
    {0,0,0,0,1,0,0,0,1,0,0,0,1,1,0,0},
    {0,1,1,0,0,1,1,0,0,1,1,0,0,1,1,0},
    {0,0,1,1,0,1,1,0,0,1,1,0,1,1,0,0},
    {0,0,0,1,0,1,1,1,1,1,1,0,1,0,0,0},
    {0,0,0,0,1,1,1,1,1,1,1,1,0,0,0,0},
    {0,1,1,1,0,0,0,1,1,0,0,0,1,1,1,0},
    {0,0,1,1,1,0,0,1,1,0,0,1,1,1,0,0},
    {0,1,0,1,0,1,0,1,0,1,0,1,0,1,0,1},
    {0,0,0,0,1,1,1,1,0,0,0,0,1,1,1,1},
    {0,1,0,1,1,0,1,0,0,1,0,1,1,0,1,0},
    {0,0,1,1,0,0,1,1,1,1,0,0,1,1,0,0},
    {0,0,1,1,1,1,0,0,0,0,1,1,1,1,0,0},
    {0,1,0,1,0,1,0,1,1,0,1,0,1,0,1,0},
    {0,1,1,0,1,0,0,1,0,1,1,0,1,0,0,1},
    {0,1,0,1,1,0,1,0,1,0,1,0,0,1,0,1},
    {0,1,1,1,0,0,1,1,1,1,0,0,1,1,1,0},
    {0,0,0,1,0,0,1,1,1,1,0,0,1,0,0,0},
    {0,0,1,1,0,0,1,0,0,1,0,0,1,1,0,0},
    {0,0,1,1,1,0,1,1,1,1,0,1,1,1,0,0},
    {0,1,1,0,1,0,0,1,1,0,0,1,0,1,1,0},
    {0,0,1,1,1,1,0,0,1,1,0,0,0,0,1,1},
    {0,1,1,0,0,1,1,0,1,0,0,1,1,0,0,1},
    {0,0,0,0,0,1,1,0,0,1,1,0,0,0,0,0},
    {0,1,0,0,1,1,1,0,0,1,0,0,0,0,0,0},
    {0,0,1,0,0,1,1,1,0,0,1,0,0,0,0,0},
    {0,0,0,0,0,0,1,0,0,1,1,1,0,0,1,0},
    {0,0,0,0,0,1,0,0,1,1,1,0,0,1,0,0},
    {0,1,1,0,1,1,0,0,1,0,0,1,0,0,1,1},
    {0,0,1,1,0,1,1,0,1,1,0,0,1,0,0,1},
    {0,1,1,0,0,0,1,1,1,0,0,1,1,1,0,0},
    {0,0,1,1,1,0,0,1,1,1,0,0,0,1,1,0},
    {0,1,1,0,1,1,0,0,1,1,0,0,1,0,0,1},
    {0,1,1,0,0,0,1,1,0,0,1,1,1,0,0,1},
    {0,1,1,1,1,1,1,0,1,0,0,0,0,0,0,1},
    {0,0,0,1,1,0,0,0,1,1,1,0,0,1,1,1},
    {0,0,0,0,1,1,1,1,0,0,1,1,0,0,1,1},
    {0,0,1,1,0,0,1,1,1,1,1,1,0,0,0,0},
    {0,0,1,0,0,0,1,0,1,1,1,0,1,1,1,0},
    {0,1,0,0,0,1,0,0,0,1,1,1,0,1,1,1},
}

@(rodata)
BC7_PARTITIONS_3 := [64][16]u8{
    {0,0,1,1,0,0,1,1,0,2,2,1,2,2,2,2},
    {0,0,0,1,0,0,1,1,2,2,1,1,2,2,2,1},
    {0,0,0,0,2,0,0,1,2,2,1,1,2,2,1,1},
    {0,2,2,2,0,0,2,2,0,0,1,1,0,1,1,1},
    {0,0,0,0,0,0,0,0,1,1,2,2,1,1,2,2},
    {0,0,1,1,0,0,1,1,0,0,2,2,0,0,2,2},
    {0,0,2,2,0,0,2,2,1,1,1,1,1,1,1,1},
    {0,0,1,1,0,0,1,1,2,2,1,1,2,2,1,1},
    {0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2},
    {0,0,0,0,1,1,1,1,1,1,1,1,2,2,2,2},
    {0,0,0,0,1,1,1,1,2,2,2,2,2,2,2,2},
    {0,0,1,2,0,0,1,2,0,0,1,2,0,0,1,2},
    {0,1,1,2,0,1,1,2,0,1,1,2,0,1,1,2},
    {0,1,2,2,0,1,2,2,0,1,2,2,0,1,2,2},
    {0,0,1,1,0,1,1,2,1,1,2,2,1,2,2,2},
    {0,0,1,1,2,0,0,1,2,2,0,0,2,2,2,0},
    {0,0,0,1,0,0,1,1,0,1,1,2,1,1,2,2},
    {0,1,1,1,0,0,1,1,2,0,0,1,2,2,0,0},
    {0,0,0,0,1,1,2,2,1,1,2,2,1,1,2,2},
    {0,0,2,2,0,0,2,2,0,0,2,2,1,1,1,1},
    {0,1,1,1,0,1,1,1,0,2,2,2,0,2,2,2},
    {0,0,0,1,0,0,0,1,2,2,2,1,2,2,2,1},
    {0,0,0,0,0,0,1,1,0,1,2,2,0,1,2,2},
    {0,0,0,0,1,1,0,0,2,2,1,0,2,2,1,0},
    {0,1,2,2,0,1,2,2,0,0,1,1,0,0,0,0},
    {0,0,1,2,0,0,1,2,1,1,2,2,2,2,2,2},
    {0,1,1,0,1,2,2,1,1,2,2,1,0,1,1,0},
    {0,0,0,0,0,1,1,0,1,2,2,1,1,2,2,1},
    {0,0,2,2,1,1,0,2,1,1,0,2,0,0,2,2},
    {0,1,1,0,0,1,1,0,2,0,0,2,2,2,2,2},
    {0,0,1,1,0,1,2,2,0,1,2,2,0,0,1,1},
    {0,0,0,0,2,0,0,0,2,2,1,1,2,2,2,1},
    {0,0,0,0,0,0,0,2,1,1,2,2,1,2,2,2},
    {0,2,2,2,0,0,2,2,0,0,1,2,0,0,1,1},
    {0,0,1,1,0,0,1,2,0,0,2,2,0,2,2,2},
    {0,1,2,0,0,1,2,0,0,1,2,0,0,1,2,0},
    {0,0,0,0,1,1,1,1,2,2,2,2,0,0,0,0},
    {0,1,2,0,1,2,0,1,2,0,1,2,0,1,2,0},
    {0,1,2,0,2,0,1,2,1,2,0,1,0,1,2,0},
    {0,0,1,1,2,2,0,0,1,1,2,2,0,0,1,1},
    {0,0,1,1,1,1,2,2,2,2,0,0,0,0,1,1},
    {0,1,0,1,0,1,0,1,2,2,2,2,2,2,2,2},
    {0,0,0,0,0,0,0,0,2,1,2,1,2,1,2,1},
    {0,0,2,2,1,1,2,2,0,0,2,2,1,1,2,2},
    {0,0,2,2,0,0,1,1,0,0,2,2,0,0,1,1},
    {0,2,2,0,1,2,2,1,0,2,2,0,1,2,2,1},
    {0,1,0,1,2,2,2,2,2,2,2,2,0,1,0,1},
    {0,0,0,0,2,1,2,1,2,1,2,1,2,1,2,1},
    {0,1,0,1,0,1,0,1,0,1,0,1,2,2,2,2},
    {0,2,2,2,0,1,1,1,0,2,2,2,0,1,1,1},
    {0,0,0,2,1,1,1,2,0,0,0,2,1,1,1,2},
    {0,0,0,0,2,1,1,2,2,1,1,2,2,1,1,2},
    {0,2,2,2,0,1,1,1,0,1,1,1,0,2,2,2},
    {0,0,0,2,1,1,1,2,1,1,1,2,0,0,0,2},
    {0,1,1,0,0,1,1,0,0,1,1,0,2,2,2,2},
    {0,0,0,0,0,0,0,0,2,1,1,2,2,1,1,2},
    {0,1,1,0,0,1,1,0,2,2,2,2,2,2,2,2},
    {0,0,2,2,0,0,1,1,0,0,1,1,0,0,2,2},
    {0,0,2,2,1,1,2,2,1,1,2,2,0,0,2,2},
    {0,0,0,0,0,0,0,0,0,0,0,0,2,1,1,2},
    {0,0,0,2,0,0,0,1,0,0,0,2,0,0,0,1},
    {0,2,2,2,1,2,2,2,0,2,2,2,1,2,2,2},
    {0,1,0,1,2,2,2,2,2,2,2,2,2,2,2,2},
    {0,1,1,1,2,0,1,1,2,2,0,1,2,2,2,0},
}


// The texel of each subset after the first whose index is stored a bit
// shorter, its top bit being zero: of the second subset of a partition in
// two, and of the second and third of a partition in three. The first
// subset has it at texel 0.
@(rodata)
BC7_ANCHORS_2 := [64]u8{
    15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,15,
    15,2,8,2,2,8,8,15,2,8,2,2,8,8,2,2,
    15,15,6,8,2,8,15,15,2,8,2,2,2,15,15,6,
    6,2,6,8,15,15,2,2,15,15,15,15,15,2,2,15,
}

@(rodata)
BC7_ANCHORS_3 := [64][2]u8{
    {3,15},{3,8},{15,8},{15,3},{8,15},{3,15},{15,3},{15,8},
    {8,15},{8,15},{6,15},{6,15},{6,15},{5,15},{3,15},{3,8},
    {3,15},{3,8},{8,15},{15,3},{3,15},{3,8},{6,15},{10,8},
    {5,3},{8,15},{8,6},{6,10},{8,15},{5,15},{15,10},{15,8},
    {8,15},{15,3},{3,15},{5,10},{6,10},{10,8},{8,9},{15,10},
    {15,6},{3,15},{15,8},{5,15},{15,3},{15,6},{15,6},{15,8},
    {3,15},{15,3},{5,15},{5,15},{5,15},{8,15},{5,15},{10,15},
    {5,15},{10,15},{8,15},{13,15},{15,3},{12,15},{3,15},{3,8},
}

// Texels of a BC7 block, row by row. A block of no mode (its first byte
// zero) decodes as transparent black, as the specification asks.
texture_bc7_block_decode :: proc "contextless" (block:[16]u8) -> (texels:[16][4]u8) {
    switch intrinsics.count_trailing_zeros(block[0]) {
    case 0: return bc7_decode_mode(block,0)
    case 1: return bc7_decode_mode(block,1)
    case 2: return bc7_decode_mode(block,2)
    case 3: return bc7_decode_mode(block,3)
    case 4: return bc7_decode_mode(block,4)
    case 5: return bc7_decode_mode(block,5)
    case 6: return bc7_decode_mode(block,6)
    case 7: return bc7_decode_mode(block,7)
    }
    return
}

@(private="file")
bc7_field :: #force_inline proc "contextless" (bits:u128,at:int,$N:int) -> u32 {
    return u32(bits>>uint(at))&u32((1<<uint(N))-1)
}

// v with a zero bit inserted at bit pos.
@(private)
bc7_insert_zero :: #force_inline proc "contextless" (v:u64,pos:u32) -> u64 {
    low:=(u64(1)<<pos)-1
    return (v&low)|((v&~low)<<1)
}

@(private="file")
bc7_decode_mode :: #force_inline proc "contextless" (block:[16]u8,
    $M:int) -> (texels:[16][4]u8) #no_bounds_check {
    L :: BC7_MODES[M]
    NS :: int(L.ns); PB :: int(L.pb); RB :: int(L.rb); ISB :: int(L.isb); CB :: int(L.cb)
    AB :: int(L.ab); EPB :: int(L.epb); SPB :: int(L.spb); IB :: int(L.ib); IB2 :: int(L.ib2)
    bits:=transmute(u128)block
    partition:=bc7_field(bits,M+1,PB)
    rotation:=bc7_field(bits,M+1+PB,RB)
    selector:=bc7_field(bits,M+1+PB+RB,ISB)
    E :: M+1+PB+RB+ISB
    A :: E+3*NS*2*CB
    P :: A+NS*2*AB
    PBIT :: min(EPB+SPB,1)
    NC :: CB+PBIT
    NA :: (AB+PBIT)*min(AB,1)
    ep:[3][2]u32 // RGBA bytes
    #unroll for s in 0..<NS {
        #unroll for e in 0..<2 {
            v:[4]u32
            #unroll for c in 0..<3 {v[c]=bc7_field(bits,E+((c*NS+s)*2+e)*CB,CB)}
            when AB>0 {v[3]=bc7_field(bits,A+(s*2+e)*AB,AB)}
            when EPB>0 {
                p:=bc7_field(bits,P+s*2+e,1)
                for &x in v {x=x<<1|p}
            } else when SPB>0 {
                p:=bc7_field(bits,P+s,1)
                for &x in v {x=x<<1|p}
            }
            #unroll for c in 0..<3 {v[c]=v[c]<<uint(8-NC)|v[c]>>uint(2*NC-8)}
            when NA>0 {v[3]=v[3]<<uint(8-NA)|v[3]>>uint(2*NA-8)} else {v[3]=255}
            ep[s][e]=v[0]|v[1]<<8|v[2]<<16|v[3]<<24
        }
    }
    I0 :: 16*IB-NS
    I1 :: (16*IB2-1)*min(IB2,1)
    f0:=u64(bits>>uint(128-I0-I1))&((u64(1)<<uint(I0))-1)
    f0=bc7_insert_zero(f0,u32(IB-1))
    when NS==2 {
        f0=bc7_insert_zero(f0,u32(BC7_ANCHORS_2[partition])*u32(IB)+u32(IB-1))
    } else when NS==3 {
        a1:=u32(BC7_ANCHORS_3[partition][0])
        a2:=u32(BC7_ANCHORS_3[partition][1])
        f0=bc7_insert_zero(f0,min(a1,a2)*u32(IB)+u32(IB-1))
        f0=bc7_insert_zero(f0,max(a1,a2)*u32(IB)+u32(IB-1))
    }
    lo,hi,w:[16]u32
    when IB2>0 {
        f1:=u64(bits>>uint(128-I1))&((u64(1)<<uint(I1))-1)
        f1=bc7_insert_zero(f1,u32(IB2-1))
        w0:=&BC7_WEIGHTS[IB]
        w1:=&BC7_WEIGHTS[IB2]
        for i in 0..<16 {
            c:=u32(w0[(f0>>uint(i*IB))&((1<<uint(IB))-1)])
            a:=u32(w1[(f1>>uint(i*IB2))&((1<<uint(IB2))-1)])
            if selector==1 {c,a=a,c}
            w[i]=c|c<<8|c<<16|a<<24
        }
    } else {
        w0:=&BC7_WEIGHTS[IB]
        for i in 0..<16 {w[i]=u32(w0[(f0>>uint(i*IB))&((1<<uint(IB))-1)])*0x01010101}
    }
    for i in 0..<16 {
        s:=0
        when NS==2 {s=int(BC7_PARTITIONS_2[partition][i])}
        when NS==3 {s=int(BC7_PARTITIONS_3[partition][i])}
        lo[i]=ep[s][0]
        hi[i]=ep[s][1]
    }
    U :: #simd[16]u16
    B :: #simd[16]u8
    out:[4]B
    #unroll for q in 0..<4 {
        l:=cast(U)transmute(B)(^[4]u32)(&lo[q*4])^
        h:=cast(U)transmute(B)(^[4]u32)(&hi[q*4])^
        x:=cast(U)transmute(B)(^[4]u32)(&w[q*4])^
        out[q]=cast(B)simd.shr(l*(U(64)-x)+h*x+U(32),U(6))
    }
    when RB>0 {
        for &o in out {
            switch rotation {
            case 1: o=simd.shuffle(o,o,3,1,2,0,7,5,6,4,11,9,10,8,15,13,14,12)
            case 2: o=simd.shuffle(o,o,0,3,2,1,4,7,6,5,8,11,10,9,12,15,14,13)
            case 3: o=simd.shuffle(o,o,0,1,3,2,4,5,7,6,8,9,11,10,12,13,15,14)
            }
        }
    }
    texels=transmute([16][4]u8)out
    return
}

// The four common buckets are ordered for two-bit tags. Flat mode 5 stores
// one RGB triple and no RGB indices. A canonical solid stores four bytes
// including full-precision alpha, without rotation or alpha indices.
@(private)
BC7_SOLID :: 0
@(private)
BC7_SEPARATE :: 1
@(private)
BC7_LINE :: 2
@(private)
BC7_SPLIT :: 3
@(private)
BC7_FLAT :: 4
@(private)
BC7_NATIVE :: 5
@(private)
BC7_BUCKETS :: 11 // native 0, 2, 3, 4, 7 and the reserved prefix

// Derived directly from the Khronos BC7 Mode 6 spec (7-bit endpoints expanded via
// e(x) = (x<<1)|(x>>6) with 4-bit index 5 weight 21/64): for any byte v in 0..255,
// choosing a = v>>1 and b = v-a-(a>>6) satisfies |a-b|<=1 and
// ((43*e(a) + 21*e(b) + 32) >> 6) == v identically for all 256 values. When a==b for
// every RGB channel (v == e(a)), index 0 is used instead. Clean-room derivation.
@(private)
bc7_solid_byte :: #force_inline proc "contextless" (pair:u64) -> u64 {
    a:=pair&127
    return a+(pair>>7&127)+(a>>6)
}

@(private)
bc7_solid_pair :: #force_inline proc "contextless" (v:u64) -> u64 {
    a:=v>>1
    return a|((v-a-(a>>6))<<7)
}

@(private)
bc7_bucket :: #force_inline proc "contextless" (b:[^]u8) -> int {
    first:=b[0]
    if first&63==32 {
        lo,hi:=u64(field_load(b,u64le)),u64(field_load(b[8:],u64le))
        RGB :: (127<<8)|(127<<22)|(127<<36)
        flat:=(lo~(lo>>7))&RGB==0
        if first==32 && hi>>33==0 {
            a:=u16(lo>>50|hi<<14)
            if u8(a)==u8(a>>8) {
                if flat && hi>>2==0 {return BC7_SOLID}
                if !flat && hi>>2==0x2aaa_aaab {
                    #unroll for c in 0..<3 {
                        pair:=lo>>uint(8+c*14)
                        if bc7_solid_byte(pair)>>1!=pair&127 {return BC7_SEPARATE}
                    }
                    return BC7_SOLID
                }
            }
        }
        if flat && hi>>2&0x7fff_ffff==0 {return BC7_FLAT}
        return BC7_SEPARATE
    }
    buckets:=[9]int{5,BC7_SPLIT,6,7,8,BC7_SEPARATE,BC7_LINE,9,10}
    return buckets[bits.trailing_zeros(first)]
}

// Packed data channels can be independent. Sample adjacent endpoint changes
// across the mip and keep RGB if subtracting green amplifies them.
@(private)
bc7_use_green :: proc "contextless" (blocks:[]u8) -> bool {
    n:=len(blocks)/16
    raw,residual:=0,0
    last:[3]int
    for i:=0;i<n;i+=max(n/2048,1) {
        x:=u64(field_load(raw_data(blocks)[i*16:],u64le))
        if x&63!=32 {continue}
        v:=[3]int{int(x>>8&127),int(x>>22&127),int(x>>36&127)}
        d:=v-last
        last=v
        raw+=abs(d.r)+abs(d.b)
        residual+=abs(d.r-d.g)+abs(d.b-d.g)
    }
    return residual<=raw
}

@(private)
bc7_color_store :: #force_inline proc "contextless" (out:[^]u8,r,g,b:u64,green:bool,$MASK:u8) {
    base:=g if green else 0
    out[0]=u8(r-base)&MASK
    out[1]=u8(g)&MASK
    out[2]=u8(b-base)&MASK
}

@(private)
bc7_color_load :: #force_inline proc "contextless" (p:[^]u8,green:bool,$MASK:u64) -> (r,g,b:u64) {
    g=u64(p[1])&MASK
    base:=g if green else 0
    return (u64(p[0])+base)&MASK,g,(u64(p[2])+base)&MASK
}

@(private)
bc_pack_anchor :: #force_inline proc "contextless" (v:u64,pos:u32) -> u64 {
    low:=(u64(1)<<pos)-1
    return (v&low)|((v>>1)&~low)
}

@(private)
bc_indices3_expand :: #force_inline proc "contextless" (v,partition:u64) -> u64 {
    anchor:=u32(BC7_ANCHORS_2[partition])*3+2
    return bc7_insert_zero(bc7_insert_zero(v,2),anchor)
}

@(private)
bc_indices3_pack :: #force_inline proc "contextless" (v,partition:u64) -> u64 {
    anchor:=u32(BC7_ANCHORS_2[partition])*3+2
    return bc_pack_anchor(bc_pack_anchor(v,anchor),2)
}

@(private)
bc_indices3_valid :: #force_inline proc "contextless" (v,partition:u64) -> bool {
    anchor:=u32(BC7_ANCHORS_2[partition])*3+2
    return v&(4|(u64(1)<<anchor))==0
}

// All high bits unused by the mode and all reinserted anchor bits must be
// zero. The same validation runs before exposing a mip to the upload shader.
@(private)
bc7_planes_valid :: proc "contextless" (p:Field_Planes,m,n:int) -> bool {
    switch m {
    case BC7_SOLID: // All RGBA values have a unique encoding.
    case BC7_SEPARATE,BC7_FLAT:
        for i in 0..<n {
            col:=p[0][i*(6 if m==BC7_SEPARATE else 3):]
            if col[2]&128!=0 || p[3][i*4]&2!=0 {return false}
            if m==BC7_SEPARATE {
                if (col[3]|col[4]|col[5])&128!=0 || p[2][i*4]&2!=0 {return false}
            }
        }
    case BC7_LINE:
        for i in 0..<n {
            if field_read6(p[0][i*6:])&0x8080_8080_8080!=0 || p[2][i*8]&8!=0 {return false}
        }
    case BC7_SPLIT:
        for i in 0..<n {
            col:=p[0][i*12:]
            if (field_read6(col)|field_read6(col[6:]))&0xc0c0_c0c0_c0c0!=0 ||
                !bc_indices3_valid(field_read6(p[2][i*6:]),u64(p[1][i]&63)) {return false}
        }
    case:
        for i in 0..<n {
            first:=p[0][8*i]
            native:=[6]int{0,2,3,4,7,8}
            if int(bits.trailing_zeros(first))!=native[m-BC7_NATIVE] {
                return false
            }
        }
    }
    return true
}

@(private)
bc7_planes_move :: #force_inline proc "contextless" (b:[^]u8,p:Field_Planes,m,i:int,
    join,green:bool) {
    x,y:u64
    if !join {x,y=u64(field_load(b,u64le)),u64(field_load(b[8:],u64le))}
    switch m {
    case BC7_SOLID:
        col:=p[0][3*i:]
        if join {
            r,g,blue:=bc7_color_load(col,green,255)
            a:=u64(p[1][i])*257
            x=32|bc7_solid_pair(r)<<8|bc7_solid_pair(g)<<22|bc7_solid_pair(blue)<<36|a<<50
            y=a>>14
            if ((r~(r>>7))|(g~(g>>7))|(blue~(blue>>7)))&1!=0 {y|=0x2aaa_aaab<<2}
        } else {
            bc7_color_store(col,bc7_solid_byte(x>>8),bc7_solid_byte(x>>22),
                bc7_solid_byte(x>>36),green,255)
            p[1][i]=u8(x>>50)
        }
    case BC7_SEPARATE,BC7_FLAT:
        flat:=m==BC7_FLAT
        col:=p[0][i*(3 if flat else 6):]
        if join {
            r,g,blue:=bc7_color_load(col,green,127)
            r1,g1,b1:=r,g,blue
            rot:=u64(col[0]>>7)|u64(col[1]>>7)<<1
            a:=u64(field_load(p[1][2*i:],u16le))
            y=bc_pack_anchor(u64(field_load(p[3][4*i:],u32le)),1)<<33
            if !flat {
                r1,g1,b1=bc7_color_load(col[3:],green,127)
                y|=bc_pack_anchor(u64(field_load(p[2][4*i:],u32le)),1)<<2
            }
            x=32|rot<<6|r<<8|r1<<15|g<<22|g1<<29|blue<<36|b1<<43|a<<50
            y|=a>>14
        } else {
            bc7_color_store(col,x>>8,x>>22,x>>36,green,127)
            col[0]|=u8(x<<1)&128
            col[1]|=u8(x)&128
            field_store(p[1][2*i:],u16le(x>>50|y<<14))
            field_store(p[3][4*i:],u32le(bc7_insert_zero(y>>33,1)))
            if !flat {
                bc7_color_store(col[3:],x>>15,x>>29,x>>43,green,127)
                field_store(p[2][4*i:],u32le(bc7_insert_zero((y>>2)&0x7fff_ffff,1)))
            }
        }
    case BC7_LINE:
        col:=p[0][6*i:]
        if join {
            r,g,blue:=bc7_color_load(col,green,127)
            r1,g1,b1:=bc7_color_load(col[3:],green,127)
            // Alpha and its p-bit form one decoded byte per endpoint.
            a0,a1:=u64(p[1][2*i]),u64(p[1][2*i+1])
            a:=a0>>1|a1>>1<<7|(a0&1)<<14|(a1&1)<<15
            x=64|r<<7|r1<<14|g<<21|g1<<28|blue<<35|b1<<42|a<<49
            y=a>>15|bc_pack_anchor(u64(field_load(p[2][8*i:],u64le)),3)<<1
        } else {
            bc7_color_store(col,x>>7,x>>21,x>>35,green,127)
            bc7_color_store(col[3:],x>>14,x>>28,x>>42,green,127)
            p[1][2*i]=u8(x>>48&254|x>>63)
            p[1][2*i+1]=u8(x>>55&254|y&1)
            field_store(p[2][8*i:],u64le(bc7_insert_zero(y>>1,3)))
        }
    case BC7_SPLIT:
        col:=p[0][12*i:]
        if join {
            tag:=u64(p[1][i])
            x=2|(tag&63)<<2
            y=(tag>>6)<<16|bc_indices3_pack(field_read6(p[2][6*i:]),tag&63)<<18
            blue:u64
            #unroll for e in 0..<4 {
                r,g,b0:=bc7_color_load(col[3*e:],green,63)
                x|=r<<uint(8+6*e)|g<<uint(32+6*e)
                blue|=b0<<uint(6*e)
            }
            x|=blue<<56
            y|=blue>>8
        } else {
            blue:=x>>56|y<<8
            #unroll for e in 0..<4 {
                bc7_color_store(col[3*e:],x>>uint(8+6*e),x>>uint(32+6*e),blue>>uint(6*e),green,63)
            }
            p[1][i]=u8((x>>2)&63|y>>10&192)
            field_write6(p[2][6*i:],bc_indices3_expand(y>>18,(x>>2)&63))
        }
    case:
        if join {x,y=u64(field_load(p[0][8*i:],u64le)),u64(field_load(p[1][8*i:],u64le))}
        else {
            field_store(p[0][8*i:],u64le(x))
            field_store(p[1][8*i:],u64le(y))
        }
    }
    if join {
        field_store(b,u64le(x))
        field_store(b[8:],u64le(y))
    }
}
