package base

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

@(test)
a_path_is_stated_with_its_kind_size_and_time_without_being_opened :: proc(t:^testing.T) {
    root:=test_folder(t,"file_state")
    if root=="" {return}
    at :: proc(root,name:string) -> string {return fmt.tprintf("%s/%s",root,name)}
    written:=time.unix(1_700_000_000,0)
    testing.expect(t,os.write_entire_file(at(root,"seven.bin"),[]u8{1,2,3,4,5,6,7})==nil)
    testing.expect(t,os.change_times(at(root,"seven.bin"),written,written)==nil)
    testing.expect(t,os.make_directory(at(root,"inner"))==nil)
    testing.expect(t,os.change_times(at(root,"inner"),written,written)==nil)
    testing.expect(t,folder_link(at(root,"inner"),at(root,"inner-link"))==nil)
    Case :: struct {name:string,error:os.Error,kind:Folder_Entry_Kind,size:u64,modified:time.Time}
    cases:=make([dynamic]Case,context.temp_allocator)
    append(&cases,
        Case{name="seven.bin",kind=.File,size=7,modified=written},
        Case{name="inner",kind=.Folder,modified=written},
        Case{name="inner-link",kind=.Folder,modified=written},
        Case{name="missing",error=.Not_Exist},
        Case{name="seven.bin/below",error=.Not_Exist},
    )
    when ODIN_OS!=.Windows {
        testing.expect(t,os.symlink(at(root,"seven.bin"),at(root,"seven-link"))==nil)
        testing.expect(t,os.symlink(at(root,"missing"),at(root,"dangling"))==nil)
        testing.expect(t,os.write_entire_file(at(root,"locked.bin"),[]u8{1,2,3})==nil)
        testing.expect(t,os.change_times(at(root,"locked.bin"),written,written)==nil)
        testing.expect(t,os.change_mode(at(root,"locked.bin"),{})==nil)
        append(&cases,
            Case{name="seven-link",kind=.File,size=7,modified=written},
            Case{name="dangling",error=.Not_Exist},
            // On macOS os.stat fails on it: it opens the file for reading.
            Case{name="locked.bin",kind=.File,size=3,modified=written},
        )
    }
    for c in cases {
        state,error:=file_state(at(root,c.name))
        testing.expectf(t,error==c.error,"%s: %v",c.name,error)
        if c.error!=nil {
            testing.expectf(t,!is_file(at(root,c.name)) && !is_folder(at(root,c.name)),"%s",c.name)
            continue
        }
        testing.expectf(t,state.kind==c.kind,"%s: %v",c.name,state.kind)
        if c.kind==.File {testing.expectf(t,state.size==c.size,"%s: %d bytes",c.name,state.size)}
        testing.expectf(t,state.modified==c.modified,"%s: %v",c.name,state.modified)
        modified,_:=file_modified(at(root,c.name))
        testing.expectf(t,modified==c.modified,"%s: %v",c.name,modified)
        testing.expectf(t,is_file(at(root,c.name))==(c.kind==.File),"%s",c.name)
        testing.expectf(t,is_folder(at(root,c.name))==(c.kind==.Folder),"%s",c.name)
    }
    for path in ([]string{"",at(root,"nul\x00name")}) {
        _,error:=file_state(path)
        testing.expectf(t,error!=nil,"%q",path)
    }
}
