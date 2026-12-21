#+private
package platform

// Call frame information of ELF modules, as .eh_frame and .eh_frame_hdr hold
// it: for an address of code, the procedure it is in and where its caller's
// frame is. What an unwinder of x86-64 needs and no more: the canonical frame
// address (CFA) as a register plus an offset, and where the return address and
// rbp were saved. Every byte is read through bounds: a table that lies ends the
// lookup, never reads past it.

CFI_RBP :: 6
CFI_RSP :: 7
CFI_RETURN :: 16 // the return address of x86-64
CFI_STATES :: 8  // DW_CFA_remember_state nested this deep

// How a register of the caller is found from the CFA.
Cfi_Rule_Kind :: enum u8 {Same,Undefined,Offset,Unknown}
Cfi_Rule :: struct {
    kind:Cfi_Rule_Kind,
    offset:i64, // Offset: saved at CFA+offset
}

// Where the caller's frame is at an address: CFA = register + offset.
Cfi_Frame :: struct {
    begin,end:uintptr, // of the procedure, as its FDE gives them
    cfa_register:u64,  // CFI_RSP or CFI_RBP; another one cannot be unwound
    cfa_offset:i64,
    cfa_known:bool,    // false: an expression, which this does not evaluate
    rbp:Cfi_Rule,
    returned:Cfi_Rule,
    signal:bool,       // a signal trampoline ('S'): its caller's state is in a signal frame
}

// The bytes of a table at the address they are mapped at: what reads it
// reads memory only inside them.
Cfi_Bytes :: struct {
    data:[]u8,
    address:uintptr, // of data[0]
}

@(private="file")
Cfi_Reader :: struct {
    bytes:Cfi_Bytes,
    at:int,
    ok:bool,
}

@(private="file")
cfi_u8 :: proc(r:^Cfi_Reader) -> u8 {
    if r.at<0 || r.at>=len(r.bytes.data) {r.ok=false;return 0}
    v:=r.bytes.data[r.at]
    r.at+=1
    return v
}

@(private="file")
cfi_fixed :: proc(r:^Cfi_Reader,size:int) -> u64 {
    if r.at<0 || r.at+size>len(r.bytes.data) {r.ok=false;return 0}
    v:u64
    for i in 0..<size {v|=u64(r.bytes.data[r.at+i])<<(8*u64(i))}
    r.at+=size
    return v
}

// Skips size bytes; a size past the table ends the reading.
@(private="file")
cfi_skip :: proc(r:^Cfi_Reader,size:u64) {
    if size>u64(len(r.bytes.data)-r.at) {r.ok=false;return}
    r.at+=int(size)
}

@(private="file")
cfi_uleb :: proc(r:^Cfi_Reader) -> u64 {
    v:u64
    shift:u64
    for {
        b:=cfi_u8(r)
        if !r.ok {return 0}
        if shift<64 {v|=u64(b&0x7F)<<shift}
        shift+=7
        if b&0x80==0 {return v}
    }
}

@(private="file")
cfi_sleb :: proc(r:^Cfi_Reader) -> i64 {
    v:i64
    shift:u64
    b:u8
    for {
        b=cfi_u8(r)
        if !r.ok {return 0}
        if shift<64 {v|=i64(b&0x7F)<<shift}
        shift+=7
        if b&0x80==0 {break}
    }
    if shift<64 && b&0x40!=0 {v|=-(i64(1)<<shift)}
    return v
}

DW_EH_PE_OMIT :: 0xFF

// A pointer encoded as DW_EH_PE says: its format in the low bits, what it is
// relative to in the high ones. data: the start of .eh_frame_hdr, for datarel.
@(private="file")
cfi_pointer :: proc(r:^Cfi_Reader,encoding:u8,data:uintptr) -> uintptr {
    if encoding==DW_EH_PE_OMIT {return 0}
    field:=r.bytes.address+uintptr(r.at)
    v:i64
    switch encoding&0x0F {
    case 0x00: v=i64(cfi_fixed(r,8))
    case 0x01: v=i64(cfi_uleb(r))
    case 0x02: v=i64(cfi_fixed(r,2))
    case 0x03: v=i64(cfi_fixed(r,4))
    case 0x04: v=i64(cfi_fixed(r,8))
    case 0x09: v=cfi_sleb(r)
    case 0x0A: v=i64(i16(cfi_fixed(r,2)))
    case 0x0B: v=i64(i32(cfi_fixed(r,4)))
    case 0x0C: v=i64(cfi_fixed(r,8))
    case: r.ok=false;return 0
    }
    switch encoding&0x70 {
    case 0x00:
    case 0x10: v+=i64(field)    // pcrel
    case 0x30: v+=i64(data)     // datarel
    case: r.ok=false;return 0
    }
    if encoding&0x80!=0 {r.ok=false;return 0} // indirect: not in the tables of code
    return uintptr(v)
}

