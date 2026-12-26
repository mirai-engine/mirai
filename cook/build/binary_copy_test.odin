package build

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/cache"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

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
    // A copy that shares blocks with its source keeps its bytes when the source is written over.
    if !testing.expect(t,os.write_entire_file(source,"newer binary")==nil) {return}
    contents,read_error=os.read_entire_file(published,a)
    testing.expect(t,read_error==nil && string(contents)=="new binary")
}

// A binary kept in the machine store comes back as a file of its own with its
// own symbols, or clears stale symbols when it has none; an entry that is not
// there publishes nothing.
@(test)
cached_binaries_restore_their_own_symbols_or_clear_stale_symbols :: proc(t:^testing.T) {
    for extension in ([]string{".dll",".exe"}) {
        for symbols in ([]bool{false,true}) {
            folder:=base.test_folder(t,"binary-symbols")
            if folder=="" {return}
            a:=context.temp_allocator
            kept:=machine_store_open(project.path(folder,"store",allocator=a))
            defer store.close(&kept)
            if !testing.expect(t,kept.state!=nil) {return}
            source:=project.path(folder,strings.concatenate({"source",extension},a),allocator=a)
            output:=project.path(folder,strings.concatenate({"output",extension},a),allocator=a)
            if !testing.expect(t,os.write_entire_file(source,"binary")==nil) {return}
            if symbols && !testing.expect(t,os.write_entire_file(binary_pdb(source),"symbols")==nil) {return}
            if !testing.expect(t,os.write_entire_file(binary_pdb(output),"stale")==nil) {return}
            if !testing.expect(t,binary_cache_put(&kept,"binaries","entry",source,symbols=true)) {return}
            testing.expect(t,!binary_cache_publish(&kept,"binaries","none",output,symbols=true),"an entry that is not there")
            if !testing.expect(t,binary_cache_publish(&kept,"binaries","entry",output,symbols=true)) {return}
            contents,error:=os.read_entire_file(output,a)
            testing.expect(t,error==nil && string(contents)=="binary")
            if symbols {
                contents,error=os.read_entire_file(binary_pdb(output),a)
                testing.expect(t,error==nil && string(contents)=="symbols")
            } else {
                testing.expect(t,!os.exists(binary_pdb(output)))
            }
            // A published binary is its own file: rewriting the source leaves it as it was.
            if !testing.expect(t,os.write_entire_file(source,"other")==nil) {return}
            contents,error=os.read_entire_file(output,a)
            testing.expect(t,error==nil && string(contents)=="binary")
        }
    }
}

binary_copy_info :: proc(path:string) -> (os.File_Info,os.Error) {
    file,error:=os.open(path)
    if error!=nil {return {},error}
    defer os.close(file)
    return os.fstat(file,context.temp_allocator)
}

// A build that closes the machine store sweeps it once a day: what its caches
// hold unread past the policy goes, and a second close the same day sweeps
// nothing. The folders of the shared cache the store replaced go.
@(test)
builds_sweep_the_machine_store_once_a_day_and_remove_retired_caches :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"machine-cache")
    if folder=="" {return}
    a:=context.temp_allocator
    root:=project.path(folder,"store",allocator=a)
    old:=time.time_add(time.now(),-2*store.CACHE_TTL)
    // A ref only moves forward in time: an expired one is written expired.
    expired :: proc(t:^testing.T,s:^store.Store,ref:string,at:time.Time) {
        testing.expect(t,cache.entry_put(s,"binaries",ref,{{CACHE_BINARY,transmute([]u8)string("binary")}},at))
    }
    kept :: proc(root,ref:string) -> bool {
        s:=machine_store_open(root)
        defer store.close(&s)
        e,found:=cache.entry_open(&s,"binaries",ref)
        cache.entry_close(&e)
        return found
    }
    s:=machine_store_open(root)
    if !testing.expect(t,s.state!=nil) {return}
    expired(t,&s,"first",old)
    machine_store_close(&s,folder)
    testing.expect(t,os.is_file(project.path(root,SWEPT_FILE,allocator=a)),"the sweep is noted")
    testing.expect(t,!kept(root,"first"),"an entry unread past the policy goes")
    s=machine_store_open(root)
    expired(t,&s,"second",old)
    machine_store_close(&s,folder)
    testing.expect(t,kept(root,"second"),"the store is swept once a day")
    // Between two of those sweeps a close still does what is due: here a root no sweep ever ran on.
    due:=project.path(folder,"due",allocator=a)
    s=machine_store_open(due)
    if !testing.expect(t,s.state!=nil) {return}
    testing.expect(t,os.write_entire_file(project.path(due,SWEPT_FILE,allocator=a),[]u8{})==nil)
    expired(t,&s,"third",old)
    testing.expect(t,cache.entry_put(&s,"binaries","fresh",{{CACHE_BINARY,transmute([]u8)string("binary")}}))
    machine_store_close(&s,folder)
    testing.expect(t,!kept(due,"third") && kept(due,"fresh"),"what is due goes at a close")

    for name in RETIRED_CACHES {
        testing.expect(t,os.make_directory_all(workspace.cache_folder(folder,name,a))==nil)
    }
    testing.expect(t,os.make_directory_all(workspace.cache_folder(folder,"shaders/reflection",a))==nil)
    retired_caches_remove(folder)
    for name in RETIRED_CACHES {
        testing.expectf(t,!os.exists(workspace.cache_folder(folder,name,a)),"%s goes",name)
    }
    testing.expect(t,os.is_dir(workspace.cache_folder(folder,"shaders/reflection",a)),"the rest of the shared cache stays")
}
