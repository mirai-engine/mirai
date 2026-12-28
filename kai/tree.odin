package kai

import "base:runtime"
import "core:hash"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "mirai:store"

// A tree: the files of a commit as folders of the store. A file is an object
// of its bytes, cut on content, so a changed file shares the chunks the commit
// did not touch. A folder is an object whose bytes list its entries sorted by
// name: {kind, name_len: u8, name, address, size: u64, files: u32, conflicts:
// u32, id}; its meta carries the totals under it, so whether a tree has conflicts
// is one read of its root's meta. A conflict entry names a Conflict object.
// Two trees that differ in one file share every folder off its path, and the
// same files give the same tree. The id says which file an entry is, wherever
// it is and whatever it holds: a merge follows a file one side renamed by it.
// A file and a conflict have one, a folder has none, and tree_build gives no
// two files of a tree the same.

Entry_Kind :: enum u8 {File,Executable,Folder,Conflict}

Tree_Entry :: struct {
    name:string,
    kind:Entry_Kind,
    address:store.Hash,
    size:u64,       // a file's bytes; the bytes of the files under a folder; 0 for a conflict
    files:u32,      // 1 for a file or a conflict
    conflicts:u32,  // 1 for a conflict
    id:File_Id,     // zero for a folder
}

// What a folder holds under it, in the meta of its object.
Totals :: struct #packed {
    files:u32,
    conflicts:u32,
    size:u64,
}

// A file of a tree by its path, as a flat list holds it.
File :: struct {
    path:string,
    kind:Entry_Kind, // File, Executable or Conflict
    address:store.Hash,
    size:u64,
    id:File_Id,      // zero: tree_build gives it one of its path
}

@(private) ENTRY_FIXED :: 1+1+32+8+4+4+size_of(File_Id)
FOLDER_BYTES_MAX :: FOLDER_ENTRIES_MAX*(ENTRY_FIXED+NAME_BYTES_MAX) // of the object of one folder

// The address of the object of no bytes: an empty file's.
empty_address :: proc "contextless" () -> store.Hash {
    groups:=[1]store.Group{{}}
    buffer:[size_of(store.Node)+size_of(store.Group)]u8
    bytes,_:=store.node_encode(buffer[:],0,nil,groups[:])
    return store.address_of_bytes(bytes)
}

folder_encode :: proc(entries:[]Tree_Entry,allocator:=context.allocator) -> (bytes:[]u8,totals:Totals,error:Error) {
    if len(entries)>FOLDER_ENTRIES_MAX {return nil,{},.Too_Large}
    size:=0
    for e in entries {size+=ENTRY_FIXED+len(e.name)}
    data,made:=make([dynamic]u8,0,size,allocator)
    if made!=nil {return nil,{},.Out_Of_Memory}
    w:=Writer{data=data}
    for e in entries {
        if len(e.name)==0 || len(e.name)>NAME_BYTES_MAX || (e.id=={})!=(e.kind==.Folder) {return nil,{},.Invalid_Argument}
        write_value(&w,u8(e.kind))
        write_value(&w,u8(len(e.name)))
        write_string(&w,e.name)
        address:=e.address
        write_bytes(&w,address[:])
        write_value(&w,e.size)
        write_value(&w,e.files)
        write_value(&w,e.conflicts)
        write_value(&w,e.id)
        totals.files+=e.files
        totals.conflicts+=e.conflicts
        totals.size+=e.size
    }
    if w.failed {return nil,{},.Out_Of_Memory}
    return w.data[:],totals,.None
}

