package data

import "base:intrinsics"

@(private)
Filter :: struct {stride,planes:int,second:bool}

// The first-order two-plane filter operates on little-endian words. Biasing
// by 128 makes all differences in [-128,127] share a zero high byte.
@(private="file") WORD_DELTA :: Filter{2,2,false}
@(private) FIELD_DELTAS :: 8
@(private="file") Words :: #simd[8]u16

@(private="file")
predictable :: #force_inline proc "contextless" (v:Bytes16) -> Bytes16 {
    return -(intrinsics.simd_lanes_eq(v,Bytes16{})*2 +
             intrinsics.simd_lanes_lt(v+3,Bytes16(7)))
}

@(private)
sample_sum :: #force_inline proc "contextless" (v:Bytes16) -> int {
    pairs:=transmute(#simd[8]u16)v
    return int(intrinsics.simd_reduce_add_ordered((pairs&255)+intrinsics.simd_shr(pairs,8)))
}

@(private="file") SAMPLES :: 16
@(private="file") PERIOD :: 128

@(private="file")
sample_position :: #force_inline proc "contextless" (bytes,index:int) -> int {
    return 2*PERIOD+index*((bytes-2*PERIOD-16)/(SAMPLES-1))
}

// On text and blocks with little word or vector alignment, use a five-byte
// minimum for new distances. These streams rarely repay building a dictionary.
@(private)
prefers_long_keys :: proc "contextless" (src:[]u8) -> bool {
    if len(src)<8192 {return false}
    printable,zero,words,vectors:Bytes16
    for j in 0..<SAMPLES {
        i:=sample_position(len(src),j)
        x:=intrinsics.unaligned_load((^Bytes16)(&src[i]))
        printable-=intrinsics.simd_lanes_lt(x-32,Bytes16(95))
        zero-=intrinsics.simd_lanes_eq(x,Bytes16{})
        words-=intrinsics.simd_lanes_eq(x,intrinsics.unaligned_load((^Bytes16)(&src[i-4])))
        vectors-=intrinsics.simd_lanes_eq(x,intrinsics.unaligned_load((^Bytes16)(&src[i-16])))
    }
    z:=sample_sum(zero)
    return sample_sum(printable)>=208 || z<48 && max(sample_sum(words),sample_sum(vectors))<z+16
}

