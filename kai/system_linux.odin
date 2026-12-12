package kai

import "core:sys/linux"

@(private)
flock_exclusive :: proc(fd:uintptr) -> bool {
    return linux.flock(linux.Fd(fd),{.EX,.NB})==.NONE
}