// The entries of the bytes of a folder, whose totals must be totals. Names
// point into bytes. Every kind, name, order, size, count and id is checked.
folder_decode :: proc(bytes:[]u8,totals:Totals,out:^[dynamic]Tree_Entry) -> Error {
    clear(out)
    if totals.files>FILES_MAX || totals.conflicts>totals.files {return .Corrupt}
    r:=Reader{data=bytes}
    sum:Totals
    empty:=empty_address()
    previous:string
    for r.at<len(r.data) {
        e:Tree_Entry
        kind:=read_value(&r,u8)
        name_len:=int(read_value(&r,u8))
        e.name=string(read_bytes(&r,name_len))
        copy(e.address[:],read_bytes(&r,32))
        e.size=read_value(&r,u64)
        e.files=read_value(&r,u32)
        e.conflicts=read_value(&r,u32)
        e.id=read_value(&r,File_Id)
        if r.short || kind>u8(max(Entry_Kind)) {return .Corrupt}
        e.kind=Entry_Kind(kind)
        if len(out)>=FOLDER_ENTRIES_MAX {return .Corrupt}
        if !part_valid(e.name) || (len(out)>0 && e.name<=previous) {return .Corrupt}
        previous=e.name
        if (e.id=={})!=(e.kind==.Folder) {return .Corrupt}
        switch e.kind {
        case .File,.Executable:
            if e.files!=1 || e.conflicts!=0 || (e.size==0 && e.address!=empty) {return .Corrupt}
        case .Conflict:
            if e.files!=1 || e.conflicts!=1 || e.size!=0 || e.address=={} {return .Corrupt}
        case .Folder:
            if e.files==0 || e.conflicts>e.files || e.address=={} {return .Corrupt}
        }
        if u64(sum.files)+u64(e.files)>u64(totals.files) || u64(sum.conflicts)+u64(e.conflicts)>u64(totals.conflicts) || e.size>totals.size-sum.size {return .Corrupt}
        sum.files+=e.files
        sum.conflicts+=e.conflicts
        sum.size+=e.size
        if _,f:=append(out,e);f!=nil {return .Out_Of_Memory}
    }
    if sum!=totals {return .Corrupt}
    if _,_,clash:=names_fold_clash(out[:]) or_return;clash {return .Corrupt}
    return .None
}

// Two names of entries, sorted by name and unique, that differ only in case: a volume that
// ignores case takes them for one. Names with no capital and no byte past ASCII fold to
// themselves, so those are compared as they are sorted, without a copy.
@(private)
names_fold_clash :: proc(entries:[]Tree_Entry) -> (a,b:string,clash:bool,error:Error) {
    plain:=true
    scan: for e in entries {
        for c in transmute([]u8)e.name {
            if c>='A' && c<='Z' || c>=0x80 {
                plain=false
                break scan
            }
        }
    }
    if plain {return}
    names,made:=make([]string,len(entries),context.temp_allocator)
    if made!=nil {return "","",false,.Out_Of_Memory}
    for e,k in entries {names[k]=e.name}
    slice.sort_by(names,proc(x,y:string) -> bool {return fold_compare(x,y)<0})
    for k in 1..<len(names) {
        if fold_compare(names[k-1],names[k])==0 {return names[k-1],names[k],true,.None}
    }
    return
}

// The order of x and y with every rune lowered, as strings.to_lower would make them.
@(private)
fold_compare :: proc(x,y:string) -> int {
    i,j:=0,0
    for i<len(x) && j<len(y) {
        a,b:=rune(x[i]),rune(y[j])
        wa,wb:=1,1
        if a>=0x80 {a,wa=utf8.decode_rune_in_string(x[i:])}
        if b>=0x80 {b,wb=utf8.decode_rune_in_string(y[j:])}
        a,b=unicode.to_lower(a),unicode.to_lower(b)
        if a!=b {return a<b?-1:1}
        i+=wa
        j+=wb
    }
    return int(i<len(x))-int(j<len(y))
}

// Puts a folder of entries sorted by name: its entry, without a name.
folder_put :: proc(s:^store.Store,entries:[]Tree_Entry) -> (folder:Tree_Entry,error:Error) {
    bytes,totals:=folder_encode(entries,context.temp_allocator) or_return
    folder.kind=.Folder
    folder.files,folder.conflicts,folder.size=totals.files,totals.conflicts,totals.size
    folder.address=object_put(s,.Folder,bytes,mem.ptr_to_bytes(&totals)) or_return
    return
}

// The entries of the folder at address into out, names in allocator; when
// expected is given, the totals its parent declares.
folder_get :: proc(s:^store.Store,address:store.Hash,out:^[dynamic]Tree_Entry,expected:^Totals=nil,allocator:=context.allocator) -> (totals:Totals,error:Error) {
    bytes:=object_get(s,address,.Folder,allocator,mem.ptr_to_bytes(&totals)) or_return
    if expected!=nil && expected^!=totals {return {},.Corrupt}
    folder_decode(bytes,totals,out) or_return
    return
}

