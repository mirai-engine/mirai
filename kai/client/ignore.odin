package client

import "core:fmt"
import "core:os"
import vcs "mirai:kai"

// Writes the list a new project starts with (vcs.IGNORE_DEFAULT) at root,
// unless it has one.
ignore_default :: proc(root:string) -> vcs.Error {
    file:=path_join(root,vcs.IGNORE_FILE)
    if os.exists(file) {return .None}
    return os.write_entire_file(file,transmute([]u8)string(vcs.IGNORE_DEFAULT))==nil?.None:.Io
}

// What a new workspace says of a .gitignore at root, in the temp allocator; ""
// when there is none.
gitignore_text :: proc(root:string) -> string {
    if !os.exists(path_join(root,".gitignore")) {return ""}
    return fmt.tprintf("Kai does not read .gitignore: %s lists what it leaves out.",vcs.IGNORE_FILE)
}
