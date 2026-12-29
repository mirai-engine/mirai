#+private
package data

import "base:intrinsics"

@(private="file") Node_Elt :: struct {
    count:u32,
    parent:u16,
    byte:u8,
    nb_bits:u8,
}

@(private="file")
huf_optimal_table_log :: proc "contextless" (max_table_log:u32,src_size:int,
    max_symbol_value:u32) -> u32 {
    max_bits_src:=highbit32(u32(src_size-1))-1
    min_bits_src:=highbit32(u32(src_size))+1
    min_bits_symbols:=highbit32(max_symbol_value)+2
    min_bits:=min_bits_src if min_bits_src<min_bits_symbols else min_bits_symbols
    table_log:=max_table_log if max_table_log!=0 else HUF_TABLELOG_DEFAULT
    if max_bits_src<table_log {table_log=max_bits_src}
    if min_bits>table_log {table_log=min_bits}
    if table_log<5 {table_log=5}
    if table_log>HUF_TABLELOG_MAX {table_log=HUF_TABLELOG_MAX}
    return table_log
}

@(private="file") huf_get_nb_bits :: #force_inline proc "contextless" (elt:u64) -> u64 {
    return elt&0xFF
}
@(private="file") huf_set_nb_bits :: #force_inline proc "contextless" (elt:^u64,nb_bits:u64) {
    elt^=nb_bits
}

@(private="file")
huf_set_value :: #force_inline proc "contextless" (elt:^u64,value:u64) {
    nb_bits:=huf_get_nb_bits(elt^)
    if nb_bits>0 {elt^|=value<<(64-nb_bits)}
}

// A nibble describes eight weights by a two-bit floor and a common width.
// Code 15 is the full four-bit range. The last symbol fills the unused tree.
@(private="file")
huf_write_weights :: proc "contextless" (dst:[]u8,ctable:^[256]u64,count,log:int) -> int {
    weights:[256]u8
    for &v,i in weights[:count] {
        length:=u8(ctable[i])
        if length!=0 {v=u8(log+1)-length}
    }
    buf:[2+16+128]u8
    at:=2+(count+15)/16
    buf[0],buf[1]=HUF_GROUPS,u8(count)
    for i:=0;i<count;i+=8 {
        lo,hi:=u8(3),u8(0)
        #unroll for j in 0..<8 {
            lo=min(lo,weights[i+j])
            hi=max(hi,weights[i+j])
        }
        span:=hi-lo
        width:=int(span>0)+int(span>1)+int(span>3)
        code:=lo+u8(width*4)
        if span>7 || code==15 {width,lo,code=4,0,15}
        buf[2+i/16]|=code<<uint((i/2)&4)
        if width==0 {continue}
        value:=u32(0)
        #unroll for j in 0..<8 {value|=u32(weights[i+j]-lo)<<uint(j*width)}
        intrinsics.unaligned_store((^u32le)(&buf[at]),u32le(value))
        at+=width
    }
    direct:=(count+1)/2+1
    if count<=253 && direct<at {
        at=direct
        buf[0]=u8(2+count)
        for i:=0;i<count;i+=2 {buf[i/2+1]=weights[i]<<4|weights[i+1]}
    }
    if at>len(dst) {return 0}
    return copy(dst,buf[:at])
}