// The totals of the tree at root, from its meta alone: root.conflicts==0 says
// it has no conflict.
tree_totals :: proc(s:^store.Store,root:store.Hash) -> (totals:Totals,error:Error) {
    o,open:=store.object_open(s,root)
    if open!=.None {return {},store_error(open)}
    defer store.object_close(&o)
    meta:=store.object_meta(&o)
    meta_check(meta,.Folder,size_of(Totals)) or_return
    mem.copy_non_overlapping(&totals,&meta[size_of(Meta)],size_of(Totals))
    return
}

// The tree with no files.
tree_empty :: proc(s:^store.Store) -> (root:store.Hash,error:Error) {
    f:=folder_put(s,nil) or_return
    return f.address,.None
}

// Puts the folders of files, sorted by path, their objects being in the store
// already: the address of the root, which with no store is all it gives. Each folder put is added to folders. Two
// paths no tree holds together (a file and a folder of one name, or names
// that differ only in case) are Invalid_Argument, with them in clash, in the
// temp allocator, when given. A file with no id, or the id of one before it,
// gets one made of that and its path (file_id_at).
tree_build :: proc(s:^store.Store,files:[]File,folders:^[dynamic]store.Hash=nil,clash:^[2]string=nil) -> (root:store.Hash,error:Error) {
    if len(files)>FILES_MAX {return {},.Too_Large}
    for f,k in files {
        if !path_valid(f.path) || f.kind==.Folder {return {},.Invalid_Argument}
        if k>0 && files[k-1].path>=f.path {return {},.Invalid_Argument}
    }
    folder:=build_folder(s,ids_unique(files) or_return,0,0,folders,clash) or_return
    return folder.address,.None
}

// The id of what is at path and would else have id, which another file has or
// is zero: the same for the same two.
@(private)
file_id_at :: proc(id:File_Id,path:string) -> (at:File_Id) {
    named:=store.address_of_bytes(transmute([]u8)path)
    parts:=[2][16]u8{([16]u8)(id),(^[16]u8)(&named)^}
    address:=store.address_of_bytes(mem.ptr_to_bytes(&parts))
    copy(at[:],address[:])
    if at=={} {at[0]=1}
    return
}

// files with an id each, no two the same: files itself when they are so.
@(private)
ids_unique :: proc(files:[]File) -> (unique:[]File,error:Error) {
    seen:=make(map[File_Id]struct{},len(files),context.temp_allocator)
    unique=files
    for f,k in files {
        id:=f.id
        for (id=={} || id in seen) {id=file_id_at(id,f.path)}
        if _,e:=map_insert(&seen,id,struct{}{});e!=nil {return nil,.Out_Of_Memory}
        if id==f.id {continue}
        if raw_data(unique)==raw_data(files) {
            made:runtime.Allocator_Error
            if unique,made=slice.clone(files,context.temp_allocator);made!=nil {return nil,.Out_Of_Memory}
        }
        unique[k].id=id
    }
    return
}

@(private)
build_folder :: proc(s:^store.Store,files:[]File,prefix,depth:int,folders:^[dynamic]store.Hash,clash:^[2]string) -> (folder:Tree_Entry,error:Error) {
    if depth>DEPTH_MAX {return {},.Too_Large}
    items:=make([dynamic]Tree_Entry,context.temp_allocator)
    for i:=0;i<len(files); {
        f:=&files[i]
        rest:=f.path[prefix:]
        slash:=strings.index_byte(rest,'/')
        if slash<0 {
            e:=Tree_Entry{name=rest,kind=f.kind,address=f.address,size=f.size,files=1,id=f.id}
            if f.kind==.Conflict {e.conflicts,e.size=1,0}
            append(&items,e)
            i+=1
            continue
        }
        under:=f.path[:prefix+slash+1]
        j:=i+1
        for j<len(files) && strings.has_prefix(files[j].path,under) {j+=1}
        child:=build_folder(s,files[i:j],prefix+slash+1,depth+1,folders,clash) or_return
        child.name=rest[:slash]
        append(&items,child)
        i=j
    }
    slice.sort_by(items[:],proc(a,b:Tree_Entry) -> bool {return a.name<b.name})
    a,b:string
    same,one_name:=false,false
    for k in 1..<len(items) {
        if items[k-1].name==items[k].name {a,b,same,one_name=items[k].name,items[k].name,true,true}
    }
    if !same {a,b,same=names_fold_clash(items[:]) or_return}
    if !same {
        folder=folder_put(s,items[:]) or_return
        if folders!=nil {append(folders,folder.address)}
        return
    }
    if clash!=nil {
        under:=files[0].path[:prefix]
        clash^={strings.concatenate({under,a},context.temp_allocator),strings.concatenate({under,b},context.temp_allocator)}
        // A file and a folder of one name: the folder by a file under it.
        for f in files {
            if one_name && strings.has_prefix(f.path,clash[1]) && len(f.path)>len(clash[1]) && f.path[len(clash[1])]=='/' {
                clash[1]=f.path
                break
            }
        }
    }
    return {},.Invalid_Argument
}

