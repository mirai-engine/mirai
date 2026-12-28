package kai_assets

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:project"

// kai/, store/, transport/ and the document of their formats are those of the
// commit of mirai-engine/kai that kai.lock names (scripts/sync_kai.py, which
// writes this same hash): a change made here would be lost with the next one.
// The LICENSE of a folder is what this repository says of it.
@(test)
a_copy_of_kai_is_the_one_its_lock_names :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=project.path_absolute(#directory+"../..")
    paths:=make([dynamic]string)
    append(&paths,"docs/KAI_FORMAT.md")
    for folder in ([]string{"kai","store","transport"}) {
        if !testing.expect(t,files_under(root,folder,&paths),folder) {return}
    }
    slice.sort(paths[:])
    lines:=strings.builder_make()
    for path in paths {
        data,e:=os.read_entire_file(project.path(root,path),context.temp_allocator)
        if !testing.expectf(t,e==nil,"%s: %v",path,e) {return}
        fmt.sbprintf(&lines,"%s %s\n",sha256(data),path)
    }
    held:=sha256(lines.buf[:])

    text,e:=os.read_entire_file(project.path(root,"kai.lock"),context.temp_allocator)
    if !testing.expectf(t,e==nil,"kai.lock: %v",e) {return}
    locked,commit:string
    rest:=string(text)
    for line in strings.split_lines_iterator(&rest) {
        if strings.has_prefix(line,"sha256 ") {locked=line[len("sha256 "):]}
        if strings.has_prefix(line,"commit ") {commit=line[len("commit "):]}
    }
    testing.expect_value(t,len(commit),40)
    testing.expectf(t,held==locked,"kai/, store/, transport/ or docs/KAI_FORMAT.md is not Kai %s (%s, and kai.lock says %s). Make the change in https://github.com/mirai-engine/kai and take it with: uv run scripts/sync_kai.py <its checkout>",commit,held,locked)
}

@(private="file")
sha256 :: proc(data:[]u8) -> string {
    digest:=hash.hash_bytes(.SHA256,data)
    text,_:=hex.encode(digest)
    return string(text)
}

// Adds the files under a folder of root by their paths from it, but the litter of the system.
@(private="file")
files_under :: proc(root,folder:string,paths:^[dynamic]string) -> bool {
    entries,e:=os.read_all_directory_by_path(project.path(root,folder),context.temp_allocator)
    if e!=nil {return false}
    for entry in entries {
        path:=strings.concatenate({folder,"/",entry.name})
        if entry.type==.Directory {files_under(root,path,paths) or_return}
        else if entry.name!=".DS_Store" && entry.name!="LICENSE" {append(paths,path)}
    }
    return true
}
