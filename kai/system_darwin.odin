package kai

import "core:c"

foreign import libc "system:System"

@(private)
foreign libc {
    @(link_name="flock") posix_flock :: proc "c" (fd:c.int,operation:c.int) -> c.int ---
}

@(private) LOCK_EX :: 2
@(private) LOCK_NB :: 4

@(private)
flock_exclusive :: proc(fd:uintptr) -> bool {
    return posix_flock(c.int(fd),LOCK_EX|LOCK_NB)==0
}
