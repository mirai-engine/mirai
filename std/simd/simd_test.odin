package mirai_simd

import "core:math"
import "core:sync"
import "core:testing"
import nvol "mirai:third_party/nvol"

// The shared pattern of an algorithm of this door: Float gives Scalar's bits on every path nvol
// can take (forced by its test hook), Integer gives the same bits on every path and stays within
// its error of the exact result. Adopting another algorithm adds a case of each.

@(private="file")
Rng :: struct {s:u64}
@(private="file")
next :: proc(r:^Rng) -> u64 {r.s~=r.s<<13;r.s~=r.s>>7;r.s~=r.s<<17;return r.s}

// Values over many magnitudes, signed zeros, subnormals and values around 1 (rounding ties).
@(private="file")
value :: proc(r:^Rng) -> f32 {
    switch next(r)%40 {
    case 0: return 0
    case 1: return transmute(f32)u32(0x8000_0000)
    case 2: return transmute(f32)u32(next(r)%0x7FFFFF+1)
    case 3: return 1+f32(i32(next(r)%16)-8)*f32(math.ldexp(1.0,-23))
    }
    return (f32(next(r)%2_000_001)/1_000_000-1)*f32(math.ldexp(1.0,int(next(r)%40)-20))
}

// The paths of x86_64 (the hook: 1 AVX2, 0 SSE2/SSSE3, 3 SSE2 alone); NEON is the only one of aarch64.
@(private="file", rodata)
PATHS := [3]int{1,0,3} when ODIN_ARCH==.amd64 else [3]int{-1,-1,-1}

// The hook is nvol's, one for the process: the tests that force paths take turns.
@(private="file")
hook_lock:sync.Mutex

@(private="file")
paths :: proc() -> []int {
    when ODIN_ARCH==.amd64 {return PATHS[:]} else {return PATHS[:1]}
}

@(private="file")
batch_fill :: proc(b:^Fft_Batch,count:int,r:^Rng) {
    n:=fft_batch_use(b,count)
    for e in 0..<2*b.m {
        for t in 0..<count {b.planar[e*n+t]=value(r)}
    }
}

@(test)
float_fft_is_the_scalar_bit_for_bit :: proc(t:^testing.T) {
    sync.mutex_lock(&hook_lock)
    defer sync.mutex_unlock(&hook_lock)
    defer nvol.nvol_test_set_avx2(-1)
    for m in ([]int{1,2,4,8,16,32,64,128,256,512,1024}) {
        b:Fft_Batch
        testing.expect(t,fft_batch_init(&b,m,48,context.allocator)==nil)
        defer fft_batch_destroy(&b,context.allocator)
        want:=make([]f32,2*m*48,context.temp_allocator)
        for count in ([]int{5,16,48}) {
            for sign in ([]f32{-1,1}) {
                for hook in paths() {
                    nvol.nvol_test_set_avx2(hook)
                    r:=Rng{u64(m*1000+count)+u64(sign>0)}
                    batch_fill(&b,count,&r)
                    fft_batch(.Scalar,&b,sign)
                    copy(want,b.planar[:len(want)])
                    r=Rng{u64(m*1000+count)+u64(sign>0)}
                    batch_fill(&b,count,&r)
                    fft_batch(.Float,&b,sign)
                    same:=true
                    for e in 0..<2*m {
                        for s in 0..<count {same&=transmute(u32)b.planar[e*b.count+s]==transmute(u32)want[e*b.count+s]}
                    }
                    testing.expectf(t,same,"Float is Scalar's bits: m %v, count %v, sign %v, path %v",m,count,sign,hook)
                }
            }
        }
    }
    free_all(context.temp_allocator)
}

