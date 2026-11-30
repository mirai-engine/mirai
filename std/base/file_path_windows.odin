package base

import "core:os"
import "core:strings"

// Win32's extended path syntax works without a process manifest or registry setting.
// Use this at the file API boundary, keeping the original spelling for asset identity.
file_path :: proc(path:string) -> (string,os.Error) {
    if path=="" || strings.has_prefix(path,`\\?\`) || strings.has_prefix(path,`\\.\`) ||
       len(path)<248 && os.is_absolute_path(path) {
        return path,nil
    }
    absolute,error:=os.get_absolute_path(path,context.temp_allocator)
    if error!=nil {return "",error}
    if len(absolute)<248 {return absolute,nil}
    prefix:=`\\?\`
    if strings.has_prefix(absolute,`\\`) {
        prefix=`\\?\UNC\`
        absolute=absolute[2:]
    }
    native,alloc_error:=strings.concatenate({prefix,absolute},context.temp_allocator)
    return native,alloc_error
}
