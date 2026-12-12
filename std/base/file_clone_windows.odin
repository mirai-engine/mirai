#+build windows
package base

import "core:os"

// Always false: os.copy_file goes through CopyFileW, which shares the blocks
// itself where the volume can (ReFS and Dev Drive).
file_clone :: proc(from,to:string,mode:os.Permissions) -> bool {return false}
