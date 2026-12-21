package build

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// What tells one build of the compiler from another: the content of its file
// and of the shared libraries it loads, those beside it (its folder and
// libs/: the LLVM of the pinned compiler) and, on macOS, those its load
// commands name by an absolute path outside the system (the LLVM of a
// Homebrew compiler). Its content is hashed once: the identity is kept in
// <root>/.mirai/build/compiler.identity by the size, time and inode of each of
// those files, while none was written within kai.SETTLED_NANOSECONDS. known is
// false when the compiler cannot be read.
@(private)
compiler_identity :: proc(root,compiler:string,update_cache:bool) -> (identity:u64,known:bool) {
    if !base.is_file(compiler) {return}
    file:=project.path(root,".mirai","build","compiler.identity",allocator=context.temp_allocator)
    kept,_:=os.read_entire_file(file,context.temp_allocator)
    // A line: the compiler, the signature of the stat rows, the identity, the libraries its load commands name.
    lines:=make([dynamic]string,context.temp_allocator)
    named:[]string
    text:=string(kept)
    previous:=""
    for line in strings.split_lines_iterator(&text) {
        if line=="" {continue}
        fields:=strings.split(line,"\t",context.temp_allocator)
        if len(fields)>=3 && fields[0]==compiler {
            previous=line
            named=fields[3:]
            continue
        }
        append(&lines,line)
    }
    if previous!="" {
        fields:=strings.split(previous,"\t",context.temp_allocator)
        signature,settled:=compiler_signature(compiler,named)
        if kept_signature,ok:=strconv.parse_u64_of_base(fields[1],16);ok && settled && kept_signature==signature {
            if kept_identity,parsed:=strconv.parse_u64_of_base(fields[2],16);parsed {return kept_identity,true}
        }
    }
    // The compiler changed, or nothing is kept: its content is read.
    named=compiler_linked(compiler)
    signature,settled:=compiler_signature(compiler,named)
    identity=base.name_hash("compiler")
    for path in compiler_files(compiler,named) {
        data,read_error:=os.read_entire_file(path,context.temp_allocator)
        if read_error!=nil {
            if path==compiler {return 0,false}
            continue
        }
        identity=base.hash_combine(identity,base.name_hash(os.base(path)))
        identity=base.hash_combine(identity,base.hash64(data))
    }
    if update_cache && settled {
        b:=strings.builder_make(context.temp_allocator)
        for line in lines {fmt.sbprintln(&b,line)}
        fmt.sbprintf(&b,"%s\t%x\t%x",compiler,signature,identity)
        for path in named {fmt.sbprintf(&b,"\t%s",path)}
        fmt.sbprintln(&b)
        if base.make_directory_all(os.dir(file))==nil {_=serial.file_write_atomic(file,transmute([]u8)strings.to_string(b))}
    }
    return identity,true
}

// The compiler, then the shared libraries in its folder and in libs/ by
// name, then those its load commands name.
@(private="file")
compiler_files :: proc(compiler:string,named:[]string) -> []string {
    files:=make([dynamic]string,context.temp_allocator)
    append(&files,compiler)
    folder:=os.dir(compiler)
    for at in ([2]string{folder,project.path(folder,"libs",allocator=context.temp_allocator)}) {
        entries,error:=base.folder_list(at,context.temp_allocator)
        if error!=nil {continue}
        slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
        for e in entries {
            if e.kind!=.File {continue}
            if strings.has_suffix(e.name,".dylib") || strings.has_suffix(e.name,".dll") || strings.contains(e.name,".so") {
                append(&files,project.path(at,e.name,allocator=context.temp_allocator))
            }
        }
    }
    append(&files,..named)
    return files[:]
}

// The sizes, times and inodes of the files of the compiler; settled is
// false when one was written within the settling window.
@(private="file")
compiler_signature :: proc(compiler:string,named:[]string) -> (signature:u64,settled:bool) {
    now:=time.to_unix_nanoseconds(time.now())
    settled=true
    for path in compiler_files(compiler,named) {
        signature=base.hash_combine(signature,base.name_hash(path))
        entries,error:=base.folder_list(os.dir(path),context.temp_allocator)
        if error!=nil {continue}
        name:=os.base(path)
        for e in entries {
            if e.name!=name {continue}
            signature=base.hash_combine(signature,e.size)
            signature=base.hash_combine(signature,u64(e.modified))
            signature=base.hash_combine(signature,e.inode)
            if e.modified>=now-kai.SETTLED_NANOSECONDS {settled=false}
        }
    }
    return
}

// The libraries outside the system that the load commands of the compiler
// name by an absolute path: on macOS, LC_LOAD_DYLIB and its kin of a 64-bit
// Mach-O. Elsewhere none: the pinned compilers carry LLVM inside them or
// beside them.
@(private)
compiler_linked :: proc(compiler:string) -> []string {
    when ODIN_OS!=.Darwin {return nil}
    file,error:=os.open(compiler)
    if error!=nil {return nil}
    defer os.close(file)
    header:=make([]u8,64<<10,context.temp_allocator)
    read,_:=os.read(file,header)
    return macho_dylibs(header[:max(read,0)])
}

// The absolute dylib paths a Mach-O header names, but /usr/lib and /System.
@(private)
macho_dylibs :: proc(data:[]u8) -> []string {
    MH_MAGIC_64 :: 0xfeedfacf
    LC_LOAD_DYLIB,LC_LOAD_WEAK_DYLIB,LC_REEXPORT_DYLIB :: 0xc,0x80000018,0x8000001f
    if len(data)<32 || endian.unchecked_get_u32le(data)!=MH_MAGIC_64 {return nil}
    count:=int(endian.unchecked_get_u32le(data[16:]))
    at:=32
    found:=make([dynamic]string,context.temp_allocator)
    for _ in 0..<count {
        if at+8>len(data) {break}
        command,size:=endian.unchecked_get_u32le(data[at:]),int(endian.unchecked_get_u32le(data[at+4:]))
        if size<8 || at+size>len(data) {break}
        if (command==LC_LOAD_DYLIB || command==LC_LOAD_WEAK_DYLIB || command==LC_REEXPORT_DYLIB) && size>=24 {
            offset:=int(endian.unchecked_get_u32le(data[at+8:]))
            if offset>=8 && offset<size {
                name:=string(data[at+offset:at+size])
                if end:=strings.index_byte(name,0);end>=0 {name=name[:end]}
                if strings.has_prefix(name,"/") && !strings.has_prefix(name,"/usr/lib/") && !strings.has_prefix(name,"/System/") {
                    append(&found,strings.clone(name,context.temp_allocator))
                }
            }
        }
        at+=size
    }
    return found[:]
}
