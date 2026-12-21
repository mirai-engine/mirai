package base

import "base:runtime"
import "core:os"
import "core:strings"

// Makes a folder and the ones above it that are missing; nil when path is
// already a folder. It stands for os.make_directory_all
// (docs/ODIN_WORKAROUNDS.md), which on macOS and Linux gives .Exist for a
// folder that is already there.
make_directory_all :: proc(path:string) -> os.Error {
    error:=os.make_directory_all(path)
    return nil if error==.Exist && os.is_dir(path) else error
}

// Copies what is in the folder src into dst, which it makes when it is
// missing. It stands for os.copy_directory_all (docs/ODIN_WORKAROUNDS.md),
// which on macOS copies src itself into a dst that is already there.
copy_directory_all :: proc(dst,src:string,skip_identical:=false) -> os.Error {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    make_directory_all(dst) or_return
    entries:=os.read_all_directory_by_path(src,context.temp_allocator) or_return
    for entry in entries {
        to:=strings.concatenate({dst,"/",entry.name},context.temp_allocator) or_return
        if skip_identical && entry.type==.Regular && identical_file(to,entry.fullpath,entry.size) {continue}
        copied:=copy_directory_all(to,entry.fullpath,skip_identical) if entry.type==.Directory else os.copy_file(to,entry.fullpath)
        if copied!=nil {return copied}
    }
    return nil
}

// Equal size and modification time alone do not prove the bytes are the same.
@(private="file")
identical_file :: proc(dst,src:string,size:i64) -> bool {
    info,e:=os.stat(dst,context.temp_allocator)
    if e!=nil || info.type!=.Regular || info.size!=size {return false}
    left,le:=os.open(dst)
    if le!=nil {return false}
    defer os.close(left)
    right,re:=os.open(src)
    if re!=nil {return false}
    defer os.close(right)
    a,b:[32<<10]u8
    for remaining:=size;remaining>0; {
        n:=int(min(remaining,i64(len(a))))
        if count,err:=os.read_full(left,a[:n]);err!=nil || count!=n {return false}
        if count,err:=os.read_full(right,b[:n]);err!=nil || count!=n {return false}
        if string(a[:n])!=string(b[:n]) {return false}
        remaining-=i64(n)
    }
    return true
}

Folder_Entry_Kind :: enum u8 {
    File,
    Folder,
    Other, // a link, a device: neither read nor entered
}

// An entry of a folder, as folder_list states it.
Folder_Entry :: struct {
    name:string,
    kind:Folder_Entry_Kind,
    size:u64,        // bytes, of a file
    modified:i64,    // ns since the Unix epoch
    inode:u64,       // 0 where a listing gives none (Windows)
    executable:bool, // false where the system keeps no such bit (Windows)
}

// Whether a listing of sources or assets leaves a name out: a hidden one,
// such as ".git", ".mirai", ".DS_Store" or the "._x" metadata macOS writes
// beside each file on volumes and in archives without extended attributes.
name_hidden :: proc "contextless" (name:string) -> bool {return len(name)>0 && name[0]=='.'}

// The files and folders of the folder at path that sources and assets are
// read from: folder_list without hidden names (name_hidden) and without
// links and devices.
source_list :: proc(path:string,allocator:runtime.Allocator) -> (entries:[]Folder_Entry,error:os.Error) {
    listed:=folder_list(path,allocator) or_return
    kept:=0
    for e in listed {
        if e.kind==.Other || name_hidden(e.name) {
            delete(e.name,allocator)
            continue
        }
        listed[kept]=e
        kept+=1
    }
    return listed[:kept],nil
}

// The next file or folder of a walk of sources or assets (os.walker_create),
// with source_list's filter: a hidden folder is not entered.
source_walk :: proc(w:^os.Walker) -> (info:os.File_Info,ok:bool) {
    for {
        info=os.walker_walk(w) or_return
        if name_hidden(info.name) {
            if info.type==.Directory {os.walker_skip_dir(w)}
            continue
        }
        if info.type==.Regular || info.type==.Directory {return info,true}
    }
}