// Appends the files of the tree at root to out, sorted by path, paths in
// allocator; with out nil, only the folders are read. Every folder is checked
// against what its parent declares. Each folder read is added to folders;
// with missing, a folder the store lacks is added to it and what lies under
// it is left out.
tree_files :: proc(s:^store.Store,root:store.Hash,out:^[dynamic]File,allocator:=context.allocator,folders:^[dynamic]store.Hash=nil,missing:^[dynamic]store.Hash=nil) -> Error {
    w:=Files_Walk{s=s,out=out,folders=folders,missing=missing,allocator=allocator}
    return files_walk(&w,root,nil,"",0)
}

@(private)
Files_Walk :: struct {
    s:^store.Store,
    out:^[dynamic]File,
    folders,missing:^[dynamic]store.Hash,
    allocator:runtime.Allocator,
    only,exclude:[]string,
}

@(private)
files_walk :: proc(w:^Files_Walk,address:store.Hash,expected:^Totals,prefix:string,depth:int) -> Error {
    if depth>DEPTH_MAX {return .Corrupt}
    entries:=make([dynamic]Tree_Entry,context.temp_allocator)
    if _,e:=folder_get(w.s,address,&entries,expected,context.temp_allocator);e==.Missing && w.missing!=nil {
        append(w.missing,address)
        return .None
    } else if e!=.None {
        return e
    }
    if w.folders!=nil {append(w.folders,address)}
    for e in entries {
        if e.kind!=.Folder && w.out==nil {continue}
        path,pe:=path_join(prefix,e.name,w.allocator)
        if pe!=nil {return .Out_Of_Memory}
        if len(path)>PATH_MAX {return .Corrupt}
        if !only_holds(w.only,path,w.exclude,e.kind==.Folder) {continue}
        if e.kind==.Folder {
            t:=Totals{e.files,e.conflicts,e.size}
            files_walk(w,e.address,&t,path,depth+1) or_return
            continue
        }
        if len(w.out)>=FILES_MAX {return .Corrupt}
        if _,err:=append(w.out,File{path=path,kind=e.kind,address=e.address,size=e.size,id=e.id});err!=nil {return .Out_Of_Memory}
    }
    return .None
}

// One path that differs between two trees: a file present on neither side
// has kind and address zero.
Diff :: struct {
    path:string,
    before,after:File, // path unset; present when address is not zero
}

// A added, D removed, M changed, C in conflict.
diff_mark :: proc "contextless" (d:Diff) -> u8 {
    switch {
    case d.after.kind==.Conflict: return 'C'
    case d.before.address=={}: return 'A'
    case d.after.address=={}: return 'D'
    }
    return 'M'
}

// The files that differ from tree a to tree b, appended to out sorted by
// path, in allocator; a zero tree is an empty one. Folders of equal address
// are not read. With missing, a folder the store lacks is appended to it and
// what lies under it is left out of out.
//
// Paths are ordered by their bytes wherever Kai assumes an order (a diff, the
// stat index and its merge, a list a binary search reads): a folder's walk
// gives a/x before a-b, which that order puts after it, so the diff is sorted
// once its walk ends. A path still comes before every path under it.
tree_diff :: proc(s:^store.Store,a,b:store.Hash,out:^[dynamic]Diff,allocator:=context.allocator,missing:^[dynamic]store.Hash=nil) -> Error {
    if a==b {return .None}
    at:=len(out)
    diff_folders(s,a,b,"",0,out,allocator,missing,false) or_return
    slice.sort_by(out[at:],proc(x,y:Diff) -> bool {return x.path<y.path})
    return .None
}

