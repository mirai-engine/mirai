package base

// Makes the entries of the folder at path durable. Windows gives no flush of
// a folder to ask for: NTFS logs a file's making, renaming and removal in its
// own journal, so nothing is done here.
folder_sync :: proc(path:string) -> bool {
    return true
}
