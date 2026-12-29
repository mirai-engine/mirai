package data

// A word-aligned count of bytes after the first word. Invalid prefixes
// and short tails occupy one word so the census always makes progress.
@(private="file")
record_width :: #force_inline proc "contextless" (x:u32,n:int) -> int {
    if x<12 || x>=2048 || x&3!=0 || n<4 {return 1}
    return min(1+int(x>>2),n)
}

@(private)
is_record_stream :: proc "contextless" (src:[]u8) -> bool {
    if len(src)<4096 || len(src)%4!=0 {return false}
    hits,count:=0,0
    for i in 0..<4 {
        at:=i*(len(src)/16)
        end:=at+128
        for at<end {
            width:=record_width(column_word(src,at),end-at)
            if width>1 {hits+=width;count+=1}
            at+=width
        }
    }
    return hits>=400 && count>=12
}

// Keep variable payloads contiguous. Only transpose the fixed-size header,
// differencing its first two fields in record order.
@(private)
record_columns :: proc "contextless" (src,dst:[]u8,$READ:bool) {
    raw:=dst if READ else src
    cols:=src if READ else dst
    n:=len(src)/4
    heads,rows:=0,0
    for i:=0;i<n; {
        x:=column_word(src,heads if READ else i)
        width:=record_width(x,n-i)
        heads+=1
        rows+=int(width>1)
        i+=width
    }
    body:=4*(heads+3*rows)
    old:[2]u32
    i,row:=0,0
    for j in 0..<heads {
        x:=column_word(src,j if READ else i)
        put_column(dst,i if READ else j,x)
        width:=record_width(x,n-i)
        if width>1 {
            #unroll for k in 0..<3 {
                base:=4*heads+4*k*rows+row
                when READ {
                    v:=u32(0)
                    #unroll for p in 0..<4 {v|=u32(cols[base+p*rows])<<uint(p*8)}
                    if k<2 {v+=old[k];old[k]=v}
                    put_column(raw,i+1+k,v)
                } else {
                    v:=column_word(raw,i+1+k)
                    if k<2 {v,old[k]=v-old[k],v}
                    #unroll for p in 0..<4 {cols[base+p*rows]=u8(v>>uint(p*8))}
                }
            }
            count:=4*(width-4)
            a,b:=4*(i+4),body
            when READ {a,b=b,a}
            copy(dst[b:b+count],src[a:a+count])
            body+=count
            row+=1
        }
        i+=width
    }
}

// Rows of little-endian integers. A signed delta belongs to its field,
// independent of how many zero or sign bytes the other fields have.
@(private)
field_deltas :: proc "contextless" (src,dst:[]u8,stride:int,$READ:bool) {
    n,at:=len(src)/4,0
    for j in 0..<stride {
        prev:u32
        for i:=j;i<n;i+=stride {
            when READ {
                x:=u32(0)
                #unroll for k in 0..<4 {x|=u32(src[at+k*n])<<uint(8*k)}
                prev+=(x>>1)~(0-(x&1))
                put_column(dst,i,prev)
            } else {
                v:=column_word(src,i)
                d:=v-prev
                prev=v
                x:=(d<<1)~(0-(d>>31))
                #unroll for k in 0..<4 {dst[at+k*n]=u8(x>>uint(8*k))}
            }
            at+=1
        }
    }
    copy(dst[4*n:],src[4*n:])
}
