package platform

import "core:math/rand"
import "core:testing"

@(private="file")
put :: proc(b:^[dynamic]u8,bytes:..u8) {append(b,..bytes)}

@(private="file")
put_fixed :: proc(b:^[dynamic]u8,value:u64,size:int) {
    for i in 0..<size {append(b,u8(value>>(8*uint(i))))}
}

@(private="file")
put_string :: proc(b:^[dynamic]u8,s:string) {append(b,..transmute([]u8)s);append(b,0)}

// A unit of .debug_line: its header after header_length, and its program.
@(private="file")
dwarf_test_unit :: proc(b:^[dynamic]u8,version:int,header,program:[]u8) {
    rest:=2+(2 if version>=5 else 0)+4+len(header)+len(program)
    put_fixed(b,u64(rest),4)
    put_fixed(b,u64(version),2)
    if version>=5 {put(b,8,0)}
    put_fixed(b,u64(len(header)),4)
    append(b,..header)
    append(b,..program)
}

// min_instruction_length 1, maximum_operations 1, default_is_stmt 1,
// line_base -5, line_range 14, opcode_base 13 and its standard lengths.
@(private="file")
dwarf_test_header_start :: proc(b:^[dynamic]u8) {
    put(b,1,1,1,0xFB,14,13)
    put(b,0,1,1,1,1,0,0,0,1,0,0,1)
}

// DWARF 4: two files of two folders, a special opcode, a file change and the
// end of the sequence.
@(private="file")
dwarf_test_v4 :: proc(b:^[dynamic]u8) {
    header:[dynamic]u8
    defer delete(header)
    dwarf_test_header_start(&header)
    put_string(&header,"src");put(&header,0)
    put_string(&header,"a.odin");put(&header,1,0,0)
    put_string(&header,"b.odin");put(&header,0,0,0)
    put(&header,0)
    program:[dynamic]u8
    defer delete(program)
    put(&program,0,9,2);put_fixed(&program,0x1000,8) // set_address
    put(&program,3,9)                               // advance_line 9: line 10
    put(&program,1)                                 // copy
    put(&program,13+(1+5)+14*4)                     // special: +4 bytes, +1 line
    put(&program,4,2)                               // set_file 2
    put(&program,2,8)                               // advance_pc 8
    put(&program,1)                                 // copy
    put(&program,2,4)                               // advance_pc 4
    put(&program,0,1,1)                             // end_sequence
    dwarf_test_unit(b,4,header[:],program[:])
}

// DWARF 5: the paths in .debug_line_str, a directory index, an MD5 skipped;
// const_add_pc, fixed_advance_pc and set_column, skipped by its length.
@(private="file")
dwarf_test_v5 :: proc(b:^[dynamic]u8) {
    header:[dynamic]u8
    defer delete(header)
    dwarf_test_header_start(&header)
    put(&header,1,1,0x1F)                           // directories: a path, line_strp
    put(&header,2);put_fixed(&header,0,4);put_fixed(&header,6,4)
    put(&header,3,1,0x1F,2,0x0F,5,0x1E)            // files: path, directory, MD5
    put(&header,1);put_fixed(&header,10,4);put(&header,1)
    for _ in 0..<16 {put(&header,0xAA)}
    program:[dynamic]u8
    defer delete(program)
    put(&program,0,9,2);put_fixed(&program,0x2000,8)
    put(&program,4,0)                               // set_file 0: the first of DWARF 5
    put(&program,3,4)                               // line 5
    put(&program,1)
    put(&program,8)                                 // const_add_pc: +17
    put(&program,9);put_fixed(&program,3,2)         // fixed_advance_pc 3: 0x2014
    put(&program,5,7)                               // set_column 7
    put(&program,1)
    put(&program,2,2)
    put(&program,0,1,1)
    dwarf_test_unit(b,5,header[:],program[:])
}