// A sample of 256 bytes scores exact predictions three times as highly as
// differences of one to three. Related strides can describe the same records.
// Price those alternatives against the unfiltered block, preserving its history.
@(private)
try_filter :: proc "contextless" (w:^Encode_Work,profile:Profile,src,output:[]u8,
    frame_bytes:=0) -> int {
    early:=frame_bytes>0
    multi:=frame_bytes>BLOCK_BYTES
    if len(src)<(4096 if profile==.Fast else 2048) || len(output)<len(src)/512 {return 0}
    sample:[SAMPLES]Bytes16
    pos:[SAMPLES]int
    printable,zeros:Bytes16
    for &x,i in sample {
        pos[i]=sample_position(len(src),i)
        x=intrinsics.unaligned_load((^Bytes16)(&src[pos[i]]))
        printable-=intrinsics.simd_lanes_lt(x-32,Bytes16(95))
        zeros-=intrinsics.simd_lanes_eq(x,Bytes16{})
    }
    if sample_sum(printable)>208 {return 0}
    // Count varying 16-bit values whose deltas fit in a signed byte.
    close,equal:Words
    for at in pos {
        i:=at&~1
        delta:=intrinsics.unaligned_load((^Words)(&src[i]))-
               intrinsics.unaligned_load((^Words)(&src[i-2]))
        close-=intrinsics.simd_lanes_lt(delta+128,Words(256))
        equal-=intrinsics.simd_lanes_eq(delta,Words{})
    }
    hits:=intrinsics.simd_reduce_add_ordered(close)
    words:=hits>=96 && hits-intrinsics.simd_reduce_add_ordered(equal)>=24
    if early && profile==.Fast && len(src)>16384 && words && hits>=112 {
        n:=filter_trial(w,profile,src,output[:len(src)*2/3],WORD_DELTA)
        // The trial indexed transformed bytes. Restart before any direct block,
        // including this one if the transform missed its size target.
        if multi {index_begin(w,frame_bytes,profile)}
        if n>0 {return n}
    }
    if multi {return 0}
    zero:=sample_sum(zeros)
    scores:[PERIOD+1]int
    best,score:=0,0
    for d in ([?]int{1,2,3,4,6,8,12,16,20,24,28,32,36,40,48,56,64,80,96,128}) {
        counts:Bytes16
        for x,i in sample {
            y:=intrinsics.unaligned_load((^Bytes16)(&src[pos[i]-d]))
            counts+=predictable(x-y)
        }
        total:=sample_sum(counts)
        scores[d]=total
        if total>score+4 {score,best=total,d}
    }
    // Weak predictors can still pay off when the direct parse saved little.
    if !early && profile==.Fast && score<384 && 4*len(output)<=3*len(src) {return 0}
    if score<96 || score==768 {return 0}
    second:Bytes16
    for x,i in sample {
        y:=intrinsics.unaligned_load((^Bytes16)(&src[pos[i]-best]))
        z:=intrinsics.unaligned_load((^Bytes16)(&src[pos[i]-2*best]))
        second+=predictable(x-y-y+z)
    }
    next:=sample_sum(second)
    fast:=profile==.Fast
    dense:=len(output)<len(src)/2
    strong:=score>=zero*3+64 || next>score
    // Exact repeats alone also score highly on block-compressed bytes.
    // Require a stronger second difference to preselect a wide stride.
    if early {
        if !strong || next*2<score || best>6 && next<=score {return 0}
        if !fast || len(src)>16384 {
            if best<=32 || next<score+4 || !fast && score<384 {return 0}
        }
    } else if !words && best!=2 {
        if best<=16 && score<384 {return 0}
        if best!=6 && (next*5<score*4 ||
           best<=16 && next*50<score*49 && len(output)>=len(src)/8) {return 0}
    }
    a,b:Filter
    switch best {
    case 2,3,6:
        if !strong && !words {return 0}
        n:=2 if best==2 else 3
        a={best,n,next>=score}
        if best==3 && scores[1]>=score/2 {b={1,1,false}}
        else if !fast {b={best,n,!a.second}}
    case 12,48:
        a={best,4 if best==12 else 1,false}
        if best==48 {b={12,4,false}}
        else if scores[6]*2>=score && scores[6]>zero*3+48 {b={6,3,false}}
        else if scores[48]+32>=score {b={48,1,false}}
        else if !fast {b={0,4,false}}
    case 16:
        if !words && next<=score && dense {return 0}
        if !dense || next>score || 3*len(output)>=len(src) && strong {a={16,16,false}}
        if zero>=128 && max(scores[2],scores[4])>=512 {
            n:=2 if scores[2]>scores[4] else 4
            b={n,n,false}
        } else if !fast && !dense {b={0,16,false}}
    case:
        if best>32 && (next+32>=score || !fast) {a={best,1,false}}
        else if best%4==0 && (score>=512 || !fast && strong) {a={best,4,false}}
        else if best==1 && strong && !fast {a={1,1,next>=score}}
        if !fast && zero>=32 && best%4==0 && !strong {b={0,4,false}}
    }
    if scores[4]>=512 && scores[4]+32>=score && best!=4 {b={4,4,false}}
    if early {
        if a.planes==0 {return 0}
        // Without the direct parse as a price, require at least a third
        // off the input. The caller retries directly if the trial does not fit.
        return filter_trial(w,profile,src,output[:len(src)*2/3],a)
    }
    if fast && len(src)<32768 && a.planes!=0 {b={}}
    // Compare wire bytes plus the estimated decode cost in bytes. Charge
    // every candidate so a cheaper inverse can replace a smaller one.
    price,size:=len(output),0
    candidates:=[4]Filter{a,b,{},{}}
    if best%4==0 && score>=512 && zero>=80 {
        // Repeated fields often score just as well at a multiple of the row size.
        stride:=best
        for stride%8==0 && scores[stride/2]+32>=score {stride/=2}
        candidates[3]={stride,FIELD_DELTAS,false}
    }
    if words && a!=WORD_DELTA && b!=WORD_DELTA {candidates[2]=WORD_DELTA}
    for f in candidates {
        if f.planes==0 {continue}
        cost:=0
        if profile!=.Ultra {
            cost=len(src)/(384 if f.planes<=4 else 128)
            if f.second {cost+=len(src)/48}
        }
        limit:=price-cost
        if limit<5 {continue}
        if fast && !dense && score<256 && f.planes==16 {continue}
        n:=filter_trial(w,profile,src,output[:limit],f)
        if n>0 {size,price=n,n+cost}
    }
    return size
}