@(private="file")
huf_set_max_height :: proc "contextless" (huff_node:[^]Node_Elt,last_non_null,
    target_nb_bits:u32) -> u32 #no_bounds_check {
    largest_bits:=u32(huff_node[last_non_null].nb_bits)
    if largest_bits<=target_nb_bits {return largest_bits}

    {
        total_cost:=i32(0)
        base_cost:=u32(1)<<(largest_bits-target_nb_bits)
        n:=int(last_non_null)

        for u32(huff_node[n].nb_bits)>target_nb_bits {
            total_cost+=i32(base_cost-(u32(1)<<(largest_bits-u32(huff_node[n].nb_bits))))
            huff_node[n].nb_bits=u8(target_nb_bits)
            n-=1
        }
        for u32(huff_node[n].nb_bits)==target_nb_bits {n-=1}

        total_cost>>=(largest_bits-target_nb_bits)

        {
            NO_SYMBOL :: u32(0xF0F0F0F0)
            rank_last:[HUF_TABLELOG_MAX+2]u32=---
            for i in 0..<len(rank_last) {rank_last[i]=NO_SYMBOL}
            {
                current_nb_bits:=target_nb_bits
                for pos:=n;pos>=0;pos-=1 {
                    if u32(huff_node[pos].nb_bits)>=current_nb_bits {continue}
                    current_nb_bits=u32(huff_node[pos].nb_bits)
                    rank_last[target_nb_bits-current_nb_bits]=u32(pos)
                }
            }

            for total_cost>0 {
                n_bits_to_decrease:=highbit32(u32(total_cost))+1
                for ;n_bits_to_decrease>1;n_bits_to_decrease-=1 {
                    high_pos:=rank_last[n_bits_to_decrease]
                    low_pos:=rank_last[n_bits_to_decrease-1]
                    if high_pos==NO_SYMBOL {continue}
                    if low_pos==NO_SYMBOL {break}
                    high_total:=huff_node[high_pos].count
                    low_total:=2*huff_node[low_pos].count
                    if high_total<=low_total {break}
                }
                for n_bits_to_decrease<=HUF_TABLELOG_MAX &&
                    rank_last[n_bits_to_decrease]==NO_SYMBOL {
                    n_bits_to_decrease+=1
                }
                total_cost-=i32(1)<<(n_bits_to_decrease-1)
                huff_node[rank_last[n_bits_to_decrease]].nb_bits+=1

                if rank_last[n_bits_to_decrease-1]==NO_SYMBOL {
                    rank_last[n_bits_to_decrease-1]=rank_last[n_bits_to_decrease]
                }
                if rank_last[n_bits_to_decrease]==0 {
                    rank_last[n_bits_to_decrease]=NO_SYMBOL
                } else {
                    rank_last[n_bits_to_decrease]-=1
                    if u32(huff_node[rank_last[n_bits_to_decrease]].nb_bits)!=
                        target_nb_bits-n_bits_to_decrease {
                        rank_last[n_bits_to_decrease]=NO_SYMBOL
                    }
                }
            }

            for total_cost<0 {
                if rank_last[1]==NO_SYMBOL {
                    for u32(huff_node[n].nb_bits)==target_nb_bits {n-=1}
                    huff_node[n+1].nb_bits-=1
                    rank_last[1]=u32(n+1)
                    total_cost+=1
                    continue
                }
                huff_node[rank_last[1]+1].nb_bits-=1
                rank_last[1]+=1
                total_cost+=1
            }
        }
    }
    return target_nb_bits
}

@(private="file") Huf_Build_CTable_Wksp_Tables :: struct {
    huff_node_tbl:[2*(HUF_SYMBOLVALUE_MAX+1)]Node_Elt,
    buckets:[256]u8,
    ends:[68]u16, // The last bucket for an 18-bit frequency is 4*15+7.
}

// Exact frequencies up to seven, then four buckets per power of two.
// The largest non-constant count fits in eighteen bits.
@(private="file")
huf_sort :: proc "contextless" (nodes:[^]Node_Elt,count:[^]u32,max_symbol_value:u32,
    work:^Huf_Build_CTable_Wksp_Tables) #no_bounds_check {
    ends:=&work.ends
    ends^={}
    for i in 0..=max_symbol_value {
        n:=count[i]
        shift:=highbit32(n|4)-2
        key:=4*shift+(n>>shift)
        work.buckets[i]=u8(key)
        ends[key]+=1
    }
    for i:=len(ends)-1;i>0;i-=1 {ends[i-1]+=ends[i]}
    for i:=int(max_symbol_value);i>=0;i-=1 {
        key:=work.buckets[i]
        ends[key]-=1
        nodes[ends[key]]={count=count[i],byte=u8(i)}
    }
    for rank in 8..<len(ends)-1 {
        first:=int(ends[rank])
        last:=int(ends[rank-1])
        for i:=first+1;i<last;i+=1 {
            x:=nodes[i]
            j:=i
            for j>first && nodes[j-1].count<x.count {
                nodes[j]=nodes[j-1]
                j-=1
            }
            nodes[j]=x
        }
    }
}

@(private="file") STARTNODE :: HUF_SYMBOLVALUE_MAX+1