@(test)
the_lines_of_a_program_name_its_addresses :: proc(t:^testing.T) {
    section:[dynamic]u8
    defer delete(section)
    dwarf_test_v4(&section)
    v4_end:=len(section)
    dwarf_test_v5(&section)
    line_str:="/root\x00lib\x00f.odin\x00"
    lines,ok:=dwarf_lines_read({line=section[:],line_str=transmute([]u8)line_str})
    defer dwarf_lines_destroy(&lines)
    if !testing.expect(t,ok) {return}
    Case :: struct {address:u64,file:string,line:int}
    cases:=[]Case{
        {0x0FFF,"",0},
        {0x1000,"src/a.odin",10},{0x1003,"src/a.odin",10},{0x1004,"src/a.odin",11},
        {0x100C,"b.odin",11},{0x100F,"b.odin",11},{0x1010,"",0},
        {0x2000,"/root/lib/f.odin",5},{0x2015,"/root/lib/f.odin",5},{0x2016,"",0},
    }
    for c in cases {
        file,line,found:=dwarf_line_of(&lines,c.address)
        testing.expectf(t,found==(c.line>0) && file==c.file && line==c.line,"0x%x: %q %d, not %q %d",c.address,file,line,c.file,c.line)
    }
    // Before DWARF 5 the folder of the compilation is in .debug_info: the
    // first entry of the unit whose line program is at 0 names it.
    abbrev:[dynamic]u8
    defer delete(abbrev)
    put(&abbrev,2,0x2E,0, 0x03,0x08, 0x20,0x21,1, 0,0)     // another first, with an implicit_const
    put(&abbrev,1,0x11,0, 0x03,0x08, 0x11,0x01, 0x1B,0x08, 0x10,0x17, 0,0)
    put(&abbrev,0)
    info:[dynamic]u8
    defer delete(info)
    entry:[dynamic]u8
    defer delete(entry)
    put(&entry,1);put_string(&entry,"a.odin");put_fixed(&entry,0x1000,8);put_string(&entry,"/work");put_fixed(&entry,0,4)
    put_fixed(&info,u64(2+4+1+len(entry)),4);put_fixed(&info,4,2);put_fixed(&info,0,4);put(&info,8)
    append(&info,..entry[:])
    joined,_:=dwarf_lines_read({line=section[:],line_str=transmute([]u8)line_str,info=info[:],abbrev=abbrev[:]})
    defer dwarf_lines_destroy(&joined)
    for c in ([]Case{{0x1000,"/work/src/a.odin",10},{0x100C,"/work/b.odin",11},{0x2000,"/root/lib/f.odin",5}}) {
        file,line,found:=dwarf_line_of(&joined,c.address)
        testing.expectf(t,found && file==c.file && line==c.line,"with the folder of the compilation, 0x%x: %q %d",c.address,file,line)
    }
    // Cut inside the second unit: the first keeps its lines.
    cut,read:=dwarf_lines_read({line=section[:v4_end+20],line_str=transmute([]u8)line_str})
    defer dwarf_lines_destroy(&cut)
    file,line,found:=dwarf_line_of(&cut,0x1004)
    testing.expect(t,read && found && file=="src/a.odin" && line==11,"a unit cut short leaves the ones before it")
    _,_,found=dwarf_line_of(&cut,0x2000)
    testing.expect(t,!found)
    // Every cut of the bytes reads without reading past them.
    for end in 0..<len(section) {
        some,_:=dwarf_lines_read({line=section[:end],line_str=transmute([]u8)line_str})
        dwarf_lines_destroy(&some)
    }
    // And random bytes changed in the line programs, .debug_info and .debug_abbrev.
    state:=rand.create(11)
    random:=rand.default_random_generator(&state)
    for _ in 0..<3000 {
        bad_line:=make([]u8,len(section),context.temp_allocator)
        bad_info:=make([]u8,len(info),context.temp_allocator)
        bad_abbrev:=make([]u8,len(abbrev),context.temp_allocator)
        copy(bad_line,section[:]);copy(bad_info,info[:]);copy(bad_abbrev,abbrev[:])
        for _ in 0..<3 {
            switch rand.int_max(3,random) {
            case 0: bad_line[rand.int_max(len(bad_line),random)]=u8(rand.uint32(random))
            case 1: bad_info[rand.int_max(len(bad_info),random)]=u8(rand.uint32(random))
            case 2: bad_abbrev[rand.int_max(len(bad_abbrev),random)]=u8(rand.uint32(random))
            }
        }
        some,_:=dwarf_lines_read({line=bad_line,line_str=transmute([]u8)line_str,info=bad_info,abbrev=bad_abbrev})
        dwarf_lines_destroy(&some)
    }
}

// A sequence of code the linker discarded starts at address 0 (or at a
// tombstone): its rows are left out, not given to the first bytes of a module.
@(test)
a_discarded_sequence_names_nothing :: proc(t:^testing.T) {
    header:[dynamic]u8
    defer delete(header)
    append(&header,1,1,1,0xFB,14,13, 0,1,1,1,1,0,0,0,1,0,0,1)
    append(&header,0) // no folder
    append(&header,..transmute([]u8)string("a.c\x00"))
    append(&header,0,0,0, 0)
    program:[dynamic]u8
    defer delete(program)
    for start in ([]u64{0,0xFFFFFFFFFFFFFFFF,0x1000}) {
        append(&program,0,9,2)
        for i in 0..<8 {append(&program,u8(start>>(8*uint(i))))}
        append(&program,3,4, 1, 2,0x20, 0,1,1) // line 5, copy, 0x20 bytes, end
    }
    unit:[dynamic]u8
    defer delete(unit)
    rest:=2+4+len(header)+len(program)
    append(&unit,u8(rest),u8(rest>>8),0,0, 4,0, u8(len(header)),0,0,0)
    append(&unit,..header[:])
    append(&unit,..program[:])
    lines,ok:=dwarf_lines_read({line=unit[:]})
    defer dwarf_lines_destroy(&lines)
    testing.expect(t,ok)
    _,_,at_zero:=dwarf_line_of(&lines,0x10)
    testing.expect(t,!at_zero,"no line at the start of a module from a discarded sequence")
    file,line,found:=dwarf_line_of(&lines,0x1010)
    testing.expect(t,found && file=="a.c" && line==5)
}