// ids: a path that holds the same bytes as another file differs too.
@(private)
diff_folders :: proc(s:^store.Store,a,b:store.Hash,prefix:string,depth:int,out:^[dynamic]Diff,allocator:runtime.Allocator,missing:^[dynamic]store.Hash,ids:bool) -> Error {
    if depth>DEPTH_MAX {return .Corrupt}
    left:=make([dynamic]Tree_Entry,context.temp_allocator)
    right:=make([dynamic]Tree_Entry,context.temp_allocator)
    lacking:=false
    for side in ([2]struct{address:store.Hash,entries:^[dynamic]Tree_Entry}{{a,&left},{b,&right}}) {
        if side.address=={} {continue}
        _,e:=folder_get(s,side.address,side.entries,nil,context.temp_allocator)
        if e==.Missing && missing!=nil {
            append(missing,side.address)
            lacking=true
        } else if e!=.None {
            return e
        }
    }
    if lacking {return .None}
    i,j:=0,0
    for i<len(left) || j<len(right) {
        l,r:Tree_Entry
        switch {
        case j>=len(right) || (i<len(left) && left[i].name<right[j].name): l=left[i];i+=1
        case i>=len(left) || right[j].name<left[i].name: r=right[j];j+=1
        case: l,r=left[i],right[j];i+=1;j+=1
        }
        name:=l.address!={} ? l.name : r.name
        if l.address==r.address && l.kind==r.kind && (!ids || l.id==r.id) {continue}
        path,pe:=path_join(prefix,name,allocator)
        if pe!=nil {return .Out_Of_Memory}
        lf,rf:=l.kind==.Folder && l.address!={},r.kind==.Folder && r.address!={}
        // A file before the folder of its name: a checkout removes it first.
        if (l.address!={} && !lf) || (r.address!={} && !rf) {
            d:=Diff{path=path}
            if !lf && l.address!={} {d.before={kind=l.kind,address=l.address,size=l.size,id=l.id}}
            if !rf && r.address!={} {d.after={kind=r.kind,address=r.address,size=r.size,id=r.id}}
            append(out,d)
        }
        if lf || rf {
            diff_folders(s,lf?l.address:{},rf?r.address:{},path,depth+1,out,allocator,missing,ids) or_return
        }
    }
    return .None
}

// The entry of path in the tree root, its name in the temp allocator; zero
// when the tree holds nothing there. A folder on the way the store lacks is
// Missing.
tree_entry :: proc(s:^store.Store,root:store.Hash,path:string) -> (entry:Tree_Entry,error:Error) {
    if !path_valid(path) {return {},.Invalid_Argument}
    folder,rest:=root,path
    for depth:=0;folder!={};depth+=1 {
        if depth>DEPTH_MAX {return {},.Corrupt}
        cut:=strings.index_byte(rest,'/')
        name:=cut<0?rest:rest[:cut]
        entries:=make([dynamic]Tree_Entry,context.temp_allocator)
        folder_get(s,folder,&entries,nil,context.temp_allocator) or_return
        found:=-1
        for e,i in entries {
            if e.name==name {found=i;break}
        }
        switch {
        case found<0: return {},.None
        case cut<0: return entries[found],.None
        case entries[found].kind!=.Folder: return {},.None
        }
        folder,rest=entries[found].address,rest[cut+1:]
    }
    return {},.None
}

// Whether a path can be written under any folder of any system: relative,
// with forward slashes, no empty, . or .. part, no part a system or another
// program reserves.
path_valid :: proc(path:string) -> bool {
    if path=="" || len(path)>PATH_MAX {return false}
    start:=0
    for i in 0..=len(path) {
        if i<len(path) && path[i]!='/' {continue}
        if !part_valid(path[start:i]) {return false}
        start=i+1
    }
    return true
}

// What no tree names, at any depth and in any case: whoever wrote it to a disk
// would change what another program runs there, as .git/hooks does. git~1 is
// .git by the short names of Windows.
@(private) RESERVED_PARTS :: [?]string{".git","git~1",STATE_FOLDER,STATE_FOLDER+"-part",".hg",".svn",".jj"}

