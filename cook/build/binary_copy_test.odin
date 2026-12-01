package build

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"

@(test)
binary_copy_replaces_the_file_and_keeps_the_old_mapping :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"binary-copy")
    if folder=="" {return}
    a:=context.temp_allocator
    published:=project.path(folder,"published.bin",allocator=a)
    source:=project.path(folder,"source.bin",allocator=a)
    if !testing.expect(t,os.write_entire_file(published,"old binary")==nil) {return}
    if !testing.expect(t,os.write_entire_file(source,"new binary")==nil) {return}
    old,stat_error:=binary_copy_info(published)
    if !testing.expect(t,stat_error==nil && old.inode!=0) {return}
    held,map_error:=virtual.map_file(published,{.Read})
    if !testing.expect(t,map_error==nil && raw_data(held)!=nil) {return}
    defer virtual.unmap_file(held)
    if !testing.expect(t,copy_binary(published,source)) {return}
    current,current_error:=binary_copy_info(published)
    if !testing.expect(t,current_error==nil) {return}
    testing.expect(t,current.inode!=old.inode)
    testing.expect_value(t,string(held),"old binary")

    blocked:=project.path(folder,"directory",allocator=a)
    if !testing.expect(t,os.make_directory(blocked)==nil) {return}
    before,before_error:=os.read_all_directory_by_path(folder,a)
    if !testing.expect(t,before_error==nil) {return}
    testing.expect(t,!copy_binary(published,project.path(folder,"missing",allocator=a)))
    testing.expect(t,!copy_binary(blocked,source))
    after,after_error:=os.read_all_directory_by_path(folder,a)
    testing.expect(t,after_error==nil && len(after)==len(before) && os.is_dir(blocked))
    contents,read_error:=os.read_entire_file(published,a)
    testing.expect(t,read_error==nil)
    testing.expect_value(t,string(contents),"new binary")
    remaining,remaining_error:=binary_copy_info(published)
    testing.expect(t,remaining_error==nil && remaining.inode==current.inode)
}

@(test)
cached_binaries_restore_their_own_symbols_or_clear_stale_symbols :: proc(t:^testing.T) {
    for extension in ([]string{".dll",".exe"}) {
        for symbols in ([]bool{false,true}) {
            folder:=base.test_folder(t,"binary-symbols")
            if folder=="" {return}
            a:=context.temp_allocator
            source:=project.path(folder,strings.concatenate({"source",extension},a),allocator=a)
            cached:=project.path(folder,strings.concatenate({"cached",extension},a),allocator=a)
            output:=project.path(folder,strings.concatenate({"output",extension},a),allocator=a)
            if !testing.expect(t,os.write_entire_file(source,"binary")==nil) {return}
            if symbols && !testing.expect(t,os.write_entire_file(binary_pdb(source),"symbols")==nil) {return}
            if !testing.expect(t,os.write_entire_file(binary_pdb(output),"stale")==nil) {return}
            if !testing.expect(t,cache_binary_copy(cached,source,symbols=true)) {return}
            testing.expect_value(t,os.is_file(binary_pdb(cached)),symbols)
            if !testing.expect(t,cached_binary_publish(output,cached,symbols=true)) {return}
            contents,error:=os.read_entire_file(output,a)
            testing.expect(t,error==nil && string(contents)=="binary")
            if symbols {
                contents,error=os.read_entire_file(binary_pdb(output),a)
                testing.expect(t,error==nil && string(contents)=="symbols")
            } else {
                testing.expect(t,!os.exists(binary_pdb(output)))
            }
        }
    }
}

binary_copy_info :: proc(path:string) -> (os.File_Info,os.Error) {
    file,error:=os.open(path)
    if error!=nil {return {},error}
    defer os.close(file)
    return os.fstat(file,context.temp_allocator)
}
