package base

import "core:os"
import "core:sys/linux"

@(private="file") FICLONE :: 0x40049409

// Copies the file at from to to, which must not exist, sharing its extents
// (Btrfs and XFS FICLONE) with its mode; false where the volume cannot, and
// the caller copies it.
file_clone :: proc(from,to:string,mode:os.Permissions) -> bool {
    source,opened:=os.open(from)
    if opened!=nil {return false}
    defer os.close(source)
    target,created:=os.open(to,{.Write,.Create,.Excl},mode)
    if created!=nil {return false}
    cloned:=linux.ioctl(linux.Fd(os.fd(target)),FICLONE,uintptr(os.fd(source)))==0
    os.close(target)
    if !cloned {_=os.remove(to)}
    return cloned
}
