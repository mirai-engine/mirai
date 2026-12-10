#+build !windows
package base

import "core:os"

// Makes the entries of the folder at path durable: a file made, renamed or
// removed in it outlives a power cut once this returns, as its bytes do once
// the file itself is synced.
folder_sync :: proc(path:string) -> bool {
    folder,e:=os.open(path)
    if e!=nil {return false}
    defer os.close(folder)
    return os.sync(folder)==nil
}