@(private="file")
filter_trial :: proc "contextless" (w:^Encode_Work,profile:Profile,src,dst:[]u8,
    f:Filter) -> int {
    filtered:=w.filtered[:len(src)]
    input:=src
    if f.planes==FIELD_DELTAS {
        field_deltas(src,filtered,f.stride/4,false)
    } else if f==WORD_DELTA {
        input=w.literals[:len(src)]
        copy(input[:2],src[:2])
        for i:=2;i+2<=len(src);i+=2 {
            write16(&input[i],read16(&src[i])-read16(&src[i-2])+128)
        }
        if len(src)&1!=0 {input[len(src)-1]=src[len(src)-1]}
    } else if f.stride!=0 {
        if f.second {
            subtract_literals(w.literals[:len(src)],src,0,f.stride)
            input=w.literals[:len(src)]
        }
        residual:=w.packed[:len(src)] if f.planes>1 else filtered
        subtract_literals(residual,input,0,f.stride)
        input=residual
    }
    if f.planes==2 {reorder(input,filtered,2,false,0,false)}
    if f.planes==3 {reorder(input,filtered,3,false,0,false)}
    if f.planes==4 {reorder(input,filtered,4,false,0,false)}
    if f.planes==16 {reorder(input,filtered,16,false,0,false)}
    index_begin(w,len(src),profile)
    n:=encode_block(w,profile,filtered,0,dst[2:])
    if n==0 {return 0}
    dst[0]=dst[2]|FILTERED
    dst[1]=u8(f.stride)
    dst[2]=u8(f.planes)|u8(f.second)<<7
    return n+2
}

@(private)
undo_filter :: proc "contextless" (src,block:[]u8,f:Filter) {
    stride:=f.stride
    if f.planes==FIELD_DELTAS {
        field_deltas(src,block,stride/4,true)
        return
    }
    if f.second && stride==2 && f.planes==2 {
        reorder(src,block,2,true,2,true)
        return
    }
    if f.second && stride==6 && f.planes==3 {
        reorder(src,block,3,true,6,true)
        return
    }
    if f.planes==2 {
        reorder(src,block,2,true,0,false)
        if f==WORD_DELTA {
            // Undo the bias and accumulate the little-endian values, carrying across vectors.
            if len(block)<2 {return}
            prev:=read16(&block[0])
            i:=2
            for ;i+16<=len(block);i+=16 {
                v:=intrinsics.unaligned_load((^Words)(&block[i]))-128
                v+=transmute(Words)prefix_shift(transmute(Bytes16)v,2)
                v+=transmute(Words)prefix_shift(transmute(Bytes16)v,4)
                v+=transmute(Words)prefix_shift(transmute(Bytes16)v,8)
                v+=Words(prev)
                prev=intrinsics.simd_extract(v,7)
                intrinsics.unaligned_store((^Words)(&block[i]),v)
            }
            for ;i+2<=len(block);i+=2 {
                prev+=read16(&block[i])-128
                write16(&block[i],prev)
            }
            return
        }
    }
    if f.planes==3 {
        if stride==6 {reorder(src,block,3,true,6,false);stride=0}
        else if stride==3 {reorder(src,block,3,true,3,false);stride=0}
        else {reorder(src,block,3,true,0,false)}
    }
    if f.planes==4 {
        switch stride {
        case 4: reorder(src,block,4,true,4,false)
        case 12: reorder(src,block,4,true,12,false)
        case: reorder(src,block,4,true,0,false)
        }
        if stride==4 || stride==12 {stride=0}
    } else if f.planes==16 {
        if stride==16 {reorder(src,block,16,true,16,false);stride=0}
        else {reorder(src,block,16,true,0,false)}
    }
    if stride!=0 {integrate(block,stride)}
    if f.second {integrate(block,f.stride)}
}

