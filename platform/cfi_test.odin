package platform

import "core:testing"

// A table of one procedure as compilers write it, push rbp; mov rbp, rsp:
// .eh_frame_hdr with its search table, then the CIE and the FDE.
// CIE: version 1, "zR", code 1, data -8, return 16, R pcrel sdata4; CFA rsp+8, return at CFA-8.
CFI_TEST_CIE :: [?]u8{1,'z','R',0,1,0x78,16,1,0x1B,0x0C,7,8,0x90,1,0,0}
// FDE: no augmentation data; after 1 byte CFA rsp+16 and rbp at CFA-16; after 3 more CFA rbp+16.
CFI_TEST_FDE :: [?]u8{0,0x41,0x0E,16,0x86,2,0x43,0x0D,6,0}

// cie: the CIE after its id; fde: the FDE after its address range.
@(private="file")
cfi_test_image :: proc(buffer:^[256]u8,address:uintptr,begin:uintptr,cie_body:[]u8=nil,fde_body:[]u8=nil) -> (hdr,image:Cfi_Bytes) {
    cie_default,fde_default:=CFI_TEST_CIE,CFI_TEST_FDE
    cie_body:=cie_body if cie_body!=nil else cie_default[:]
    fde_body:=fde_body if fde_body!=nil else fde_default[:]
    n:=0
    put :: proc(buffer:^[256]u8,n:^int,bytes:..u8) {for b in bytes {buffer[n^]=b;n^+=1}}
    put32 :: proc(buffer:^[256]u8,n:^int,v:i32) {
        u:=u32(v)
        put(buffer,n,u8(u),u8(u>>8),u8(u>>16),u8(u>>24))
    }
    // .eh_frame_hdr: version, eh_frame_ptr pcrel sdata4, count udata4, table datarel sdata4.
    put(buffer,&n,1,0x1B,0x03,0x3B)
    eh_frame_ptr_at:=n
    put32(buffer,&n,0)
    put32(buffer,&n,1)
    table_at:=n
    put32(buffer,&n,0)
    put32(buffer,&n,0)
    hdr_end:=n
    cie:=n
    put32(buffer,&n,0) // length, below
    put32(buffer,&n,0) // CIE id
    put(buffer,&n,..cie_body)
    cie_length:=n-cie-4
    buffer[cie]=u8(cie_length)
    // FDE: begin..begin+16.
    fde:=n
    put32(buffer,&n,0)
    put32(buffer,&n,i32(n-cie))
    pc_at:=n
    put32(buffer,&n,i32(i64(begin)-i64(address+uintptr(pc_at))))
    put32(buffer,&n,16)
    put(buffer,&n,..fde_body)
    fde_length:=n-fde-4
    buffer[fde]=u8(fde_length)
    // The pointers of the header, now that the CIE and the FDE are placed.
    at:=eh_frame_ptr_at
    put32(buffer,&at,i32(cie-eh_frame_ptr_at))
    at=table_at
    put32(buffer,&at,i32(i64(begin)-i64(address)))
    put32(buffer,&at,i32(fde))
    return {buffer[:hdr_end],address},{buffer[:n],address}
}

@(test)
the_frame_of_a_procedure_follows_its_prologue :: proc(t:^testing.T) {
    buffer:[256]u8
    begin:=uintptr(0x20000)
    hdr,image:=cfi_test_image(&buffer,0x10000,begin)
    frame,ok:=cfi_find(hdr,image,begin)
    testing.expect(t,ok,"the entry of the procedure")
    testing.expect(t,frame.begin==begin && frame.end==begin+16)
    testing.expect(t,frame.cfa_known && frame.cfa_register==CFI_RSP && frame.cfa_offset==8)
    testing.expect(t,frame.returned.kind==.Offset && frame.returned.offset==-8)
    testing.expect(t,frame.rbp.kind==.Same,"rbp not saved yet")

    frame,ok=cfi_find(hdr,image,begin+2)
    testing.expect(t,ok && frame.cfa_register==CFI_RSP && frame.cfa_offset==16,"after push rbp")
    testing.expect(t,frame.rbp.kind==.Offset && frame.rbp.offset==-16)

    frame,ok=cfi_find(hdr,image,begin+10)
    testing.expect(t,ok && frame.cfa_register==CFI_RBP && frame.cfa_offset==16,"after mov rbp, rsp")
    testing.expect(t,frame.rbp.kind==.Offset && frame.rbp.offset==-16)

    _,ok=cfi_find(hdr,image,begin+16)
    testing.expect(t,!ok,"past its end")
    _,ok=cfi_find(hdr,image,begin-1)
    testing.expect(t,!ok,"before its start")
}