part_valid :: proc(part:string) -> bool {
    if part=="" || part=="." || part==".." || len(part)>NAME_BYTES_MAX {return false}
    for reserved in RESERVED_PARTS {
        if len(part)==len(reserved) && strings.equal_fold(part,reserved) {return false}
    }
    for c in transmute([]u8)part {
        switch c {
        case 0..<0x20,0x7f,'/','\\',':','*','?','"','<','>','|': return false
        }
    }
    last:=part[len(part)-1]
    if last=='.' || last==' ' {return false}
    // A device of Windows, also with an extension: CON, PRN, AUX, NUL, COM1-9, LPT1-9.
    stem:=part
    if dot:=strings.index_byte(part,'.');dot>=0 {stem=part[:dot]}
    stem=strings.trim_right(stem," ")
    upper:[4]u8
    if len(stem)==3 || len(stem)==4 {
        for c,i in transmute([]u8)stem {upper[i]=c>='a' && c<='z'?c-'a'+'A':c}
        word:=string(upper[:len(stem)])
        switch word[:3] {
        case "CON","PRN","AUX","NUL": if len(word)==3 {return false}
        case "COM","LPT": if len(word)==4 && word[3]>='1' && word[3]<='9' {return false}
        }
    }
    return true
}

// prefix/name, or name when prefix is empty.
@(private)
path_join :: proc(prefix,name:string,allocator:=context.temp_allocator) -> (path:string,error:runtime.Allocator_Error) #optional_allocator_error {
    if prefix=="" {return strings.clone(name,allocator)}
    return strings.concatenate({prefix,"/",name},allocator)
}

// Gives files the id each path had in was, both sorted by path. moved: a path
// came or went, so files_identify has to say which file is which.
@(private)
files_carry :: proc(files,was:[]File) -> (moved:bool) {
    at:=0
    for &f in files {
        for at<len(was) && was[at].path<f.path {
            at+=1
            moved=true
        }
        if at<len(was) && was[at].path==f.path {
            f.id=was[at].id
            at+=1
        } else {
            moved=true
        }
    }
    return moved || at<len(was)
}

@(private) RENAME_FILES_MAX :: 128     // of each side compared by what they share, past those of the same bytes
@(private) RENAME_TEXT_MAX :: 256<<10  // bytes of a file compared line by line
@(private) RENAME_CHUNKS_MAX :: 1<<14  // of a file compared chunk by chunk

// Says which file is each of files that files_carry left with no id. gone:
// files that were there, those with an id of files left out, in the order they
// are preferred; parent: the tree the commit stands on, sorted by path. A path
// that parent holds, and whose file is nowhere else, is that file again, so
// what a commit did and took back leaves nothing. Then a file is the one gone
// of the same bytes, one of its name first, else the one it shares the most
// with, half of the larger of both at least: chunks, or lines when both are
// short texts. The rest are new. kinds: the disk keeps no executable bit, so
// a file renamed keeps the one it had.
@(private)
files_identify :: proc(s:^store.Store,files,gone,parent:[]File,kinds:bool) -> Error {
    used,known:=make(map[File_Id]struct{},context.temp_allocator),make(map[File_Id]struct{},context.temp_allocator)
    for f in files {if f.id!={} {used[f.id]={}}}
    for p in parent {known[p.id]={}}
    for &f in files {
        if f.id in known {continue}
        at,found:=slice.binary_search_by(parent,f.path,proc(p:File,path:string) -> slice.Ordering {return slice.cmp(p.path,path)})
        if !found || parent[at].id in used {continue}
        delete_key(&used,f.id)
        f.id=parent[at].id
        used[f.id]={}
    }
    take :: proc(f:^File,g:File,used:^map[File_Id]struct{},kinds:bool) {
        f.id=g.id
        used[g.id]={}
        if kinds && g.kind!=.Conflict {f.kind=g.kind}
    }
    name_of :: proc(path:string) -> string {return path[strings.last_index_byte(path,'/')+1:]}
    same:=make(map[store.Hash][dynamic]File,context.temp_allocator)
    for g in gone {
        if g.id in used || g.size==0 {continue}
        list:=same[g.address] or_else make([dynamic]File,context.temp_allocator)
        if _,e:=append(&list,g);e!=nil {return .Out_Of_Memory}
        same[g.address]=list
    }
    for named in ([2]bool{true,false}) {
        for &f in files {
            if f.id!={} {continue}
            for g in same[f.address] {
                if g.id in used || named && name_of(g.path)!=name_of(f.path) {continue}
                take(&f,g,&used,kinds)
                break
            }
        }
    }
    Side :: struct {file:File,at:int,chunks,lines:[]Piece}
    fresh,left:=make([dynamic]Side,context.temp_allocator),make([dynamic]Side,context.temp_allocator)
    for f,i in files {
        if f.id=={} && f.size>0 && len(fresh)<RENAME_FILES_MAX {append(&fresh,Side{file=f,at=i})}
    }
    if len(fresh)>0 {
        listed:=make(map[File_Id]struct{},context.temp_allocator)
        for g in gone {
            if g.id in used || g.id in listed || g.size==0 || len(left)==RENAME_FILES_MAX {continue}
            listed[g.id]={}
            append(&left,Side{file=g})
        }
    }
    if len(left)>0 {
        for list in ([2][]Side{fresh[:],left[:]}) {
            for &x in list {x.chunks,x.lines=file_pieces(s,x.file)}
        }
    }
    Pair :: struct {fresh,left:int,shared:f64,named:bool}
    pairs:=make([dynamic]Pair,context.temp_allocator)
    for a,i in fresh {
        for b,j in left {
            larger,smaller:=max(a.file.size,b.file.size),min(a.file.size,b.file.size)
            if smaller*2<larger {continue}
            shared:=max(pieces_shared(a.chunks,b.chunks),pieces_shared(a.lines,b.lines))
            if shared*2<larger {continue}
            if _,e:=append(&pairs,Pair{i,j,f64(shared)/f64(larger),name_of(a.file.path)==name_of(b.file.path)});e!=nil {return .Out_Of_Memory}
        }
    }
    slice.sort_by(pairs[:],proc(a,b:Pair) -> bool {
        if a.shared!=b.shared {return a.shared>b.shared}
        if a.named!=b.named {return a.named}
        return a.fresh<b.fresh || a.fresh==b.fresh && a.left<b.left
    })
    for p in pairs {
        f,g:=&files[fresh[p.fresh].at],left[p.left].file
        if f.id=={} && g.id not_in used {take(f,g,&used,kinds)}
    }
    for &f in files {
        for f.id=={} {f.id=random_id(File_Id)}
    }
    return .None
}

