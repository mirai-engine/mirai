package platform

import "base:runtime"
import "core:mem"
import vmem "core:mem/virtual"
import "core:slice"
import "mirai:std/base"

// The line programs of .debug_line (DWARF 2 to 5): from an address of the code
// to its file and line, what the samples of a Linux module are named with when
// it has its debug information. Odin, gcc and clang write it with -g; the
// sections the linker compressed (SHF_COMPRESSED) are not read.

// A row of a line program: from its address on, the code is of file and line,
// until the next row. file DWARF_LINE_END: no code from here (the end of a sequence).
Dwarf_Line_Row :: struct {
    address:u64,
    line:u32,
    file:u32, // in Dwarf_Lines.files
}
DWARF_LINE_END :: max(u32)

Dwarf_Lines :: struct {
    rows:[]Dwarf_Line_Row, // by address; an end before a start at the same address
    files:[]string,        // with their folder
    arena:vmem.Arena,      // the paths and the list of files; the rows are on the heap
}

dwarf_lines_destroy :: proc(lines:^Dwarf_Lines) {
    delete(lines.rows,runtime.heap_allocator())
    vmem.arena_destroy(&lines.arena)
    lines^={}
}

// The file and line of address, the address in the file as the module was
// linked (its load base taken away). ok false: no line program covers it.
dwarf_line_of :: proc(lines:^Dwarf_Lines,address:u64) -> (file:string,line:int,ok:bool) {
    i,_:=slice.binary_search_by(lines.rows,address,proc(r:Dwarf_Line_Row,at:u64) -> slice.Ordering {
        return .Less if r.address<=at else .Greater
    })
    if i==0 {return}
    row:=lines.rows[i-1]
    if row.file==DWARF_LINE_END || row.line==0 || int(row.file)>=len(lines.files) {return}
    return lines.files[row.file],int(row.line),true
}

// The sections of an ELF file the lines are read from: .debug_line, and those
// its names are in. info and abbrev (.debug_info, .debug_abbrev) give the
// folder of each compilation, which the line programs before DWARF 5 leave out.
Dwarf_Sections :: struct {
    line,line_str,str,info,abbrev:[]u8,
}

// Reads every line program of .debug_line. A unit it cannot read ends the
// reading; the units before it stay.
dwarf_lines_read :: proc(sections:Dwarf_Sections) -> (lines:Dwarf_Lines,ok:bool) {
    section,line_str,str:=sections.line,sections.line_str,sections.str
    if vmem.arena_init_growing(&lines.arena)!=nil {return}
    allocator:=vmem.arena_allocator(&lines.arena)
    folders:=dwarf_compile_folders(sections)
    // Growing on the heap leaves no copies behind, as it would in the arena.
    rows,rows_error:=make([dynamic]Dwarf_Line_Row,0,len(section)/16,runtime.heap_allocator())
    if rows_error!=nil {vmem.arena_destroy(&lines.arena);return {},false}
    files:=make([dynamic]string,allocator)
    for at:=0;at<len(section); {
        next,read:=dwarf_line_unit(section,at,line_str,str,folders[u64(at)] or_else "",&rows,&files,allocator)
        if !read || next<=at {break}
        at=next
    }
    // A start at the address of an end wins: the end sorts first.
    slice.stable_sort_by(rows[:],proc(a,b:Dwarf_Line_Row) -> bool {
        if a.address!=b.address {return a.address<b.address}
        return a.file==DWARF_LINE_END && b.file!=DWARF_LINE_END
    })
    lines.rows,lines.files=rows[:],files[:]
    return lines,true
}

@(private="file")
Dwarf_Reader :: struct {
    b:[]u8,
    at,end:int,
    bad:bool,
}

@(private="file")
dwarf_u8 :: proc(r:^Dwarf_Reader) -> u64 {
    if r.at<0 || r.at>=r.end {r.bad=true;return 0}
    r.at+=1
    return u64(r.b[r.at-1])
}

@(private="file")
dwarf_fixed :: proc(r:^Dwarf_Reader,size:int) -> (value:u64) {
    if r.at<0 || r.at+size>r.end {r.bad=true;return 0}
    for i in 0..<size {value|=u64(r.b[r.at+i])<<(8*uint(i))}
    r.at+=size
    return
}

