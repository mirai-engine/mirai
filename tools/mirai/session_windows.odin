#+build windows
package main

// Always false: os.copy_file goes through CopyFileW, which shares the blocks
// itself where the volume can (ReFS and Dev Drive).
session_file_clone :: proc(from,to:string) -> bool {return false}