@(private="file")
prefix_shift :: #force_inline proc "contextless" (x:Bytes16,$D:int) -> Bytes16 {
    return intrinsics.simd_shuffle(Bytes16{},x,16-D,17-D,18-D,19-D,20-D,21-D,22-D,23-D,
        24-D,25-D,26-D,27-D,28-D,29-D,30-D,31-D)
}

@(private="file")
integrate :: proc "contextless" (block:[]u8,stride:int) {
    switch stride {
    case 1: reorder(block,block,1,true,1,false);return
    case 2: reorder(block,block,1,true,2,false);return
    case 6: reorder(block,block,1,true,6,false);return
    }
    if stride>=16 {
        i:=stride
        for ;i+16<=len(block);i+=16 {add16(raw_data(block),raw_data(block),i,i,stride)}
        for ;i<len(block);i+=1 {block[i]+=block[i-stride]}
        return
    }
    lanes:=Bytes16{0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15}
    order:=SHORT_MATCH_ORDER
    repeat:=order[stride-1]
    prev:Bytes16
    i:=0
    for ;i+16<=len(block);i+=16 {
        v:=intrinsics.unaligned_load((^Bytes16)(&block[i]))
        #unroll for n in 0..<4 {
            d:=stride<<uint(n)
            if d<16 {
                indices:=lanes-u8(d)
                valid:=intrinsics.simd_lanes_lt(indices,Bytes16(16))
                v+=intrinsics.simd_runtime_swizzle(v,indices&15)&valid
            }
        }
        prev=v+intrinsics.simd_runtime_swizzle(prev,repeat)
        intrinsics.unaligned_store((^Bytes16)(&block[i]),prev)
    }
    for j in max(stride,i)..<len(block) {block[j]+=block[j-stride]}
}

@(private="file")
prefix :: #force_inline proc "contextless" (v,prev:Bytes16,$K:int) -> Bytes16 {
    x:=v
    when K<16 {x+=prefix_shift(x,K)}
    when K<8 {x+=prefix_shift(x,K*2)}
    when K<4 {x+=prefix_shift(x,K*4)}
    when K<2 {x+=prefix_shift(x,K*8)}
    order:=SHORT_MATCH_ORDER
    return x+intrinsics.simd_runtime_swizzle(prev,order[K-1])
}