@(private="file")
dwarf_uleb :: proc(r:^Dwarf_Reader) -> (value:u64) {
    shift:uint
    for {
        b:=dwarf_u8(r)
        if r.bad {return}
        if shift<64 {value|=(b&0x7F)<<shift}
        shift+=7
        if b&0x80==0 {return}
    }
}

@(private="file")
dwarf_sleb :: proc(r:^Dwarf_Reader) -> i64 {
    value:i64
    shift:uint
    for {
        b:=dwarf_u8(r)
        if r.bad {return 0}
        if shift<64 {value|=i64(b&0x7F)<<shift}
        shift+=7
        if b&0x80==0 {
            if shift<64 && b&0x40!=0 {value|=-(i64(1)<<shift)}
            return value
        }
    }
}

@(private="file")
dwarf_skip :: proc(r:^Dwarf_Reader,size:u64) {
    if size>u64(r.end-r.at) {r.bad=true;return}
    r.at+=int(size)
}

// A string ending in a zero at r.
@(private="file")
dwarf_cstring :: proc(r:^Dwarf_Reader) -> string {
    start:=r.at
    for r.at<r.end && r.b[r.at]!=0 {r.at+=1}
    if r.at>=r.end {r.bad=true;return ""}
    r.at+=1
    return string(r.b[start:r.at-1])
}

// The string at offset of a string section.
@(private)
dwarf_string_at :: proc(section:[]u8,offset:u64) -> (s:string,ok:bool) {
    if offset>=u64(len(section)) {return}
    end:=int(offset)
    for end<len(section) && section[end]!=0 {end+=1}
    return string(section[offset:end]),end<len(section)
}

@(private="file")
dwarf_path :: proc(folder,name:string,allocator:mem.Allocator) -> (path:string,error:mem.Allocator_Error) {
    if folder=="" || (len(name)>0 && name[0]=='/') {return name,nil}
    joined:=make([]u8,len(folder)+1+len(name),allocator) or_return
    copy(joined,folder)
    joined[len(folder)]='/'
    copy(joined[len(folder)+1:],name)
    return string(joined),nil
}

DW_LNCT_PATH :: 1
DW_LNCT_DIRECTORY_INDEX :: 2

// One value of an entry of a DWARF 5 directory or file table: a string or a
// number by form; is_string tells which.
@(private="file")
dwarf_form :: proc(r:^Dwarf_Reader,form:u64,offset_size:int,line_str,str:[]u8) -> (text:string,number:u64,is_string:bool) {
    switch form {
    case 0x08: return dwarf_cstring(r),0,true // DW_FORM_string
    case 0x1F, 0x0E: // DW_FORM_line_strp, DW_FORM_strp
        offset:=dwarf_fixed(r,offset_size)
        s,found:=dwarf_string_at(line_str if form==0x1F else str,offset)
        if !found {r.bad=true}
        return s,0,true
    case 0x0F: return "",dwarf_uleb(r),false // DW_FORM_udata
    case 0x0B: return "",dwarf_fixed(r,1),false // DW_FORM_data1
    case 0x05: return "",dwarf_fixed(r,2),false // DW_FORM_data2
    case 0x06: return "",dwarf_fixed(r,4),false // DW_FORM_data4
    case 0x07: return "",dwarf_fixed(r,8),false // DW_FORM_data8
    case 0x1E: dwarf_skip(r,16)                 // DW_FORM_data16: an MD5
    case 0x09: dwarf_skip(r,dwarf_uleb(r))      // DW_FORM_block
    case: r.bad=true // strx and the rest need sections a line table has no use for
    }
    return
}

