package client

import "core:fmt"
import "core:os"
import "core:strings"
import vcs "kai:kai"

// Writes the list a new project starts with (vcs.IGNORE_DEFAULT and what its
// host adds) at root, unless it has one.
ignore_default :: proc(root:string,host:=Host{}) -> vcs.Error {
    file:=path_join(root,vcs.IGNORE_FILE)
    if os.exists(file) {return .None}
    text,e:=strings.concatenate({vcs.IGNORE_DEFAULT,host.ignore},context.temp_allocator)
    if e!=nil {return .Out_Of_Memory}
    return os.write_entire_file(file,transmute([]u8)text)==nil?.None:.Io
}

// What a new workspace says of a .gitignore at root, in the temp allocator; ""
// when there is none.
gitignore_text :: proc(root:string) -> string {
    if !os.exists(path_join(root,".gitignore")) {return ""}
    return fmt.tprintf("Kai does not read .gitignore: %s lists what it leaves out.",vcs.IGNORE_FILE)
}
