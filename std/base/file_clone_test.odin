package base

import "core:fmt"
import "core:os"
import "core:testing"

// A file clone is a copy of its contents where the volume shares blocks, and nothing at all where
// it cannot or where a file is already: the caller then copies it.
@(test)
a_file_clone_makes_a_copy_or_nothing :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=test_folder(t,"clone")
    if folder=="" {return}
    from,to:=fmt.tprintf("%s/from.bin",folder),fmt.tprintf("%s/to.bin",folder)
    testing.expect(t,os.write_entire_file(from,"contents")==nil)
    if file_clone(from,to,os.Permissions_Read_All) {
        data,_:=os.read_entire_file(to,context.temp_allocator)
        testing.expect_value(t,string(data),"contents")
        testing.expect(t,!file_clone(from,to,os.Permissions_Read_All),"never over a file")
    } else {
        testing.expect(t,!os.exists(to),"nothing where it cannot")
    }
    testing.expect(t,!file_clone(fmt.tprintf("%s/missing.bin",folder),fmt.tprintf("%s/other.bin",folder),os.Permissions_Read_All))
}