// Transpose sixteen complete rows at a time. When D is set the inverse
// also accumulates the residuals, in the planes or after interleaving.
@(private)
reorder :: proc "contextless" (src,dst:[]u8,$N:int,$JOIN:bool,$D:int,$SECOND:bool) {
    prev,again:[N]Bytes16
    rows:=len(src)/N
    i:=0
    for ;i+16<=rows;i+=16 {
        v:[N]Bytes16
        #unroll for j in 0..<N {
            at:=j*rows+i if JOIN else i*N+j*16
            v[j]=intrinsics.unaligned_load((^Bytes16)(&src[at]))
            when D!=0 && D<16 {
                K :: D/N
                prev[j]=prefix(v[j],prev[j],K)
                v[j]=prev[j]
                when SECOND {
                    again[j]=prefix(v[j],again[j],K)
                    v[j]=again[j]
                }
            }
        }
        when N==3 && !JOIN {
            a,b,c:=v[0],v[1],v[2]
            x:=intrinsics.simd_shuffle(a,b,0,3,6,9,12,15,18,21,24,27,30,0,0,0,0,0)
            y:=intrinsics.simd_shuffle(a,b,1,4,7,10,13,16,19,22,25,28,31,0,0,0,0,0)
            z:=intrinsics.simd_shuffle(a,b,2,5,8,11,14,17,20,23,26,29,0,0,0,0,0,0)
            v[0]=intrinsics.simd_shuffle(x,c,0,1,2,3,4,5,6,7,8,9,10,17,20,23,26,29)
            v[1]=intrinsics.simd_shuffle(y,c,0,1,2,3,4,5,6,7,8,9,10,18,21,24,27,30)
            v[2]=intrinsics.simd_shuffle(z,c,0,1,2,3,4,5,6,7,8,9,16,19,22,25,28,31)
        } else when N==3 {
            x:=intrinsics.simd_shuffle(v[0],v[1],0,16,1,17,2,18,3,19,4,20,5,21,6,22,7,23)
            y:=intrinsics.simd_shuffle(v[0],v[1],8,24,9,25,10,26,11,27,12,28,13,29,14,30,15,31)
            z:=intrinsics.simd_shuffle(x,y,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26)
            v[0]=intrinsics.simd_shuffle(x,v[2],0,1,16,2,3,17,4,5,18,6,7,19,8,9,20,10)
            v[1]=intrinsics.simd_shuffle(z,v[2],0,21,1,2,22,3,4,23,5,6,24,7,8,25,9,10)
            v[2]=intrinsics.simd_shuffle(y,v[2],26,6,7,27,8,9,28,10,11,29,12,13,30,14,15,31)
        } else when N!=1 {
            #unroll for _ in 0..<(1 when N==2 else 2 when N==4 else 4) {
                y:[N]Bytes16
                #unroll for j in 0..<N/2 {
                    when JOIN {
                        a,b:=v[j],v[j+N/2]
                        y[2*j]=intrinsics.simd_shuffle(a,b,0,16,1,17,2,18,3,19,4,20,5,21,6,22,7,23)
                        y[2*j+1]=intrinsics.simd_shuffle(a,b,
                            8,24,9,25,10,26,11,27,12,28,13,29,14,30,15,31)
                    } else {
                        a,b:=v[2*j],v[2*j+1]
                        y[j]=intrinsics.simd_shuffle(a,b,0,2,4,6,8,10,12,14,16,18,20,22,24,26,28,30)
                        y[j+N/2]=intrinsics.simd_shuffle(a,b,
                            1,3,5,7,9,11,13,15,17,19,21,23,25,27,29,31)
                    }
                }
                v=y
            }
        }
        #unroll for j in 0..<N {
            when D==16 {
                prev[0]+=v[j]
                v[j]=prev[0]
            }
            at:=i*N+j*16 if JOIN else j*rows+i
            intrinsics.unaligned_store((^Bytes16)(&dst[at]),v[j])
        }
    }
    tail:=i*N
    for ;i<rows;i+=1 {
        for j in 0..<N {
            when JOIN {dst[i*N+j]=src[j*rows+i]}
            else {dst[j*rows+i]=src[i*N+j]}
        }
    }
    copy(dst[rows*N:],src[rows*N:])
    when D!=0 {
        when SECOND {
            for j in max(D,tail)..<len(dst) {
                prior:=dst[j-D]
                diff:=prior
                if j>=2*D {diff-=dst[j-2*D]}
                dst[j]+=diff+prior
            }
        } else {
            for j in max(tail,D)..<len(dst) {dst[j]+=dst[j-D]}
        }
    }
}