@(test)
integer_fft_is_one_on_every_path_and_near_the_dft :: proc(t:^testing.T) {
    sync.mutex_lock(&hook_lock)
    defer sync.mutex_unlock(&hook_lock)
    defer nvol.nvol_test_set_avx2(-1)
    for m in ([]int{8,64,128,256}) {
        b:Fft_Batch
        testing.expect(t,fft_batch_init(&b,m,32,context.allocator)==nil)
        defer fft_batch_destroy(&b,context.allocator)
        first:=make([]f32,2*m*32,context.temp_allocator)
        input:=make([]f32,2*m*32,context.temp_allocator)
        for hook,i in paths() {
            nvol.nvol_test_set_avx2(hook)
            r:=Rng{u64(m)}
            n:=fft_batch_use(&b,32)
            for &x in b.planar[:2*m*n] {x=f32(next(&r)%2001)/1000-1}
            copy(input,b.planar)
            fft_batch(.Integer,&b,-1)
            if i==0 {
                copy(first,b.planar)
                // against the DFT in f64, sequence by sequence: the SNR of fixed point on white noise
                // (the worst case: no bin stands out); a sea is a few loud bins
                err,ref:f64
                for s in 0..<n {
                    for k in 0..<m {
                        re,im:f64
                        for e in 0..<m {
                            a:=-2*math.PI*f64(k*e%m)/f64(m)
                            xr,xi:=f64(input[2*e*n+s]),f64(input[(2*e+1)*n+s])
                            re+=xr*math.cos(a)-xi*math.sin(a)
                            im+=xr*math.sin(a)+xi*math.cos(a)
                        }
                        dr,di:=f64(b.planar[2*k*n+s])-re,f64(b.planar[(2*k+1)*n+s])-im
                        err+=dr*dr+di*di
                        ref+=re*re+im*im
                    }
                }
                snr:=10*math.log10(ref/err)
                testing.expectf(t,snr>50,"Integer near the DFT: m %v, SNR %.1f dB",m,snr)
            } else {
                same:=true
                for x,j in first {same&=transmute(u32)x==transmute(u32)b.planar[j]}
                testing.expectf(t,same,"Integer is one on every path: m %v, path %v",m,hook)
            }
        }
    }
    free_all(context.temp_allocator)
}

@(test)
conv13_float_is_the_scalar_and_integer_is_near :: proc(t:^testing.T) {
    sync.mutex_lock(&hook_lock)
    defer sync.mutex_unlock(&hook_lock)
    defer nvol.nvol_test_set_avx2(-1)
    W,H::64,64
    c:Conv13
    testing.expect(t,conv13_init(&c,W,H,context.allocator)==nil)
    defer conv13_destroy(&c,context.allocator)
    src:=make([]f32,(W+12)*(H+12),context.temp_allocator)
    want:=make([]f32,W*H,context.temp_allocator)
    got:=make([]f32,W*H,context.temp_allocator)
    first:=make([]f32,W*H,context.temp_allocator)
    taps:[13*13]f32
    r:=Rng{77}
    for &x in src {x=value(&r)}
    for &x in taps {x=value(&r)}
    conv13(.Scalar,&c,want,src,&taps)
    for hook in paths() {
        nvol.nvol_test_set_avx2(hook)
        conv13(.Float,&c,got,src,&taps)
        same:=true
        for x,j in want {same&=transmute(u32)x==transmute(u32)got[j]}
        testing.expectf(t,same,"conv13 Float is Scalar's bits: path %v",hook)
    }
    // Integer, on data a ripple grid holds (heights within a few times each other) and the
    // kernel's own scale: near the f32 sums, and one result on every path
    for &x in src {x=f32(next(&r)%2001)/1000-1}
    for &x in taps {x=f32(next(&r)%2001)/100000-0.01}
    taps[6*13+6]=1
    conv13(.Scalar,&c,want,src,&taps)
    for hook,i in paths() {
        nvol.nvol_test_set_avx2(hook)
        conv13(.Integer,&c,got,src,&taps)
        if i==0 {
            err,ref:f64
            for x,j in want {d:=f64(got[j]-x);err+=d*d;ref+=f64(x)*f64(x)}
            snr:=10*math.log10(ref/err)
            testing.expectf(t,snr>60,"conv13 Integer near the f32 sums: SNR %.1f dB",snr)
            copy(first,got)
        } else {
            same:=true
            for x,j in first {same&=transmute(u32)x==transmute(u32)got[j]}
            testing.expectf(t,same,"conv13 Integer is one on every path: path %v",hook)
        }
    }
    free_all(context.temp_allocator)
}
