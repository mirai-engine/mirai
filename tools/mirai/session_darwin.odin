package main

import "core:c"
import "core:strings"

foreign import libc "system:System"

@(private="file")
foreign libc {
    clonefile :: proc "c" (src,dst:cstring,flags:u32) -> c.int ---
}

// Copies the file at from to to, which must not exist, sharing its blocks
// (APFS clonefile, which keeps its mode and times); false where the volume
// cannot, and the caller copies it.
session_file_clone :: proc(from,to:string) -> bool {
    a,e1:=strings.clone_to_cstring(from,context.temp_allocator)
    b,e2:=strings.clone_to_cstring(to,context.temp_allocator)
    return e1==nil && e2==nil && clonefile(a,b,0)==0
}
