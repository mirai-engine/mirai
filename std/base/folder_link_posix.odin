#+build !windows
package base

import "core:os"

// Makes link, which must not exist, a link to the folder at target (an
// absolute path): a symbolic link, which removing link deletes alone.
folder_link :: proc(target,link:string) -> os.Error {
    return os.symlink(target,link)
}