// A chunk or a line of a file, to tell what two files share.
@(private)
Piece :: struct {
    hash:u64,
    size:u64, // bytes
}

// The chunks of a file and, of a short text, its lines, each sorted by hash;
// none of what the store does not hold whole or a bound leaves out.
@(private)
file_pieces :: proc(s:^store.Store,f:File) -> (chunks,lines:[]Piece) {
    leaves :: proc(s:^store.Store,address:store.Hash,depth:int,out:^[dynamic]Piece) -> bool {
        scratch,made:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
        if made!=nil || depth>store.NODE_LEVEL_MAX {return false}
        bytes,e:=store.chunk_read(s,address,scratch)
        if e!=.None {return false}
        n,ne:=store.node_parse(bytes)
        if ne!=.None || len(out)+len(n.entries)>RENAME_CHUNKS_MAX {return false}
        for x in n.entries {
            if n.level>0 {
                if !leaves(s,x.address,depth+1,out) {return false}
                continue
            }
            x:=x
            piece:=Piece{size=x.size}
            copy(mem.ptr_to_bytes(&piece.hash),x.address[:])
            if _,ae:=append(out,piece);ae!=nil {return false}
        }
        return true
    }
    by_hash :: proc(a,b:Piece) -> bool {return a.hash<b.hash || a.hash==b.hash && a.size<b.size}
    all:=make([dynamic]Piece,context.temp_allocator)
    if leaves(s,f.address,0,&all) {chunks=all[:]}
    slice.sort_by(chunks,by_hash)
    if f.size>RENAME_TEXT_MAX {return}
    bytes,e:=file_bytes(s,f.address,context.temp_allocator,RENAME_TEXT_MAX)
    if e!=.None || binary(bytes) {return}
    text:=make([dynamic]Piece,context.temp_allocator)
    rest:=string(bytes)
    for line in strings.split_after_iterator(&rest,"\n") {
        if _,ae:=append(&text,Piece{hash.fnv64a(transmute([]u8)line),u64(len(line))});ae!=nil {return}
    }
    lines=text[:]
    slice.sort_by(lines,by_hash)
    return
}

// The bytes of the pieces a and b both have, each counted as often as both do.
@(private)
pieces_shared :: proc(a,b:[]Piece) -> (shared:u64) {
    i,j:=0,0
    for i<len(a) && j<len(b) {
        switch {
        case a[i]==b[j]:
            shared+=a[i].size
            i+=1
            j+=1
        case a[i].hash<b[j].hash || a[i].hash==b[j].hash && a[i].size<b[j].size: i+=1
        case: j+=1
        }
    }
    return
}