// A table of directories or files of DWARF 5: its format, then its entries;
// the paths, those of files with their directory.
@(private="file")
dwarf_table5 :: proc(r:^Dwarf_Reader,offset_size:int,line_str,str:[]u8,folders:[]string,out:^[dynamic]string,allocator:mem.Allocator) {
    Format :: struct {kind,form:u64}
    formats:[16]Format
    count:=int(dwarf_u8(r))
    if count>len(formats) {r.bad=true;return}
    for i in 0..<count {formats[i]={dwarf_uleb(r),dwarf_uleb(r)}}
    entries:=dwarf_uleb(r)
    // Each entry takes a byte at least: more than the bytes left, or entries
    // with no format, are no table.
    if entries>0 && (count==0 || entries>u64(r.end-r.at)) {r.bad=true;return}
    for _ in 0..<entries {
        if r.bad {return}
        name:string
        folder:=u64(0)
        for f in formats[:count] {
            text,number,is_string:=dwarf_form(r,f.form,offset_size,line_str,str)
            if f.kind==DW_LNCT_PATH && is_string {name=text}
            if f.kind==DW_LNCT_DIRECTORY_INDEX && !is_string {folder=number}
        }
        if folders==nil {
            append(out,name)
        } else {
            path,error:=dwarf_path(folders[folder] if folder<u64(len(folders)) else "",name,allocator)
            if error!=nil {r.bad=true;return}
            append(out,path)
        }
    }
}

// The line program of the unit at at: its rows and files appended; next, the
// offset of the next unit.
@(private="file")
dwarf_line_unit :: proc(section:[]u8,at:int,line_str,str:[]u8,compile_folder:string,rows:^[dynamic]Dwarf_Line_Row,files:^[dynamic]string,allocator:mem.Allocator) -> (next:int,ok:bool) {
    r:=Dwarf_Reader{b=section,at=at,end=len(section)}
    offset_size:=4
    length:=dwarf_fixed(&r,4)
    if length==0xFFFFFFFF {offset_size=8;length=dwarf_fixed(&r,8)}
    if r.bad || length>u64(len(section)-r.at) {return}
    r.end=r.at+int(length)
    next=r.end
    version:=dwarf_fixed(&r,2)
    if version<2 || version>5 {return next,true} // unknown: skipped
    if version>=5 {
        if dwarf_u8(&r)!=8 {return next,true} // address size: only 64-bit modules
        dwarf_u8(&r)                            // segment selector size
    }
    header_length:=dwarf_fixed(&r,offset_size)
    if r.bad || header_length>u64(r.end-r.at) {return}
    program:=r.at+int(header_length)
    min_length:=dwarf_u8(&r)
    if version>=4 {dwarf_u8(&r)} // maximum operations per instruction: 1 on x86
    default_stmt:=dwarf_u8(&r)
    _=default_stmt
    line_base:=i64(i8(dwarf_u8(&r)))
    line_range:=dwarf_u8(&r)
    opcode_base:=dwarf_u8(&r)
    if r.bad || line_range==0 || opcode_base==0 {return}
    lengths:=r.at
    dwarf_skip(&r,opcode_base-1)
    // The files of the unit, at first in the global list: DWARF 5 counts them
    // from 0, the earlier versions from 1.
    first:=len(files)
    from:=u64(0)
    if version>=5 {
        folders:=make([dynamic]string,context.temp_allocator)
        dwarf_table5(&r,offset_size,line_str,str,nil,&folders,allocator)
        // Directory 0 is the folder of the compilation; the others can be relative to it.
        if len(folders)>1 {
            for &folder in folders[1:] {
                joined,error:=dwarf_path(folders[0],folder,allocator)
                if error!=nil {return}
                folder=joined
            }
        }
        dwarf_table5(&r,offset_size,line_str,str,folders[:],files,allocator)
    } else {
        from=1
        folders:=make([dynamic]string,context.temp_allocator)
        append(&folders,compile_folder) // directory 0: the folder of the compilation
        for !r.bad {
            folder:=dwarf_cstring(&r)
            if folder=="" {break}
            joined,error:=dwarf_path(compile_folder,folder,allocator)
            if error!=nil {return}
            append(&folders,joined)
        }
        for !r.bad {
            name:=dwarf_cstring(&r)
            if name=="" {break}
            folder:=dwarf_uleb(&r)
            dwarf_uleb(&r);dwarf_uleb(&r) // time and size
            path,error:=dwarf_path(folders[folder] if folder<u64(len(folders)) else "",name,allocator)
            if error!=nil {return}
            append(files,path)
        }
    }
    if r.bad {return}
    // The program.
    r.at=program
    address:u64
    file,line:=u64(1),i64(1)
    // A sequence of code the linker discarded keeps its rows at address 0
    // (GNU ld) or at a tombstone (-1, -2 of lld): left out, or they would name
    // the first pages of a module.
    sequence_first:=len(rows)
    sequence_start:=u64(0)
    // A row without a line (0, which compilers give code no line of the source
    // is for) or with no file of the unit still ends the row before it.
    emit :: proc(rows:^[dynamic]Dwarf_Line_Row,address:u64,file,from:u64,first,count:int,line:i64) {
        index:=file-from
        if file<from || index>=u64(count) || line<=0 || line>i64(max(u32)-1) {
            append(rows,Dwarf_Line_Row{address,0,0})
            return
        }
        append(rows,Dwarf_Line_Row{address,u32(line),u32(first+int(index))})
    }
    for r.at<r.end && !r.bad {
        op:=dwarf_u8(&r)
        count:=len(files)-first
        switch {
        case op>=opcode_base:
            adjusted:=op-opcode_base
            address+=(adjusted/line_range)*min_length
            line+=line_base+i64(adjusted%line_range)
            emit(rows,address,file,from,first,count,line)
        case op==0:
            size:=dwarf_uleb(&r)
            if size==0 || size>u64(r.end-r.at) {r.bad=true;break}
            end:=r.at+int(size)
            switch dwarf_u8(&r) {
            case 1: // DW_LNE_end_sequence
                if len(rows)>sequence_first && (sequence_start==0 || sequence_start>=max(u64)-1) {
                    base.truncate(rows,sequence_first)
                } else {
                    append(rows,Dwarf_Line_Row{address,0,DWARF_LINE_END})
                }
                address,file,line=0,1,1
                sequence_first=len(rows)
            case 2: // DW_LNE_set_address
                address=dwarf_fixed(&r,int(size)-1) if size-1<=8 else 0
                if len(rows)==sequence_first {sequence_start=address}
            }
            r.at=end
        case op==1: emit(rows,address,file,from,first,count,line) // DW_LNS_copy
        case op==2: address+=dwarf_uleb(&r)*min_length            // DW_LNS_advance_pc
        case op==3: line+=dwarf_sleb(&r)                          // DW_LNS_advance_line
        case op==4: file=dwarf_uleb(&r)                           // DW_LNS_set_file
        case op==8: address+=((255-opcode_base)/line_range)*min_length // DW_LNS_const_add_pc
        case op==9: address+=dwarf_fixed(&r,2)                    // DW_LNS_fixed_advance_pc
        case:
            // The rest move nothing a row says: their operands are skipped.
            for _ in 0..<section[lengths+int(op)-1] {dwarf_uleb(&r)}
        }
    }
    return next,!r.bad
}

