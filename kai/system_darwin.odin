package kai

import "core:c"
import "core:os"
import "core:sys/posix"
import "kai:std/base"

foreign import libc "system:System"

@(private)
foreign libc {
    @(link_name="flock") posix_flock :: proc "c" (fd:c.int,operation:c.int) -> c.int ---
    renamex_np :: proc "c" (from,to:cstring,flags:c.uint) -> c.int ---
}

@(private) LOCK_EX :: 2
@(private) LOCK_NB :: 4
@(private) LOCK_UN :: 8

// Hands the bytes of a file a checkout wrote to the disk before it takes its
// name: the disk may still hold them in its cache, which files_sync flushes
// once for all of them.
@(private)
file_sync :: proc(file:^os.File) -> bool {return os.sync(file)==nil}

// Makes what a checkout wrote, each file given to file_sync, outlive a power
// cut: the folders whose names changed, then the cache of the disk, where the
// volume can ask for that (F_FULLFSYNC).
@(private)
files_sync :: proc(root:string,folders:[]string) -> bool {
    F_FULLFSYNC :: posix.FCNTL_Cmd(51)
    for f in folders {
        if path:=path_join(root,f);!base.folder_sync(path) && os.exists(path) {return false}
    }
    folder,e:=os.open(root)
    if e!=nil {return false}
    defer os.close(folder)
    return posix.fcntl(posix.FD(os.fd(folder)),F_FULLFSYNC)!=-1 || os.sync(folder)==nil
}

@(private)
rename_exclusive :: proc(from,to:cstring) -> Rename_Result {
    RENAME_EXCL :: 4
    return rename_result(renamex_np(from,to,RENAME_EXCL)==0,posix.errno())
}

@(private)
flock_exclusive :: proc(fd:uintptr) -> bool {
    return posix_flock(c.int(fd),LOCK_EX|LOCK_NB)==0
}

@(private)
flock_release :: proc(fd:uintptr) {posix_flock(c.int(fd),LOCK_UN)}
