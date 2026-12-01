package base

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
file_path_supports_long_windows_names :: proc(t:^testing.T) {
    root,error:=os.make_directory_temp("","mirai-long-path-*",context.temp_allocator)
    if !testing.expect(t,error==nil) {return}
    defer os.remove(root)
    long:=strings.repeat("directory-",16,context.temp_allocator)
    folder:=fmt.tprintf("%s/%s/%s",root,long,long)
    parent,parent_error:=file_path(fmt.tprintf("%s/%s",root,long))
    if !testing.expect(t,parent_error==nil) {return}
    defer os.remove(parent)
    dir,dir_error:=file_path(folder)
    if !testing.expect(t,dir_error==nil && os.make_directory_all(dir)==nil) {return}
    defer os.remove(dir)
    path,path_error:=file_path(fmt.tprintf("%s/../%s/asset.meta",folder,long))
    if !testing.expect(t,path_error==nil && len(path)>260) {return}
    defer os.remove(path)
    testing.expect(t,os.write_entire_file(path,{1,2,3})==nil)
    bytes,read_error:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,read_error==nil && len(bytes)==3)
    testing.expect(t,os.is_file(path))
    files,list_error:=os.read_all_directory_by_path(dir,context.temp_allocator)
    if testing.expect(t,list_error==nil && len(files)==1) {
        testing.expect_value(t,files[0].name,"asset.meta")
    }
}