// The FDE whose code holds pc, from the search table of .eh_frame_hdr; frame
// filled for pc. hdr and frames: the bytes of .eh_frame_hdr and of the memory
// its pointers lead into (the module's mapped image).
cfi_find :: proc(hdr:Cfi_Bytes,image:Cfi_Bytes,pc:uintptr) -> (frame:Cfi_Frame,ok:bool) {
    r:=Cfi_Reader{bytes=hdr,ok=true}
    if cfi_u8(&r)!=1 {return}
    frame_encoding:=cfi_u8(&r)
    count_encoding:=cfi_u8(&r)
    table_encoding:=cfi_u8(&r)
    if !r.ok || table_encoding!=0x3B {return} // datarel sdata4, what every linker writes
    _=cfi_pointer(&r,frame_encoding,hdr.address)
    count:=int(cfi_pointer(&r,count_encoding,hdr.address))
    if !r.ok || count<=0 || r.at>len(hdr.data) || count>(len(hdr.data)-r.at)/8 {return} // no overflow of count*8
    table:=r.at
    entry :: proc(hdr:Cfi_Bytes,table,i:int) -> (start,fde:uintptr) {
        at:=table+i*8
        a:=i32(u32(hdr.data[at])|u32(hdr.data[at+1])<<8|u32(hdr.data[at+2])<<16|u32(hdr.data[at+3])<<24)
        b:=i32(u32(hdr.data[at+4])|u32(hdr.data[at+5])<<8|u32(hdr.data[at+6])<<16|u32(hdr.data[at+7])<<24)
        return uintptr(i64(hdr.address)+i64(a)),uintptr(i64(hdr.address)+i64(b))
    }
    // The last entry that starts at or before pc.
    lo,hi:=0,count
    for lo<hi {
        mid:=(lo+hi)/2
        start,_:=entry(hdr,table,mid)
        if start<=pc {lo=mid+1} else {hi=mid}
    }
    if lo==0 {return}
    _,fde:=entry(hdr,table,lo-1)
    return cfi_frame(image,fde,pc)
}

// Runs the CIE and the FDE at fde up to pc.
cfi_frame :: proc(image:Cfi_Bytes,fde:uintptr,pc:uintptr) -> (frame:Cfi_Frame,ok:bool) {
    if fde<image.address || fde>=image.address+uintptr(len(image.data)) {return}
    r:=Cfi_Reader{bytes=image,at=int(fde-image.address),ok=true}
    length:=cfi_fixed(&r,4)
    if length==0 || length==0xFFFFFFFF {return}
    fde_end:=r.at+int(length)
    pointer_at:=r.at
    cie_pointer:=cfi_fixed(&r,4)
    if !r.ok || cie_pointer==0 || u64(pointer_at)<cie_pointer {return}
    // The CIE.
    c:=Cfi_Reader{bytes=image,at=pointer_at-int(cie_pointer),ok=true}
    cie_length:=cfi_fixed(&c,4)
    if cie_length==0 || cie_length==0xFFFFFFFF {return}
    cie_end:=c.at+int(cie_length)
    if cfi_fixed(&c,4)!=0 {return}
    version:=cfi_u8(&c)
    augmentation_at:=c.at
    for c.ok && cfi_u8(&c)!=0 {}
    augmentation:=string(image.data[augmentation_at:c.at-1]) if c.ok else ""
    if len(augmentation)>0 && augmentation[0]!='z' {return}
    code_align:=cfi_uleb(&c)
    data_align:=cfi_sleb(&c)
    return_register:=u64(cfi_u8(&c)) if version==1 else cfi_uleb(&c)
    pointer_encoding:=u8(0)
    if len(augmentation)>0 {
        _=cfi_uleb(&c)
        for letter in augmentation[1:] {
            switch letter {
            case 'R': pointer_encoding=cfi_u8(&c)
            case 'L': _=cfi_u8(&c)
            case 'P':
                // Usually indirect (0x9B): only skipped here, never followed.
                personality:=cfi_u8(&c)
                _=cfi_pointer(&c,personality&0x7F,0)
            case 'S': frame.signal=true
            case 'B':
            case: return
            }
        }
    }
    if !c.ok || return_register!=CFI_RETURN {return}
    // The FDE: where its code is.
    frame.begin=cfi_pointer(&r,pointer_encoding,0)
    frame.end=frame.begin+cfi_pointer(&r,pointer_encoding&0x0F,0)
    if len(augmentation)>0 {cfi_skip(&r,cfi_uleb(&r))}
    if !r.ok || pc<frame.begin || pc>=frame.end {return}
    // The CIE's rules, then the FDE's to pc.
    state:Cfi_State
    initial:Cfi_State
    if !cfi_run(&c,cie_end,&state,nil,max(uintptr),0,code_align,data_align,pointer_encoding) {return}
    initial=state
    if !cfi_run(&r,fde_end,&state,&initial,pc,frame.begin,code_align,data_align,pointer_encoding) {return}
    frame.cfa_register,frame.cfa_offset,frame.cfa_known=state.cfa_register,state.cfa_offset,state.cfa_known
    frame.rbp,frame.returned=state.rbp,state.returned
    return frame,true
}