DW_AT_STMT_LIST :: 0x10
DW_AT_COMP_DIR :: 0x1B

// The folder of the compilation of each unit of .debug_info, by the offset of
// its line program (DW_AT_stmt_list): the first entry of a unit holds both.
// A folder in a form that needs more sections (strx) is left out.
@(private="file")
dwarf_compile_folders :: proc(sections:Dwarf_Sections) -> map[u64]string {
    folders:=make(map[u64]string,context.temp_allocator)
    info:=sections.info
    for at:=0;at<len(info); {
        r:=Dwarf_Reader{b=info,at=at,end=len(info)}
        offset_size:=4
        length:=dwarf_fixed(&r,4)
        if length==0xFFFFFFFF {offset_size=8;length=dwarf_fixed(&r,8)}
        if r.bad || length>u64(len(info)-r.at) {break}
        r.end=r.at+int(length)
        at=r.end
        version:=dwarf_fixed(&r,2)
        abbrev_offset,address_size:u64
        switch version {
        case 2,3,4:
            abbrev_offset=dwarf_fixed(&r,offset_size)
            address_size=dwarf_u8(&r)
        case 5:
            kind:=dwarf_u8(&r)
            address_size=dwarf_u8(&r)
            abbrev_offset=dwarf_fixed(&r,offset_size)
            if kind!=1 && kind!=3 && kind!=4 && kind!=5 {continue} // type units name no folder
            if kind==4 || kind==5 {dwarf_skip(&r,8)}                // the id of a skeleton or split unit
        case: continue
        }
        code:=dwarf_uleb(&r)
        if r.bad || code==0 || abbrev_offset>=u64(len(sections.abbrev)) {continue}
        // The abbreviation of the first entry: its attributes and their forms.
        a:=Dwarf_Reader{b=sections.abbrev,at=int(abbrev_offset),end=len(sections.abbrev)}
        for !a.bad {
            this:=dwarf_uleb(&a)
            if this==0 {a.bad=true;break}
            dwarf_uleb(&a);dwarf_u8(&a) // tag, children
            if this==code {break}
            for !a.bad {
                name,form:=dwarf_uleb(&a),dwarf_uleb(&a)
                if form==0x21 {dwarf_sleb(&a)} // implicit_const
                if name==0 && form==0 {break}
            }
        }
        if a.bad {continue}
        folder:string
        line:=u64(max(u64))
        for !a.bad && !r.bad {
            name,form:=dwarf_uleb(&a),dwarf_uleb(&a)
            if name==0 && form==0 {break}
            if form==0x21 {dwarf_sleb(&a);continue}
            text,number,is_string:=dwarf_attribute(&r,form,offset_size,int(address_size),int(version),sections)
            if name==DW_AT_COMP_DIR && is_string {folder=text}
            if name==DW_AT_STMT_LIST && !is_string {line=number}
        }
        if !r.bad && line!=max(u64) && folder!="" {folders[line]=folder}
    }
    return folders
}

