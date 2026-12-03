package mirai_simd

import "base:runtime"
import cmath "core:math"
import "core:sys/info"
import math "mirai:std/math"
import nvol "mirai:third_party/nvol"

// The engine's one door to nvol's SIMD kernels (third_party/nvol). Only this package imports
// nvol; it takes and gives the engine's data (f32, interleaved complex, grids), and each
// algorithm takes the kind to run as a parameter, so one binary compares them:
//
//   Scalar   the engine's own loop (std/math): the reference
//   Float    nvol's f32 lanes: the same bits as Scalar on every CPU, by construction (each
//            lane runs the scalar's operations in its order, one rounding each, no fusing)
//   Integer  nvol's fixed point (Q15, i32 sums): its own bits, the same on every CPU, an
//            approximation of Scalar whose error the tests bound
//
// Rollback compares the hashes of machines: a kind whose bits depended on the CPU would break
// it, and none does. What a kind changes in a world is the world's choice (a field of the
// component that asks), never the machine's.
Kind :: enum u32 {Scalar, Float, Integer}

// The vector path nvol's dispatch takes on this CPU (AVX2 where the CPU and the OS have it), for
// logs and reports.
path :: proc "contextless" () -> string {
    when ODIN_ARCH==.amd64 {
        features:=info.cpu_features()
        return .avx2 in features && .os_xsave in features ? "avx2" : "sse2"
    } else when ODIN_ARCH==.arm64 {return "neon"}
    else {return "scalar"}
}

// ---- Complex FFT of many sequences at once ----

// Up to most sequences of m complex f32 in the planar batch layout nvol works in: element e of
// every sequence is a row of 2*count f32, the count real parts then the count imaginary parts
// (planar_re, planar_im). fft_batch_use sets count, then gather into it, transform, scatter out.
Fft_Batch :: struct {
    m,count,most:int,
    fft:math.Fft_Complex, // m: bit reversal and f32 twiddles, the tables of Scalar and Float
    twiddle_q15:[]i16,    // m/2 complex: round(32767 e^(-2 pi i k/m)), of Integer
    planar:[]f32,         // 2*m*count
    q15:[]i16,            // 2*m*count, Integer's work
    scale:[]f32,          // count, Integer's exponent of each sequence
    line:[]f32,           // 2*m, Scalar's one sequence
}

// most is rounded up to a multiple of 16 (nvol's widest vector of i16); m up to a power of two.
fft_batch_init :: proc(b:^Fft_Batch,m,most:int,allocator:runtime.Allocator) -> (failed:runtime.Allocator_Error) {
    defer if failed!=nil {fft_batch_destroy(b,allocator)}
    math.fft_complex_init(&b.fft,m,allocator) or_return
    b.m=b.fft.m
    b.most=(max(most,1)+15)&~15
    b.count=b.most
    b.twiddle_q15=make([]i16,max(b.m,2),allocator) or_return
    for k in 0..<b.m/2 {
        angle:=-2*cmath.PI*f64(k)/f64(b.m)
        b.twiddle_q15[2*k],b.twiddle_q15[2*k+1]=i16(cmath.round(32767*cmath.cos(angle))),i16(cmath.round(32767*cmath.sin(angle)))
    }
    b.planar=make([]f32,2*b.m*b.most,allocator) or_return
    b.q15=make([]i16,2*b.m*b.most,allocator) or_return
    b.scale=make([]f32,b.most,allocator) or_return
    b.line=make([]f32,2*b.m,allocator) or_return
    return
}

fft_batch_destroy :: proc(b:^Fft_Batch,allocator:runtime.Allocator) {
    math.fft_complex_destroy(&b.fft,allocator)
    delete(b.twiddle_q15,allocator);delete(b.planar,allocator);delete(b.q15,allocator)
    delete(b.scale,allocator);delete(b.line,allocator)
    b^={}
}

// The next transform holds count sequences (at most most): the layout's count is that rounded up
// to 16, whose sequences past count are zeros (transformed, never read). Returns the layout's
// count, the stride of planar.
fft_batch_use :: proc "contextless" (b:^Fft_Batch,count:int) -> int #no_bounds_check {
    n:=min((max(count,1)+15)&~15,b.most)
    b.count=n
    if count<n {
        for e in 0..<2*b.m {
            for t in count..<n {b.planar[e*n+t]=0}
        }
    }
    return n
}

// The real and the imaginary part of element e of sequence t.
planar_re :: #force_inline proc "contextless" (b:^Fft_Batch,e,t:int) -> ^f32 {return &b.planar[2*e*b.count+t]}
planar_im :: #force_inline proc "contextless" (b:^Fft_Batch,e,t:int) -> ^f32 {return &b.planar[(2*e+1)*b.count+t]}