@(private="file")
Cfi_State :: struct {
    cfa_register:u64,
    cfa_offset:i64,
    cfa_known:bool,
    rbp,returned:Cfi_Rule,
}

@(private="file")
cfi_rule_set :: proc(s:^Cfi_State,register:u64,rule:Cfi_Rule) {
    switch register {
    case CFI_RBP:    s.rbp=rule
    case CFI_RETURN: s.returned=rule
    }
}

@(private="file")
cfi_rule_initial :: proc(initial:^Cfi_State,register:u64) -> Cfi_Rule {
    if initial==nil {return {}}
    switch register {
    case CFI_RBP:    return initial.rbp
    case CFI_RETURN: return initial.returned
    }
    return {}
}

// Runs the instructions of r up to end, while the location stays at or before pc.
@(private="file")
cfi_run :: proc(r:^Cfi_Reader,end:int,s:^Cfi_State,initial:^Cfi_State,pc,start:uintptr,code_align:u64,data_align:i64,encoding:u8) -> bool {
    location:=start
    saved:[CFI_STATES]Cfi_State
    depth:=0
    for r.ok && r.at<end {
        op:=cfi_u8(r)
        advance:u64
        switch op>>6 {
        case 1:
            advance=u64(op&0x3F)*code_align
        case 2:
            cfi_rule_set(s,u64(op&0x3F),{.Offset,i64(cfi_uleb(r))*data_align})
            continue
        case 3:
            cfi_rule_set(s,u64(op&0x3F),cfi_rule_initial(initial,u64(op&0x3F)))
            continue
        }
        if op>>6==0 {
            switch op {
            case 0x00: // nop
            case 0x01:
                location=cfi_pointer(r,encoding,0)
                if location>pc {return r.ok}
            case 0x02: advance=cfi_fixed(r,1)*code_align
            case 0x03: advance=cfi_fixed(r,2)*code_align
            case 0x04: advance=cfi_fixed(r,4)*code_align
            case 0x05:
                register:=cfi_uleb(r)
                cfi_rule_set(s,register,{.Offset,i64(cfi_uleb(r))*data_align})
            case 0x06:
                register:=cfi_uleb(r)
                cfi_rule_set(s,register,cfi_rule_initial(initial,register))
            case 0x07: cfi_rule_set(s,cfi_uleb(r),{kind=.Undefined})
            case 0x08: cfi_rule_set(s,cfi_uleb(r),{kind=.Same})
            case 0x09:
                register:=cfi_uleb(r)
                _=cfi_uleb(r)
                cfi_rule_set(s,register,{kind=.Unknown})
            case 0x0A:
                if depth==CFI_STATES {return false}
                saved[depth]=s^
                depth+=1
            case 0x0B:
                if depth==0 {return false}
                depth-=1
                // The whole row, the CFA rule with it, as libgcc and libunwind
                // restore it: gcc remembers the state before an early return's
                // epilogue moves the CFA and restores it after the ret.
                s^=saved[depth]
            case 0x0C:
                s.cfa_register=cfi_uleb(r)
                s.cfa_offset=i64(cfi_uleb(r))
                s.cfa_known=true
            case 0x0D: s.cfa_register=cfi_uleb(r)
            case 0x0E: s.cfa_offset=i64(cfi_uleb(r))
            case 0x0F:
                cfi_skip(r,cfi_uleb(r))
                s.cfa_known=false
            case 0x10,0x16:
                register:=cfi_uleb(r)
                cfi_skip(r,cfi_uleb(r))
                cfi_rule_set(s,register,{kind=.Unknown})
            case 0x11:
                register:=cfi_uleb(r)
                cfi_rule_set(s,register,{.Offset,cfi_sleb(r)*data_align})
            case 0x12:
                s.cfa_register=cfi_uleb(r)
                s.cfa_offset=cfi_sleb(r)*data_align
                s.cfa_known=true
            case 0x13: s.cfa_offset=cfi_sleb(r)*data_align
            case 0x14:
                register:=cfi_uleb(r)
                _=cfi_uleb(r)
                cfi_rule_set(s,register,{kind=.Unknown})
            case 0x15:
                register:=cfi_uleb(r)
                _=cfi_sleb(r)
                cfi_rule_set(s,register,{kind=.Unknown})
            case 0x2E: _=cfi_uleb(r) // GNU_args_size
            case 0x2F:
                register:=cfi_uleb(r)
                cfi_rule_set(s,register,{.Offset,-i64(cfi_uleb(r))*data_align})
            case: return false
            }
        }
        if advance>0 {
            location+=uintptr(advance)
            if location>pc {return r.ok}
        }
    }
    return r.ok
}