// The value of an attribute of an entry of .debug_info, in form: a string or a
// number, is_string tells which; the rest skipped.
@(private="file")
dwarf_attribute :: proc(r:^Dwarf_Reader,form:u64,offset_size,address_size,version:int,sections:Dwarf_Sections) -> (text:string,number:u64,is_string:bool) {
    switch form {
    case 0x08: return dwarf_cstring(r),0,true
    case 0x0E, 0x1F: // strp, line_strp
        s,found:=dwarf_string_at(sections.str if form==0x0E else sections.line_str,dwarf_fixed(r,offset_size))
        if !found {return}
        return s,0,true
    case 0x01: return "",dwarf_fixed(r,address_size),false                             // addr
    case 0x0B, 0x11, 0x0C, 0x25, 0x29: return "",dwarf_fixed(r,1),false               // data1 ref1 flag strx1 addrx1
    case 0x05, 0x12, 0x26, 0x2A: return "",dwarf_fixed(r,2),false                     // data2 ref2 strx2 addrx2
    case 0x27, 0x2B: return "",dwarf_fixed(r,3),false                                 // strx3 addrx3
    case 0x06, 0x13, 0x1C, 0x28, 0x2C: return "",dwarf_fixed(r,4),false               // data4 ref4 ref_sup4 strx4 addrx4
    case 0x07, 0x14, 0x20, 0x24: return "",dwarf_fixed(r,8),false                     // data8 ref8 ref_sig8 ref_sup8
    case 0x17, 0x1D, 0x1F20, 0x1F21: return "",dwarf_fixed(r,offset_size),false       // sec_offset strp_sup GNU alt
    case 0x10: return "",dwarf_fixed(r,address_size if version<=2 else offset_size),false // ref_addr
    case 0x0F, 0x15, 0x1A, 0x1B, 0x22, 0x23, 0x1F01, 0x1F02: return "",dwarf_uleb(r),false // udata ref_udata strx addrx loclistx rnglistx GNU indexes
    case 0x0D: return "",u64(dwarf_sleb(r)),false                                     // sdata
    case 0x19: return "",1,false                                                      // flag_present
    case 0x1E: dwarf_skip(r,16)                                                       // data16
    case 0x0A: dwarf_skip(r,dwarf_fixed(r,1))                                         // block1
    case 0x03: dwarf_skip(r,dwarf_fixed(r,2))                                         // block2
    case 0x04: dwarf_skip(r,dwarf_fixed(r,4))                                         // block4
    case 0x09, 0x18: dwarf_skip(r,dwarf_uleb(r))                                      // block exprloc
    case 0x16: // indirect: the form follows, once; an indirect form of an indirect one is none
        form:=dwarf_uleb(r)
        if form==0x16 {r.bad=true;return}
        return dwarf_attribute(r,form,offset_size,address_size,version,sections)
    case: r.bad=true
    }
    return
}
