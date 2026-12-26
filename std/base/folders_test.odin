package base

import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

@(test)
a_folder_is_made_and_filled_by_a_copy_also_when_it_is_already_there :: proc(t:^testing.T) {
    root:=test_folder(t,"folders")
    if root=="" {return}
    at :: proc(root,name:string) -> string {return fmt.tprintf("%s/%s",root,name)}
    source:=at(root,"source")
    for path in ([]string{at(source,"inner"),at(source,"inner"),source,root}) {
        testing.expectf(t,os.make_directory_all(path)==nil,"%q",path)
    }
    for name in ([]string{"top.txt","inner/below.txt"}) {
        testing.expect(t,os.write_entire_file(at(source,name),transmute([]u8)string(name))==nil)
    }
    testing.expect(t,os.make_directory_all(at(source,"top.txt"))!=nil,"a file is not a folder")
    testing.expect(t,os.make_directory_all(at(source,"top.txt/below"))!=nil,"nor is what is below a file")
    there:=at(root,"there")
    testing.expect(t,os.make_directory(there)==nil)
    for target in ([]string{at(root,"new/deep"),there}) {
        testing.expectf(t,copy_directory_all(target,source)==nil,"%q",target)
        for name in ([]string{"top.txt","inner/below.txt"}) {
            data,_:=os.read_entire_file(at(target,name),context.temp_allocator)
            testing.expectf(t,string(data)==name,"%s holds %s",target,name)
        }
        top:=at(target,"top.txt")
        nested:=at(target,"inner/below.txt")
        before,_:=os.stat(top,context.temp_allocator)
        testing.expect(t,os.write_entire_file(nested,"inner/other.txt")==nil)
        testing.expect(t,copy_directory_all(target,source,skip_identical=true)==nil)
        after,_:=os.stat(top,context.temp_allocator)
        testing.expect_value(t,after.modification_time,before.modification_time)
        repaired,_:=os.read_entire_file(nested,context.temp_allocator)
        testing.expect_value(t,string(repaired),"inner/below.txt")
        testing.expectf(t,!os.exists(at(target,"source")),"%s holds what is in the source, not the source",target)
    }
}

@(test)
a_folder_lists_its_files_and_folders_with_their_size_and_time :: proc(t:^testing.T) {
    root:=test_folder(t,"folder_list")
    if root=="" {return}
    testing.expect(t,os.make_directory_all(fmt.tprintf("%s/inner",root))==nil)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/seven.bin",root),[]u8{1,2,3,4,5,6,7})==nil)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/inner/below.txt",root),[]u8{1})==nil)
    stated,_:=os.stat(fmt.tprintf("%s/seven.bin",root),context.temp_allocator)
    // A trailing separator names the same folder.
    for path in ([]string{root,fmt.tprintf("%s/",root)}) {
        entries,error:=folder_list(path,context.temp_allocator)
        testing.expect_value(t,error,nil)
        if !testing.expect_value(t,len(entries),2) {return}
        for e in entries {
            switch e.name {
            case "inner":
                testing.expect_value(t,e.kind,Folder_Entry_Kind.Folder)
            case "seven.bin":
                testing.expect_value(t,e.kind,Folder_Entry_Kind.File)
                testing.expect_value(t,e.size,7)
                testing.expect_value(t,e.modified,stated.modification_time._nsec)
            case:
                testing.expectf(t,false,"%q is not in the folder",e.name)
            }
        }
    }
    empty,error:=folder_list(fmt.tprintf("%s/inner/none",root),context.temp_allocator)
    testing.expect(t,error!=nil && len(empty)==0,"a missing folder is an error")
    _,error=folder_list(fmt.tprintf("%s/seven.bin",root),context.temp_allocator)
    testing.expect(t,error!=nil,"a file is not a folder")
}

// A copied project carries what is not a source: macOS metadata ("._x" beside
// each file, ".DS_Store"), hidden folders and links. Every scan of sources and
// assets lists through source_list and source_walk, which leave them out.
@(test)
a_listing_of_sources_leaves_out_hidden_names_and_links :: proc(t:^testing.T) {
    root:=test_folder(t,"source_list")
    if root=="" {return}
    at :: proc(root,name:string) -> string {return fmt.tprintf("%s/%s",root,name)}
    for folder in ([]string{"inner",".trash","inner/.git"}) {testing.expect(t,os.make_directory_all(at(root,folder))==nil)}
    for name in ([]string{"fog.comp.slang","._fog.comp.slang",".DS_Store","inner/a.mat","inner/._a.mat",".trash/old.slang","inner/.git/HEAD"}) {
        testing.expect(t,os.write_entire_file(at(root,name),transmute([]u8)string(name))==nil)
    }
    when ODIN_OS!=.Windows {testing.expect(t,os.symlink(at(root,"inner"),at(root,"link"))==nil)}
    Case :: struct {listed:string,walked:bool,want:[]string}
    cases:=[]Case{
        {listed=root,want={"fog.comp.slang","inner"}},
        {listed=at(root,"inner"),want={"a.mat"}},
        {listed=root,walked=true,want={"fog.comp.slang","inner","inner/a.mat"}},
    }
    for c in cases {
        found:=make([dynamic]string,context.temp_allocator)
        if c.walked {
            w:=os.walker_create(c.listed)
            defer os.walker_destroy(&w)
            for info in source_walk(&w) {
                relative,_:=os.get_relative_path(c.listed,info.fullpath,context.temp_allocator)
                for &b in transmute([]u8)relative {if b=='\\' {b='/'}}
                append(&found,relative)
            }
        } else {
            entries,error:=source_list(c.listed,context.temp_allocator)
            testing.expect_value(t,error,nil)
            for e in entries {append(&found,e.name)}
        }
        slice.sort(found[:])
        testing.expectf(t,len(found)==len(c.want),"%v: %v",c,found)
        for name,i in c.want {if i<len(found) {testing.expectf(t,found[i]==name,"%v: %v",c,found)}}
    }
}
