package platform

import "base:intrinsics"
import "core:slice"

// What the readers of ELF64 files share: little-endian fields read inside the
// file (0 past its end), and ranges checked without overflow, so a damaged or
// hostile file gives nothing rather than a read out of it.

@(private)
elf_u16 :: proc(b:[]u8,at:int) -> int {return at>=0 && at+2<=len(b)?int(b[at])|int(b[at+1])<<8:0}
@(private)
elf_u32 :: proc(b:[]u8,at:int) -> int {return at>=0 && at+4<=len(b)?int(intrinsics.unaligned_load((^u32)(&b[at]))):0}
// A u64 field; past max(int) it is -1, which every range check refuses.
@(private)
elf_u64 :: proc(b:[]u8,at:int) -> int {
    if at<0 || at+8>len(b) {return 0}
    v:=intrinsics.unaligned_load((^u64)(&b[at]))
    return int(v) if v<=u64(max(int)) else -1
}

// The bytes [offset, offset+size) of file; ok false when they are not all in it.
@(private)
elf_range :: proc(file:[]u8,offset,size:int) -> (bytes:[]u8,ok:bool) {
    if offset<0 || size<0 || offset>len(file) || size>len(file)-offset {return}
    return file[offset:offset+size],true
}

// The table of section headers of an ELF64 file: where it is, the size of a
// header and how many. ok false when the file is not one or the table is not in it.
@(private)
elf_section_table :: proc(file:[]u8) -> (at,entry,count:int,ok:bool) {
    if len(file)<64 || string(file[:4])!="\x7fELF" || file[4]!=2 {return}
    at,entry,count=elf_u64(file,0x28),elf_u16(file,0x3A),elf_u16(file,0x3C)
    if entry<64 || at<=0 {return}
    if _,inside:=elf_range(file,at,entry*count);!inside {return}
    return at,entry,count,true
}

// The bytes of the section of an ELF64 file named name; nil when it has none,
// when it is compressed, or when its bytes are not in the file.
elf_section :: proc(file:[]u8,name:string) -> []u8 {
    table,entry,count,ok:=elf_section_table(file)
    if !ok {return nil}
    names_index:=elf_u16(file,0x3E)
    if names_index>=count {return nil}
    names,found:=elf_range(file,elf_u64(file,table+names_index*entry+0x18),elf_u64(file,table+names_index*entry+0x20))
    if !found {return nil}
    for i in 0..<count {
        header:=table+i*entry
        s,named:=dwarf_string_at(names,u64(elf_u32(file,header)))
        if !named || s!=name {continue}
        if elf_u64(file,header+0x08)&0x800!=0 || elf_u32(file,header+4)==8 {return nil} // SHF_COMPRESSED, SHT_NOBITS
        bytes,inside:=elf_range(file,elf_u64(file,header+0x18),elf_u64(file,header+0x20))
        return bytes if inside else nil
    }
    return nil
}

// A procedure of an ELF file: where it is loaded and its name.
Elf_Symbol :: struct {
    address,size:uintptr,
    name:string,
}

// The procedures of an ELF64 file, at base.
elf_symbols :: proc(file:[]u8,base:uintptr,allocator:=context.allocator) -> []Elf_Symbol {
    sections,entry,count,valid:=elf_section_table(file)
    if !valid {return nil}
    // .symtab when there is one, else .dynsym.
    chosen:=-1
    for i in 0..<count {
        kind:=elf_u32(file,sections+i*entry+4)
        if kind==2 {chosen=i;break}
        if kind==11 && chosen<0 {chosen=i}
    }
    if chosen<0 {return nil}
    header:=sections+chosen*entry
    link,stride:=elf_u32(file,header+0x28),elf_u64(file,header+0x38)
    table,in_file:=elf_range(file,elf_u64(file,header+0x18),elf_u64(file,header+0x20))
    if link>=count || stride<24 || !in_file {return nil}
    strings_header:=sections+link*entry
    names_bytes,named:=elf_range(file,elf_u64(file,strings_header+0x18),elf_u64(file,strings_header+0x20))
    if !named {return nil}
    // The entries of the table, each read inside it, and the names inside theirs.
    count_symbols:=len(table)/stride
    list,error:=make([dynamic]Elf_Symbol,0,count_symbols,allocator)
    if error!=nil {return nil}
    for i in 0..<count_symbols {
        at:=i*stride
        info:=table[at+4]
        value,length:=elf_u64(table,at+8),elf_u64(table,at+16)
        name:=elf_u32(table,at)
        if info&0xF!=2 || value<=0 || length<0 || name>=len(names_bytes) {continue} // STT_FUNC
        end:=name
        for end<len(names_bytes) && names_bytes[end]!=0 {end+=1}
        append(&list,Elf_Symbol{base+uintptr(value),uintptr(length),string(names_bytes[name:end])})
    }
    slice.sort_by(list[:],proc(a,b:Elf_Symbol) -> bool {return a.address<b.address})
    return list[:]
}