// A table cut short reads nothing past its bytes: it finds nothing, or what
// the whole table says when what it needs is before the cut.
@(test)
a_table_cut_short_finds_nothing_else :: proc(t:^testing.T) {
    buffer:[256]u8
    begin:=uintptr(0x20000)
    hdr,image:=cfi_test_image(&buffer,0x10000,begin)
    whole,_:=cfi_find(hdr,image,begin+2)
    found:=0
    for cut in 0..<len(image.data) {
        short:=Cfi_Bytes{image.data[:cut],image.address}
        short_hdr:=Cfi_Bytes{hdr.data[:min(cut,len(hdr.data))],hdr.address}
        frame,ok:=cfi_find(short_hdr,short,begin+2)
        if ok {found+=1}
        testing.expectf(t,!ok || frame==whole,"cut at %d",cut)
    }
    testing.expect(t,found<4,"only a cut in the padding after the rules needed")
}

// gcc's early return: remember the state, pop rbp and ret, restore the state
// for the code after the ret, the CFA rule with it.
@(test)
the_state_after_an_early_return_is_the_one_remembered :: proc(t:^testing.T) {
    buffer:[256]u8
    begin:=uintptr(0x20000)
    // +1: CFA rsp+16, rbp at CFA-16. +5: remember; pop rbp: CFA rsp+8, rbp restored. +6: restore.
    fde:=[?]u8{0,0x41,0x0E,16,0x86,2,0x44,0x0A,0x0E,8,0xC6,0x41,0x0B,0,0}
    hdr,image:=cfi_test_image(&buffer,0x10000,begin,nil,fde[:])
    frame,ok:=cfi_find(hdr,image,begin+5)
    testing.expect(t,ok && frame.cfa_register==CFI_RSP && frame.cfa_offset==8,"between pop rbp and ret")
    testing.expect(t,frame.rbp.kind==.Same)
    frame,ok=cfi_find(hdr,image,begin+7)
    testing.expect(t,ok && frame.cfa_register==CFI_RSP && frame.cfa_offset==16,"after the ret")
    testing.expect(t,frame.rbp.kind==.Offset && frame.rbp.offset==-16)
}

// C++ and -fexceptions code: a personality, usually indirect, and an LSDA.
@(test)
a_procedure_with_a_personality_has_its_frame :: proc(t:^testing.T) {
    buffer:[256]u8
    begin:=uintptr(0x20000)
    // "zPLR": augmentation data 7 bytes: P indirect pcrel sdata4 + 4 bytes, L and R pcrel sdata4.
    cie:=[?]u8{1,'z','P','L','R',0,1,0x78,16,7,0x9B,0,0,0,0,0x1B,0x1B,0x0C,7,8,0x90,1,0,0}
    // Augmentation data 4 bytes: the LSDA pointer; then CFA rsp+16 after 1 byte.
    fde:=[?]u8{4,0,0,0,0,0x41,0x0E,16,0,0}
    hdr,image:=cfi_test_image(&buffer,0x10000,begin,cie[:],fde[:])
    frame,ok:=cfi_find(hdr,image,begin+2)
    testing.expect(t,ok,"the CIE with a personality is read")
    testing.expect(t,frame.cfa_register==CFI_RSP && frame.cfa_offset==16)
    testing.expect(t,frame.returned.kind==.Offset && frame.returned.offset==-8)
    testing.expect(t,!frame.signal)
}

@(test)
a_signal_trampoline_says_so :: proc(t:^testing.T) {
    buffer:[256]u8
    begin:=uintptr(0x20000)
    cie:=[?]u8{1,'z','R','S',0,1,0x78,16,1,0x1B,0x0C,7,8,0x90,1,0}
    hdr,image:=cfi_test_image(&buffer,0x10000,begin,cie[:])
    frame,ok:=cfi_find(hdr,image,begin)
    testing.expect(t,ok && frame.signal)
}