@(private="file")
huf_build_tree :: proc "contextless" (huff_node0:[^]Node_Elt,max_symbol_value:u32) -> int {
    huff_node:=huff_node0[1:]
    node_nb:=STARTNODE

    non_null_rank:=int(max_symbol_value)
    for huff_node[non_null_rank].count==0 {non_null_rank-=1}
    low_s:=non_null_rank
    node_root:=node_nb+low_s-1
    low_n:=node_nb
    huff_node[node_nb].count=huff_node[low_s].count+huff_node[low_s-1].count
    huff_node[low_s].parent=u16(node_nb)
    huff_node[low_s-1].parent=u16(node_nb)
    node_nb+=1
    low_s-=2
    for n:=node_nb;n<=node_root;n+=1 {huff_node[n].count=u32(1)<<30}
    huff_node0[0].count=u32(1)<<31

    for node_nb<=node_root {
        n1,n2:int
        if huff_node[low_s].count<huff_node[low_n].count {
            n1=low_s
            low_s-=1
        } else {
            n1=low_n
            low_n+=1
        }
        if huff_node[low_s].count<huff_node[low_n].count {
            n2=low_s
            low_s-=1
        } else {
            n2=low_n
            low_n+=1
        }
        huff_node[node_nb].count=huff_node[n1].count+huff_node[n2].count
        huff_node[n1].parent=u16(node_nb)
        huff_node[n2].parent=u16(node_nb)
        node_nb+=1
    }

    huff_node[node_root].nb_bits=0
    for n:=node_root-1;n>=STARTNODE;n-=1 {
        huff_node[n].nb_bits=huff_node[huff_node[n].parent].nb_bits+1
    }
    for n:=0;n<=non_null_rank;n+=1 {
        huff_node[n].nb_bits=huff_node[huff_node[n].parent].nb_bits+1
    }
    return non_null_rank
}

@(private="file")
huf_build_ctable_from_tree :: proc "contextless" (ctable:[^]u64,huff_node:[^]Node_Elt,
    non_null_rank:int,max_symbol_value,max_nb_bits:u32) #no_bounds_check {
    ct:=ctable
    nb_per_rank:[HUF_TABLELOG_MAX+1]u16
    val_per_rank:[HUF_TABLELOG_MAX+1]u16
    alphabet_size:=int(max_symbol_value+1)
    for n:=0;n<=non_null_rank;n+=1 {nb_per_rank[huff_node[n].nb_bits]+=1}
    {
        min_v:=u16(0)
        for n:=int(max_nb_bits);n>0;n-=1 {
            val_per_rank[n]=min_v
            min_v+=nb_per_rank[n]
            min_v>>=1
        }
    }
    for n:=0;n<alphabet_size;n+=1 {huf_set_nb_bits(&ct[huff_node[n].byte],
        u64(huff_node[n].nb_bits))}
    for n:=0;n<alphabet_size;n+=1 {
        nb:=huf_get_nb_bits(ct[n])
        huf_set_value(&ct[n],u64(val_per_rank[nb]))
        val_per_rank[nb]+=1
    }
}

// Returns the depth of the table.
huf_build_ctable_wksp :: proc "contextless" (ctable:[^]u64,count:[^]u32,max_symbol_value,
    max_nb_bits_in:u32,wksp_tables:^Huf_Build_CTable_Wksp_Tables) -> (size:int,err:Huff_Error) {
    max_nb_bits:=max_nb_bits_in
    huff_node0:=([^]Node_Elt)(&wksp_tables.huff_node_tbl)
    huff_node:=huff_node0[1:]

    if max_nb_bits==0 {max_nb_bits=HUF_TABLELOG_DEFAULT}
    if max_symbol_value>HUF_SYMBOLVALUE_MAX {return 0,.Max_Symbol_Value_Too_Large}

    huf_sort(huff_node,count,max_symbol_value,wksp_tables)

    non_null_rank:=huf_build_tree(huff_node0,max_symbol_value)

    max_nb_bits=huf_set_max_height(huff_node,u32(non_null_rank),max_nb_bits)
    if max_nb_bits>HUF_TABLELOG_MAX {return 0,.Generic}

    huf_build_ctable_from_tree(ctable,huff_node,non_null_rank,max_symbol_value,max_nb_bits)
    return int(max_nb_bits),.None
}