// Transforms the batch in place, as math.fft_complex would each sequence: sign -1 forward, 1
// inverse, neither scaled.
fft_batch :: proc "contextless" (kind:Kind,b:^Fft_Batch,sign:f32) #no_bounds_check {
    m,n:=b.m,b.count
    switch kind {
    case .Scalar:
        for t in 0..<n {
            for e in 0..<m {b.line[2*e],b.line[2*e+1]=b.planar[2*e*n+t],b.planar[(2*e+1)*n+t]}
            math.fft_complex(&b.fft,b.line,sign)
            for e in 0..<m {b.planar[2*e*n+t],b.planar[(2*e+1)*n+t]=b.line[2*e],b.line[2*e+1]}
        }
    case .Float:
        nvol.nvol_fft_complex_batch(([^]u8)(raw_data(b.planar)),uint(m),uint(n),([^]u8)(raw_data(b.fft.reverse)),
            ([^]u8)(raw_data(b.fft.twiddle)),sign>0?1:0)
    case .Integer:
        // Each sequence its own exponent: its largest part to 23170 (32767/sqrt 2: any phase
        // fits), then back times m (the Q15 transform gives the DFT / m).
        for t in 0..<n {
            top:f32
            for e in 0..<2*m {top=max(top,abs(b.planar[e*n+t]))}
            b.scale[t]=top>0?23170/top:0
        }
        for e in 0..<2*m {
            for t in 0..<n {b.q15[e*n+t]=i16(cmath.round(b.planar[e*n+t]*b.scale[t]))}
        }
        nvol.nvol_fft_complex_batch_q15(([^]u8)(raw_data(b.q15)),uint(m),uint(n),([^]u8)(raw_data(b.fft.reverse)),
            ([^]u8)(raw_data(b.twiddle_q15)),sign>0?1:0)
        for t in 0..<n {b.scale[t]=b.scale[t]>0?f32(m)/b.scale[t]:0}
        for e in 0..<2*m {
            for t in 0..<n {b.planar[e*n+t]=f32(b.q15[e*n+t])*b.scale[t]}
        }
    }
}

// ---- 13 x 13 correlation ----

// out[y][x] = the sum over dy, then dx (0..12) of taps[dy][dx] * src[y+dy][x+dx], from +0 in that
// order: src (w+12) x (h+12) with 6 cells of padding each side, taps 169, out w x h, row-major.
// Integer converts in and out (src to Q15 by its largest value, the taps so that no sum leaves
// i32) through the scratch of conv13_init.
Conv13 :: struct {
    w,h:int,
    src:[]i16,  // (w+12) x (h+12)
    taps:[13*13]i16,
    out:[]i32,  // w x h
}

// w a multiple of 16.
conv13_init :: proc(c:^Conv13,w,h:int,allocator:runtime.Allocator) -> (failed:runtime.Allocator_Error) {
    assert(w%16==0 && w>0 && h>0)
    defer if failed!=nil {conv13_destroy(c,allocator)}
    c.w,c.h=w,h
    c.src=make([]i16,(w+12)*(h+12),allocator) or_return
    c.out=make([]i32,w*h,allocator) or_return
    return
}

conv13_destroy :: proc(c:^Conv13,allocator:runtime.Allocator) {
    delete(c.src,allocator);delete(c.out,allocator)
    c^={}
}

conv13 :: proc "contextless" (kind:Kind,c:^Conv13,out,src:[]f32,taps:^[13*13]f32) #no_bounds_check {
    w,h:=c.w,c.h
    P:=w+12
    switch kind {
    case .Scalar:
        for y in 0..<h {
            for x in 0..<w {
                sum:f32
                for dy in 0..<13 {
                    row:=src[(y+dy)*P+x:][:13]
                    for dx in 0..<13 {sum+=taps[dy*13+dx]*row[dx]}
                }
                out[y*w+x]=sum
            }
        }
    case .Float:
        nvol.nvol_conv13_f32(([^]u8)(raw_data(out)),([^]u8)(raw_data(src)),([^]u8)(&taps[0]),uint(w),uint(h))
    case .Integer:
        top,most,total:f32
        for x in src[:P*(h+12)] {top=max(top,abs(x))}
        for t in taps {most=max(most,abs(t));total+=abs(t)}
        if top==0 || most==0 {
            for &x in out[:w*h] {x=0}
            return
        }
        // the data to +-32767; the taps as large as fit with their absolute sum at most 65535 once
        // rounded (169 roundings add at most 84.5), so that no sum leaves i32
        s:=32767/top
        t:=min(32767/most,65450/total)
        for x,i in src[:P*(h+12)] {c.src[i]=i16(cmath.round(x*s))}
        for x,i in taps {c.taps[i]=i16(cmath.round(x*t))}
        nvol.nvol_conv13_q15(([^]u8)(raw_data(c.out)),([^]u8)(raw_data(c.src)),([^]u8)(&c.taps[0]),uint(w),uint(h))
        back:=1/(s*t)
        for x,i in c.out[:w*h] {out[i]=f32(x)*back}
    }
}
