package main

import "core:os"
import "core:sys/linux"

@(private="file") FICLONE :: 0x40049409

// Copies the file at from to to, which must not exist, sharing its extents
// (Btrfs and XFS FICLONE) with its mode; false where the volume cannot, and
// the caller copies it.
session_file_clone :: proc(from,to:string) -> bool {
    source,opened:=os.open(from)
    if opened!=nil {return false}
    defer os.close(source)
    info,stated:=os.fstat(source,context.temp_allocator)
    if stated!=nil {return false}
    target,created:=os.open(to,{.Write,.Create,.Excl},info.mode)
    if created!=nil {return false}
    cloned:=linux.ioctl(linux.Fd(os.fd(target)),FICLONE,uintptr(os.fd(source)))==0
    os.close(target)
    if !cloned {_=os.remove(to)}
    return cloned
}
