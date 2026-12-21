package build

import "core:encoding/endian"
import "core:os"
import "core:slice"
import "core:time"
import "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// The hashes of the sources under a root by their stat rows, as Kai's stat
// index keeps addresses: a file whose size, time and inode are those of its
// row gives its hash without being opened. A row is kept only for a file
// written more than kai.SETTLED_NANOSECONDS before it was read, since a change
// within the same tick of its time would not show. The hash is that of
// fingerprint: of the text without its carriage returns, in the first bytes
// of the address. Kept in <root>/.mirai/build/sources.index.
@(private)
Source_Hashes :: struct {
    root:string,
    previous:kai.Stat_Index,
    next:[dynamic]Source_Row, // the rows of what this reading met
    now:i64,
    read:int, // files read because no row stood for them
    added:int, // rows of files read
}

@(private)
Source_Row :: struct {path:string,row:kai.Stat_Row}

@(private)
SOURCE_HASHES_MAGIC :: u32(0x4d534831) // "MSH1"

@(private)
source_hashes_file :: proc(root:string) -> string {
    return project.path(root,".mirai","build","sources.index",allocator=context.temp_allocator)
}

// The hashes kept under root; none when root is "" or they cannot be read.
@(private)
source_hashes_open :: proc(root:string) -> (h:Source_Hashes) {
    h.root=root
    h.now=time.to_unix_nanoseconds(time.now())
    h.previous.rows.allocator,h.previous.pool.allocator=context.temp_allocator,context.temp_allocator
    h.next.allocator=context.temp_allocator
    if root=="" {return}
    data,error:=serial.file_read(source_hashes_file(root),context.temp_allocator,limit=256<<20)
    if error!=.None || len(data)<4 || endian.unchecked_get_u32le(data)!=SOURCE_HASHES_MAGIC {return}
    if kai.stat_decode(data[4:],&h.previous)!=.None {
        clear(&h.previous.rows)
        clear(&h.previous.pool)
    }
    return
}

// The path of a file under the root as the index names it; ok is false for
// one outside it.
@(private)
source_hashes_relative :: proc(h:^Source_Hashes,path:string) -> (relative:string,ok:bool) {
    if h.root=="" || len(path)<=len(h.root)+1 || path[len(h.root)]!='/' || !project.path_same(path[:len(h.root)],h.root) {return}
    relative=path[len(h.root)+1:]
    return relative,kai.path_valid(relative)
}

// The hash of a file of the listing of its folder, from its row when it
// stands. ok is false when it must be read.
@(private)
source_hash_cached :: proc(h:^Source_Hashes,path:string,entry:base.Folder_Entry) -> (hash:u64,ok:bool) {
    relative:=source_hashes_relative(h,path) or_return
    address:=kai.stat_cached(&h.previous,relative,entry.size,entry.modified,entry.inode,false) or_return
    hash=endian.unchecked_get_u64le(address[:])
    source_hash_keep(h,relative,entry,hash)
    return hash,true
}

// Keeps the hash of a file just read, unless it was written too recently to tell a later change.
@(private)
source_hash_keep :: proc(h:^Source_Hashes,relative:string,entry:base.Folder_Entry,hash:u64) {
    if entry.size==0 || entry.modified>=h.now-kai.SETTLED_NANOSECONDS {return}
    // Only Windows lists no inodes.
    when ODIN_OS!=.Windows {if entry.inode==0 {return}}
    address:store.Hash
    endian.unchecked_put_u64le(address[:],hash)
    address[len(address)-1]=1 // never the zero address, which the index refuses
    if _,cached:=kai.stat_cached(&h.previous,relative,entry.size,entry.modified,entry.inode,false);!cached {h.added+=1}
    append(&h.next,Source_Row{relative,{size=entry.size,mtime_ns=entry.modified,inode=entry.inode,address=address}})
}

// Writes the rows of what this reading met with the others kept, when it
// read a file that had none.
@(private)
source_hashes_close :: proc(h:^Source_Hashes) {
    if h.root=="" || h.added==0 {return}
    // What other readings met stays: each reads the sources of one build.
    met:=make(map[string]bool,len(h.next),context.temp_allocator)
    for row in h.next {met[row.path]=true}
    for row in h.previous.rows {
        path:=kai.stat_path(&h.previous,row)
        if path not_in met {append(&h.next,Source_Row{path,row})}
    }
    slice.sort_by(h.next[:],proc(a,b:Source_Row) -> bool {return a.path<b.path})
    index:kai.Stat_Index
    index.rows.allocator,index.pool.allocator=context.temp_allocator,context.temp_allocator
    for row,i in h.next {
        if i>0 && h.next[i-1].path==row.path {continue}
        if !kai.stat_append(&index,row.path,row.row) {return}
    }
    bytes,error:=kai.stat_encode(&index,context.temp_allocator)
    if error!=.None {return}
    data:=make([]u8,4+len(bytes),context.temp_allocator)
    endian.unchecked_put_u32le(data,SOURCE_HASHES_MAGIC)
    copy(data[4:],bytes)
    file:=source_hashes_file(h.root)
    if base.make_directory_all(os.dir(file))!=nil {return}
    _=serial.file_write_atomic(file,data)
}
