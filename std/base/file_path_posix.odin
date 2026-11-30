#+build !windows
package base

import "core:os"

file_path :: proc(path:string) -> (string,os.Error) {
    return path,nil
}
