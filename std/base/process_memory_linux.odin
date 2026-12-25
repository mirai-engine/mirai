#+build linux
package base

import "core:c"
import "core:sys/posix"

foreign import libc "system:c"
@(default_calling_convention="c")
foreign libc {
    mallopt :: proc(parameter,value:c.int) -> c.int ---
}

// glibc gives each thread heaps of its own and takes from them any block up
// to a size that grows, up to 32 MiB, with the largest block freed: after the
// first large one, the pages of the next stay in the heaps of the threads
// that freed them. A size set by hand stays: from it on a block is a mapping
// of its own, which goes when it is freed, and the free end of a heap goes
// past it.
process_heap_give_back :: proc "contextless" () {
    M_TRIM_THRESHOLD :: -1
    M_MMAP_THRESHOLD :: -3
    _=mallopt(M_MMAP_THRESHOLD,PROCESS_HEAP_LARGE)
    _=mallopt(M_TRIM_THRESHOLD,PROCESS_HEAP_LARGE)
}

// From the VmRSS, RssAnon and VmSwap lines of /proc/self/status, in kB.
process_memory :: proc "contextless" () -> (m:Process_Memory) {
    fd:=posix.open("/proc/self/status",{.CLOEXEC})
    if fd<0 {return}
    defer posix.close(fd)
    buffer:[8192]u8
    length:=0
    for length<len(buffer) {
        read:=posix.read(fd,raw_data(buffer[length:]),uint(len(buffer)-length))
        if read<=0 {break}
        length+=int(read)
    }
    anonymous,swapped:u64
    text:=string(buffer[:length])
    for len(text)>0 {
        end:=0
        for end<len(text) && text[end]!='\n' {end+=1}
        line:=text[:end]
        text=text[min(end+1,len(text)):]
        colon:=0
        for colon<len(line) && line[colon]!=':' {colon+=1}
        kilobytes:u64
        for c in transmute([]u8)line[min(colon+1,len(line)):] {
            if c>='0' && c<='9' {kilobytes=kilobytes*10+u64(c-'0')} else if kilobytes>0 {break}
        }
        switch line[:colon] {
        case "VmRSS": m.resident=kilobytes*1024
        case "RssAnon": anonymous=kilobytes*1024
        case "VmSwap": swapped=kilobytes*1024
        }
    }
    m.private=anonymous+swapped
    return
}
