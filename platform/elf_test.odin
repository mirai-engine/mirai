package platform

import "core:math/rand"
import "core:testing"

@(private="file")
put_u16 :: proc(b:[]u8,at:int,v:int) {b[at],b[at+1]=u8(v),u8(v>>8)}
@(private="file")
put_u32 :: proc(b:[]u8,at:int,v:int) {for i in 0..<4 {b[at+i]=u8(v>>(8*uint(i)))}}
@(private="file")
put_u64 :: proc(b:[]u8,at:int,v:u64) {for i in 0..<8 {b[at+i]=u8(v>>(8*uint(i)))}}

// A small ELF64 file: sections .shstrtab, .text (bytes "code"), .symtab with
// one function and .strtab, laid out by hand.
@(private="file")
elf_test_file :: proc() -> []u8 {
    file:=make([]u8,1024,context.temp_allocator)
    copy(file,"\x7fELF\x02\x01\x01")
    names:="\x00.shstrtab\x00.text\x00.symtab\x00.strtab\x00" // offsets 1, 11, 17, 25
    symbol_names:="\x00spin\x00"
    copy(file[256:],names)
    copy(file[320:],"code")
    copy(file[384:],symbol_names)
    // .symtab: the null symbol, then spin: STT_FUNC at 0x1000, 16 bytes.
    put_u32(file,448+24,1)
    file[448+24+4]=0x12
    put_u64(file,448+24+8,0x1000)
    put_u64(file,448+24+16,16)
    sections:=512
    put_u64(file,0x28,u64(sections))
    put_u16(file,0x3A,64)
    put_u16(file,0x3C,5)
    put_u16(file,0x3E,1)
    section :: proc(file:[]u8,at,name,kind,offset,size,link,stride:int) {
        put_u32(file,at,name)
        put_u32(file,at+4,kind)
        put_u64(file,at+0x18,u64(offset))
        put_u64(file,at+0x20,u64(size))
        put_u32(file,at+0x28,link)
        put_u64(file,at+0x38,u64(stride))
    }
    section(file,sections+64,1,3,256,len(names),0,0)
    section(file,sections+128,11,1,320,4,0,0)
    section(file,sections+192,17,2,448,48,4,24)
    section(file,sections+256,25,3,384,len(symbol_names),0,0)
    return file
}

// The sections and the procedures of an ELF file; damaged or hostile fields
// (offsets past the file, sizes that overflow, negative u64) give nothing,
// never a read out of the file.
@(test)
an_elf_file_is_read_inside_its_bytes :: proc(t:^testing.T) {
    file:=elf_test_file()
    testing.expect_value(t,string(elf_section(file,".text")),"code")
    testing.expect(t,elf_section(file,".debug_line")==nil)
    symbols:=elf_symbols(file,0x400000,context.temp_allocator)
    if testing.expect_value(t,len(symbols),1) {
        testing.expect(t,symbols[0].name=="spin" && symbols[0].address==0x401000 && symbols[0].size==16)
    }
    hostile:=[]u64{0,1,0x7FFFFFFFFFFFFFFF,0x8000000000000000,0xFFFFFFFFFFFFFFFF,1023,1024,1025}
    // Every u64 field of the header and of each section header, set to each value.
    fields:=make([dynamic]int,context.temp_allocator)
    append(&fields,0x28)
    for i in 0..<5 {for f in ([]int{0x18,0x20,0x38}) {append(&fields,512+i*64+f)}}
    for at in fields {
        for value in hostile {
            bad:=make([]u8,len(file),context.temp_allocator)
            copy(bad,file)
            put_u64(bad,at,value)
            _=elf_section(bad,".text")
            _=elf_symbols(bad,0,context.temp_allocator)
        }
    }
    // And every byte of it, in turn, to random values.
    state:=rand.create(7)
    random:=rand.default_random_generator(&state)
    for _ in 0..<4000 {
        bad:=make([]u8,len(file),context.temp_allocator)
        copy(bad,file)
        for _ in 0..<4 {bad[rand.int_max(len(bad),random)]=u8(rand.uint32(random))}
        _=elf_section(bad,".symtab")
        _=elf_symbols(bad,0,context.temp_allocator)
    }
}

// A DWARF 5 table of entries with no format, or with more entries than bytes,
// is no table: read at once, not 2^64 times.
@(test)
a_line_table_of_entries_without_format_ends :: proc(t:^testing.T) {
    unit:[dynamic]u8
    defer delete(unit)
    header:=[]u8{
        1,1,1,0xFB,14,13, 0,1,1,1,1,0,0,0,1,0,0,1, // the fields before the tables
        0,                                          // directories: no format
        0xFF,0xFF,0xFF,0xFF,0x0F,                   // and 2^32-1 of them
    }
    append(&unit,u8(2+2+4+len(header)),0,0,0, 5,0, 8,0)
    append(&unit,u8(len(header)),0,0,0)
    append(&unit,..header)
    lines,ok:=dwarf_lines_read({line=unit[:]})
    defer dwarf_lines_destroy(&lines)
    testing.expect(t,ok && len(lines.rows)==0 && len(lines.files)==0)
}

// A chain of DW_FORM_indirect in .debug_info reads one level, not one per byte.
@(test)
an_indirect_form_of_an_indirect_form_is_refused :: proc(t:^testing.T) {
    abbrev:=[]u8{1,0x11,0, 0x1B,0x16, 0,0, 0}
    info:=make([dynamic]u8,context.temp_allocator)
    chain:=100000
    append(&info,0,0,0,0, 4,0, 0,0,0,0, 8, 1)
    for _ in 0..<chain {append(&info,0x16)}
    length:=len(info)-4
    info[0],info[1],info[2],info[3]=u8(length),u8(length>>8),u8(length>>16),u8(length>>24)
    lines,ok:=dwarf_lines_read({info=info[:],abbrev=abbrev})
    defer dwarf_lines_destroy(&lines)
    testing.expect(t,ok && len(lines.rows)==0)
}

// .eh_frame_hdr whose count times 8 overflows: no entry, no read past it.
@(test)
a_frame_table_too_long_for_its_bytes_finds_nothing :: proc(t:^testing.T) {
    for count in ([]u64{0x2000000000000001,0x7FFFFFFFFFFFFFFF,1<<61}) {
        hdr:=make([]u8,32,context.temp_allocator)
        hdr[0],hdr[1],hdr[2],hdr[3]=1,0xFF,0x04,0x3B // version; no frame pointer; count udata8; table datarel sdata4
        put_u64(hdr,4,count)
        _,found:=cfi_find({data=hdr,address=0x1000},{},0x1010)
        testing.expect(t,!found)
    }
}
