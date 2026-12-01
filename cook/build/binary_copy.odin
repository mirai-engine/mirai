package build

import "core:fmt"
import "core:io"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private)
BINARY_TEMP_PREFIX :: ".mirai-copy-"

@(private)
CACHE_PDB_VERSION :: 1

@(private)
binary_pdb :: proc(binary:string,program:=false) -> string {
    stem:=strings.trim_suffix(binary,filepath.ext(binary))
    return fmt.tprintf("%s%s",stem,"-program.pdb" if program else ".pdb")
}

// A cache entry already stages all its files in a directory published together.
@(private)
cache_binary_copy :: proc(to,from:string,symbols:=ODIN_OS==.Windows) -> bool {
    if os.copy_file(to,from)!=nil {return false}
    if !symbols {return true}
    pdb:=binary_pdb(from)
    return !os.is_file(pdb) || os.copy_file(binary_pdb(to),pdb)==nil
}

@(private)
cached_binary_publish :: proc(to,from:string,symbols:=ODIN_OS==.Windows) -> bool {
    if !os.is_file(from) {return false}
    if !symbols {return copy_binary(to,from)}
    pdb:=binary_pdb(to)
    if source:=binary_pdb(from);os.is_file(source) {
        if !copy_binary(pdb,source) {return false}
    } else if os.is_file(pdb) && os.remove(pdb)!=nil {
        return false
    }
    if copy_binary(to,from) {return true}
    _=os.remove(pdb)
    return false
}

@(private)
publish_with_pdb :: proc(staged,published,from,to:string,retired:="") -> bool {
    if os.is_file(from) {
        if !publish(from,to) {return false}
    } else if os.is_file(to) && os.remove(to)!=nil {
        return false
    }
    if publish(staged,published,retired) {return true}
    _=os.remove(to)
    return false
}

@(private)
copy_binary :: proc(to,from:string) -> (ok:bool) {
    folder,name:=os.split_path(to)
    if name=="" || strings.contains(to,"\x00") || strings.contains(from,"\x00") {return false}
    source,open_error:=os.open(from)
    if open_error!=nil {return false}
    defer os.close(source)
    info,stat_error:=os.fstat(source,context.temp_allocator)
    if stat_error!=nil || info.type!=.Regular {return false}
    staged,path_ok:=binary_temp_path(folder)
    if !path_ok {return false}
    output,create_error:=os.open(staged,{.Write,.Create,.Excl},info.mode&os.Permissions_All)
    if create_error!=nil {return false}
    defer if !ok {_=os.remove(staged)}
    count,copy_error:=io.copy(os.to_writer(output),os.to_reader(source))
    close_error:=os.close(output)
    if copy_error!=nil || close_error!=nil || count!=info.size {return false}
    return publish(staged,to)
}

@(private)
binary_temp_path :: proc(folder:string) -> (string,bool) {
    digits:[16]u8
    suffix:=fmt.bprintf(digits[:],"%016x",rand.uint64())
    parent:=folder==""?".":folder
    path,error:=strings.concatenate({parent,"/",BINARY_TEMP_PREFIX,suffix},context.temp_allocator)
    return path,error==nil
}