// Pack groups of five codes backwards. Each code carries its width in the low byte
// and its codeword in the high bits. At most 5*11=55 significant bits per group
// leave the low byte outside the final shift and room for seven carry bits.
@(private="file")
huf_pack_lane :: proc "contextless" (src,dst:[]u8,table:[^]u64) -> int #no_bounds_check {
    pending:u64
    count:=uint(0)
    at:=0
    i:=len(src)
    for i>=10 && at<=len(dst)-15 {
        pair:[2]u64
        width:[2]uint
        #unroll for lane in 0..<2 {
            word,used:=u64(0),u64(0)
            #unroll for j in 1..=5 {
                code:=table[src[i-5*lane-j]]
                word=(word>>uint(code&63))|code
                used+=code
            }
            width[lane]=uint(used&63)
            pair[lane]=word>>((64-width[lane])&63)
        }
        #unroll for lane in 0..<2 {
            pending|=pair[lane]<<count
            count+=width[lane]
            intrinsics.unaligned_store((^u64le)(&dst[at]),u64le(pending))
            at+=int(count>>3)
            pending>>=count&~7
            count&=7
        }
        i-=10
    }
    for i>0 {
        i-=1
        code:=table[src[i]]
        width:=uint(code&63)
        pending|=(code>>((64-width)&63))<<count
        count+=width
        for count>=8 {
            if at>=len(dst) {return 0}
            dst[at]=u8(pending)
            pending>>=8
            count-=8
            at+=1
        }
    }
    if at>=len(dst) {return 0}
    dst[at]=u8(pending)|(1<<count)
    return at+1
}

@(private="file")
huf_pack :: proc "contextless" (src,dst:[]u8,table:[^]u64,$N:int) -> int {
    size:=(len(src)+N-1)/N
    at:=2*(N-1)
    if len(dst)<at {return 0}
    for i in 0..<N {
        lane:=src[i*size:min(len(src),(i+1)*size)]
        n:=huf_pack_lane(lane,dst[at:],table)
        if n==0 || n>65535 && i<N-1 {return 0}
        if i<N-1 {write16(raw_data(dst[2*i:]),u16(n))}
        at+=n
    }
    return at
}

@(private="file") Huf_Compress_Wksps :: struct #raw_union {
    build_ctable_wksp:Huf_Build_CTable_Wksp_Tables,
    hist_wksp:Huff_Hist,
    decode:Huf_Table,
}

Huff_Work :: struct {
    count:[HUF_SYMBOLVALUE_MAX+1]u32,
    ctable:[HUF_SYMBOLVALUE_MAX+1]u64,
    wksps:Huf_Compress_Wksps,
}

@(private)
huf_make_table :: proc "contextless" (
    table:^Huff_Work,src,dst:[]u8,max_log:u32) -> (size:int,err:Huff_Error) {
    count:=([^]u32)(&table.count)
    ctable:=([^]u64)(&table.ctable)
    max_symbol:=u32(HUF_SYMBOLVALUE_MAX)
    largest:=hist_count(&table.count,&max_symbol,src,&table.wksps.hist_wksp)
    if largest==len(src) {
        dst[0]=src[0]
        return 1,.None
    }
    if largest<=(len(src)>>7)+4 {return 0,.None}

    log:=huf_optimal_table_log(max_log,len(src),max_symbol)
    build:=&table.wksps.build_ctable_wksp
    bits:=huf_build_ctable_wksp(ctable,count,max_symbol,log,build) or_return
    head:=huf_write_weights(dst,&table.ctable,int(max_symbol),bits)
    if head==0 || head+12>=len(src) {return 0,.None}
    return head,.None
}

@(private)
huf_compress :: proc "contextless" (
    table:^Huff_Work,src,dst:[]u8,max_log:u32) -> (size:int,err:Huff_Error) {
    head:=huf_make_table(table,src,dst,max_log) or_return
    if head<=1 {return head,.None}
    n:=huf_payload(table,src,dst,head)
    return 0 if n>=len(src)-1 else n,.None
}

// A zero header length requests the table from the preceding block.
huf_payload :: proc "contextless" (table:^Huff_Work,src,dst:[]u8,header:int) -> int {
    head:=header
    if head==0 {
        if len(dst)<2 {return 0}
        dst[0],dst[1],head=0,0,2
    } else if len(src)>=HUF_EIGHT {
        if head>=len(dst) {return 0}
        copy(dst[1:head+1],dst[:head])
        dst[0]=0
        head+=1
    }
    ct:=([^]u64)(&table.ctable)
    packed:=huf_pack(src,dst[head:],ct,8) if len(src)>=HUF_EIGHT else huf_pack(src,dst[head:],ct,4)
    return 0 if packed==0 || head+packed>=len(src) else head+packed
}
