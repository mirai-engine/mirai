package kai

import "core:slice"
import "core:strings"
import "kai:std/diff"
import "kai:store"

// A conflict is a value, never a state that blocks work: the terms of a merge
// that did not resolve, alternating side0, base0, side1, base1, ..., side_n,
// as Jujutsu keeps them. A base that equals a side cancels with it, so the
// stored terms are always simplified, and a conflict that comes down to one
// side is that side, never stored. A conflict inside the terms of a merge is
// flattened into them, so rebasing composes conflicts without losing one. An
// absent term (a file one side does not have) is all zero. Sides that renamed
// a file apart, or one that renamed it and one that deleted it, conflict on
// where it is too: the conflict is at the path of the first, and a term from
// another path says which.
//
// A term is stored as {address, size: u64, kind: u8, path_len: u16, path}.

Term :: struct {
    address:store.Hash,
    size:u64,
    kind:Entry_Kind, // File, Executable or Folder
    path:string,     // empty: the one the conflict is at
}

@(private) TERM_BYTES :: size_of(store.Hash)+size_of(u64)+size_of(Entry_Kind)+size_of(u16le)

Conflict_Head :: struct #packed {
    magic:u32,
    sides:u8,
    reserved:u8,
}

// A merge of values: adds are the sides, removes the bases between them;
// len(adds)==len(removes)+1.
Terms :: struct($T:typeid) {
    adds:[dynamic]T,
    removes:[dynamic]T,
}

terms_make :: proc($T:typeid,allocator:=context.allocator) -> Terms(T) {
    return {adds=make([dynamic]T,allocator),removes=make([dynamic]T,allocator)}
}

terms_destroy :: proc(t:^Terms($T)) {
    delete(t.adds)
    delete(t.removes)
}

// Cancels each base that equals a side.
terms_simplify :: proc(t:^Terms($T)) {
    for j:=0;j<len(t.removes); {
        found:=-1
        for a,i in t.adds {
            if a==t.removes[j] {found=i;break}
        }
        if found<0 {j+=1;continue}
        ordered_remove(&t.adds,found)
        ordered_remove(&t.removes,j)
    }
}

// The one value the terms come down to: one side, or sides that all made
// the same commit.
terms_resolved :: proc(t:^Terms($T)) -> (value:T,resolved:bool) {
    if len(t.adds)==0 {return}
    for a in t.adds[1:] {
        if a!=t.adds[0] {return}
    }
    return t.adds[0],true
}

conflict_encode :: proc(adds,removes:[]Term,allocator:=context.allocator) -> (bytes:[]u8,error:Error) {
    if len(adds)<2 || len(adds)>CONFLICT_SIDES_MAX || len(removes)!=len(adds)-1 {return nil,.Invalid_Argument}
    w:=writer_make(allocator)
    write_value(&w,Conflict_Head{magic=KAI_MAGIC,sides=u8(len(adds))})
    write_term :: proc(w:^Writer,term:Term) {
        write_value(w,term.address)
        write_value(w,term.size)
        write_value(w,term.kind)
        write_sized(w,term.path)
    }
    for a,i in adds {
        write_term(&w,a)
        if i<len(removes) {write_term(&w,removes[i])}
    }
    if w.failed {return nil,.Out_Of_Memory}
    return w.data[:],.None
}

// The terms of the bytes of a conflict, their paths into bytes, checked: its sides, every term, and
// that it is simplified, so the same conflict always has one address.
conflict_decode :: proc(bytes:[]u8,t:^Terms(Term)) -> Error {
    clear(&t.adds)
    clear(&t.removes)
    r:=Reader{data=bytes}
    head:=read_value(&r,Conflict_Head)
    if r.short || head.magic!=KAI_MAGIC || head.reserved!=0 {return .Corrupt}
    if head.sides<2 || head.sides>CONFLICT_SIDES_MAX {return .Corrupt}
    count:=2*int(head.sides)-1
    if !count_fits(&r,u64(count),TERM_BYTES) {return .Corrupt}
    empty:=empty_address()
    for k in 0..<count {
        term:=Term{address=read_value(&r,store.Hash),size=read_value(&r,u64),kind=read_value(&r,Entry_Kind),path=read_sized(&r)}
        if r.short || !term_valid(term,empty) {return .Corrupt}
        _,e:=append(k%2==0?&t.adds:&t.removes,term)
        if e!=nil {return .Out_Of_Memory}
    }
    if r.at!=len(bytes) {return .Corrupt}
    before:=len(t.adds)
    terms_simplify(t)
    if len(t.adds)!=before {return .Corrupt}
    if _,resolved:=terms_resolved(t);resolved {return .Corrupt}
    return .None
}

@(private)
term_valid :: proc(term:Term,empty:store.Hash) -> bool {
    if term.address=={} {return term=={}}
    if term.path!="" && !path_valid(term.path) {return false}
    switch term.kind {
    case .File,.Executable: return term.size>0 || term.address==empty
    case .Folder: return true
    case .Conflict: return false
    }
    return false
}

conflict_put :: proc(s:^store.Store,t:^Terms(Term)) -> (entry:Tree_Entry,error:Error) {
    bytes:=conflict_encode(t.adds[:],t.removes[:],context.temp_allocator) or_return
    entry.kind,entry.files,entry.conflicts=.Conflict,1,1
    entry.address=object_put(s,.Conflict,bytes) or_return
    return
}

conflict_get :: proc(s:^store.Store,address:store.Hash,t:^Terms(Term)) -> Error {
    bytes:=object_get(s,address,.Conflict,context.temp_allocator) or_return
    return conflict_decode(bytes,t)
}

@(private)
term_of :: proc "contextless" (e:Tree_Entry) -> Term {
    return {address=e.address,size=e.kind==.Folder?0:e.size,kind=e.kind}
}

// What merges trees: the store, the drivers asked for files, in order before
// the built-in ones, and the bytes above which no driver reads a file.
Merger :: struct {
    s:^store.Store,
    drivers:[]Driver,
    bytes_max:int, // 0: DRIVER_BYTES_MAX
}

DRIVER_BYTES_MAX :: 64<<20

// Merges the trees adds and removes alternate: the root of the result, whose
// totals say how many conflicts it holds. A zero address is an empty tree. A
// file that one of two sides renamed is merged where it went (merge_renamed).
tree_merge :: proc(m:^Merger,adds,removes:[]store.Hash) -> (root:store.Hash,error:Error) {
    if len(adds)!=len(removes)+1 || len(adds)>CONFLICT_SIDES_MAX {return {},.Invalid_Argument}
    if len(adds)==2 {
        renamed:=merge_renamed(m,removes[0],{adds[0],adds[1]}) or_return
        if renamed!={} {return renamed,.None}
    }
    return merge_paths(m,adds,removes)
}

// Merges trees path by path.
@(private)
merge_paths :: proc(m:^Merger,adds,removes:[]store.Hash) -> (root:store.Hash,error:Error) {
    t:=terms_make(Term,context.temp_allocator)
    for a in adds {append(&t.adds,Term{address=a,kind=a=={}?.File:.Folder})}
    for r in removes {append(&t.removes,Term{address=r,kind=r=={}?.File:.Folder})}
    entry,present:=merge_terms(m,&t,"",0) or_return
    if !present {return tree_empty(m.s)}
    if entry.kind!=.Folder {return {},.Corrupt}
    return entry.address,.None
}

// The tree of base, ours and theirs merged.
tree_merge3 :: proc(m:^Merger,base,ours,theirs:store.Hash) -> (root:store.Hash,error:Error) {
    return tree_merge(m,{ours,theirs},{base})
}

// The tree of a commit rebased from its parent's tree onto another: onto
// plus what the commit did to from.
tree_rebase :: proc(m:^Merger,tree,from,onto:store.Hash) -> (root:store.Hash,error:Error) {
    if from==onto {return tree,.None}
    return tree_merge(m,{onto,tree},{from})
}

// A file of the base of a merge, by its id: where each side has it, or that a
// side deleted it.
@(private)
Merge_File :: struct {
    base:File,
    sides:[2]File,    // address zero: deleted
    moved,changed:[2]bool,
}

@(private) MERGE_CLASHES_MAX :: 8

// Merges two sides of a tree where one renamed a file the other touched: each
// such file is taken out of the three trees, the rest merges path by path,
// and it is put back merged where it was renamed to. Zero when there is none,
// so the paths alone say it all; also when the store lacks a folder that
// would tell. A file whose new path the rest of the merge took is left to its
// paths, which lose no side of it.
@(private)
merge_renamed :: proc(m:^Merger,base:store.Hash,sides:[2]store.Hash) -> (root:store.Hash,error:Error) {
    if base=={} || sides[0]=={} || sides[1]=={} || sides[0]==sides[1] || sides[0]==base || sides[1]==base {return}
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    diffs:[2][dynamic]Diff
    files:=make(map[File_Id]Merge_File,context.temp_allocator)
    for side,k in sides {
        diffs[k]=make([dynamic]Diff,context.temp_allocator)
        diff_folders(m.s,base,side,"",0,&diffs[k],context.temp_allocator,&missing,true) or_return
        if len(missing)>0 {return}
        for d in diffs[k] {
            if d.before.address=={} {continue}
            f:=files[d.before.id] or_else Merge_File{base=d.before}
            f.base.path=d.path
            f.changed[k]=true
            files[d.before.id]=f
        }
    }
    // Where each side has a file: at its path in the base unless its diff says so.
    born:=make(map[File_Id]string,context.temp_allocator)
    twice:=false // an id the base lacks is at two paths
    for k in 0..<2 {
        for d in diffs[k] {
            if d.after.address=={} {continue}
            f,known:=&files[d.after.id]
            if !known {
                at,seen:=born[d.after.id]
                twice|=seen && at!=d.path
                born[d.after.id]=d.path
                continue
            }
            f.changed[k]=true
            f.sides[k]=d.after
            f.sides[k].path=d.path
            f.moved[k]=d.path!=f.base.path
        }
    }
    list:=make([dynamic]Merge_File,context.temp_allocator)
    for _,&f in files {
        for k in 0..<2 {
            if !f.changed[k] {f.sides[k]=f.base}
        }
        if f.changed[0] && f.changed[1] && (f.moved[0] || f.moved[1]) {
            if _,e:=append(&list,f);e!=nil {return {},.Out_Of_Memory}
        }
    }
    if len(list)==0 && !twice {return}
    slice.sort_by(list[:],proc(a,b:Merge_File) -> bool {return a.base.path<b.base.path})
    whole:[3][dynamic]File
    for tree,k in ([3]store.Hash{sides[0],sides[1],base}) {
        whole[k]=make([dynamic]File,context.temp_allocator)
        tree_files(m.s,tree,&whole[k],context.temp_allocator,missing=&missing) or_return
        if len(missing)>0 {return}
        // An id two files of a tree have says nothing of either.
        seen:=make(map[File_Id]struct{},len(whole[k]),context.temp_allocator)
        for f in whole[k] {
            if f.id in seen {
                for x,i in list {
                    if x.base.id==f.id {ordered_remove(&list,i);break}
                }
                twice=true
            }
            seen[f.id]={}
        }
    }
    apart:=make(map[File_Id]struct{},context.temp_allocator)
    for round:=0;;round+=1 {
        if round==MERGE_CLASHES_MAX {clear(&list)}
        clear(&apart)
        for f in list {apart[f.base.id]={}}
        rest:[3]store.Hash
        kept:=make([dynamic]File,context.temp_allocator)
        for files,k in whole {
            clear(&kept)
            for f in files {
                if f.id not_in apart {append(&kept,f)}
            }
            rest[k]=tree_build(m.s,sorted_files(kept[:])) or_return
        }
        merged:=merge_paths(m,rest[:2],rest[2:]) or_return
        clear(&kept)
        tree_files(m.s,merged,&kept,context.temp_allocator) or_return
        placed:=make(map[string]int,context.temp_allocator) // of list, by the path it was merged at
        for &f,i in list {
            t:=terms_make(Term,context.temp_allocator)
            append(&t.adds,term_at(f.sides[0]),term_at(f.sides[1]))
            append(&t.removes,term_at(f.base))
            entry,path,present:=merge_moved(m,&t) or_return
            if !present {continue}
            placed[path]=i
            append(&kept,File{path=path,kind=entry.kind,address=entry.address,size=entry.size,id=f.base.id})
        }
        built:=sorted_files(kept[:])
        clash:[2]string
        taken:=-1
        for i in 1..<len(built) {
            if built[i-1].path==built[i].path {taken=placed[built[i].path] or_else -1;break}
        }
        if taken<0 {
            tree,e:=tree_build(m.s,built,nil,&clash)
            if e!=.Invalid_Argument {return tree,e}
            for path in clash {
                if i,ours:=placed[path];ours {taken=i}
            }
            if taken<0 {return {},e}
        }
        ordered_remove(&list,taken)
    }
}

@(private)
sorted_files :: proc(files:[]File) -> []File {
    slice.sort_by(files,proc(a,b:File) -> bool {return a.path<b.path})
    return files
}

@(private)
term_at :: proc "contextless" (f:File) -> Term {
    if f.address=={} {return {}}
    return {address=f.address,size=f.kind==.Conflict?0:f.size,kind=f.kind,path=f.path}
}

// Merges the terms of a file that is not at one path in all of them, each
// with the path it is at: where it is merges as a value of its own, and what
// it holds as at any path. path: where the result goes.
@(private)
merge_moved :: proc(m:^Merger,t:^Terms(Term)) -> (entry:Tree_Entry,path:string,present:bool,error:Error) {
    flatten(m.s,t) or_return
    terms_simplify(t)
    if value,resolved:=terms_resolved(t);resolved {
        entry,present=term_entry(m.s,value) or_return
        return entry,value.path,present,.None
    }
    paths:=terms_make(string,context.temp_allocator)
    for a in t.adds {append(&paths.adds,a.path)}
    for r in t.removes {append(&paths.removes,r.path)}
    terms_simplify(&paths)
    settled:bool
    path,settled=terms_resolved(&paths)
    settled&=path!=""
    if !settled {
        for a in t.adds {
            if a.address!={} {path=a.path;break}
        }
    }
    for list in ([2][]Term{t.adds[:],t.removes[:]}) {
        for &term in list {
            if settled || term.path==path {term.path=""}
        }
    }
    entry,present=merge_terms(m,t,path,0) or_return
    return
}

// Merges the terms of one path: its entry, without a name, and whether there
// is one. Terms that disagree on where the file is stay a conflict, whatever
// they hold.
@(private)
merge_terms :: proc(m:^Merger,t:^Terms(Term),path:string,depth:int) -> (entry:Tree_Entry,present:bool,error:Error) {
    if depth>DEPTH_MAX {return {},false,.Too_Large}
    // Asked before the conflicts among them are opened: sides that hold the same one agree.
    terms_simplify(t)
    if value,resolved:=terms_resolved(t);resolved {return term_entry(m.s,value)}
    flatten(m.s,t) or_return
    terms_simplify(t)
    if value,resolved:=terms_resolved(t);resolved {return term_entry(m.s,value)}
    if len(t.adds)>CONFLICT_SIDES_MAX {return {},false,.Too_Large}
    folders,files:=0,0
    placed:=true
    for list in ([2][]Term{t.adds[:],t.removes[:]}) {
        for term in list {
            if term.address=={} {continue}
            placed&=term.path==""
            switch term.kind {
            case .Folder: folders+=1
            case .File,.Executable,.Conflict: files+=1
            }
        }
    }
    if folders>0 && files==0 {return merge_folders(m,t,path,depth)}
    if placed && folders==0 && len(t.adds)==2 && t.adds[0].address!={} && t.adds[1].address!={} {
        // Two sides of a file, the base absent when both added it: a driver may merge them.
        merged:=make([dynamic]u8,context.temp_allocator)
        result,kind:=merge_file(m,t,path,&merged)
        if result==.Resolved {
            address,e:=store.put(m.s,merged[:])
            if e!=.None {return {},false,store_error(e)}
            return {kind=kind,address=address,size=u64(len(merged)),files=1},true,.None
        }
    }
    entry=conflict_put(m.s,t) or_return
    return entry,true,.None
}

// Replaces each term that is a conflict by its own terms, in place: a side's
// sides are sides, a base's sides are bases. One at a path gives it to those
// of its terms that say none.
@(private)
flatten :: proc(s:^store.Store,t:^Terms(Term)) -> Error {
    has:=false
    for list in ([2][]Term{t.adds[:],t.removes[:]}) {
        for term in list {if term.kind==.Conflict {has=true}}
    }
    if !has {return .None}
    out:=terms_make(Term,context.temp_allocator)
    inner:=terms_make(Term,context.temp_allocator)
    open :: proc(s:^store.Store,c:Term,inner:^Terms(Term)) -> Error {
        conflict_get(s,c.address,inner) or_return
        for list in ([2][]Term{inner.adds[:],inner.removes[:]}) {
            for &term in list {if term.address!={} && term.path=="" {term.path=c.path}}
        }
        return .None
    }
    for a,i in t.adds {
        if a.kind==.Conflict {
            open(s,a,&inner) or_return
            append(&out.adds,..inner.adds[:])
            append(&out.removes,..inner.removes[:])
        } else {
            append(&out.adds,a)
        }
        if i>=len(t.removes) {continue}
        r:=t.removes[i]
        if r.kind==.Conflict {
            open(s,r,&inner) or_return
            append(&out.removes,..inner.adds[:])
            append(&out.adds,..inner.removes[:])
        } else {
            append(&out.removes,r)
        }
    }
    if len(out.adds)!=len(out.removes)+1 || len(out.adds)>4*CONFLICT_SIDES_MAX {return .Too_Large}
    clear(&t.adds)
    clear(&t.removes)
    append(&t.adds,..out.adds[:])
    append(&t.removes,..out.removes[:])
    return .None
}

// The entry of one term: a folder's totals are read from its meta.
@(private)
term_entry :: proc(s:^store.Store,term:Term) -> (entry:Tree_Entry,present:bool,error:Error) {
    if term.address=={} {return {},false,.None}
    entry={kind=term.kind,address=term.address,size=term.size,files=1,conflicts=term.kind==.Conflict?1:0}
    if term.kind==.Folder {
        totals:=tree_totals(s,term.address) or_return
        if totals.files==0 {return {},false,.None}
        entry.files,entry.conflicts,entry.size=totals.files,totals.conflicts,totals.size
    }
    return entry,true,.None
}

// Merges folders name by name; an absent folder is an empty one, and a folder
// left empty is absent. Which file a path holds merges as a value of its own;
// where the sides disagree it is the first one's.
@(private)
merge_folders :: proc(m:^Merger,t:^Terms(Term),path:string,depth:int) -> (entry:Tree_Entry,present:bool,error:Error) {
    sides:=len(t.adds)+len(t.removes)
    lists:=make([][dynamic]Tree_Entry,sides,context.temp_allocator)
    for k in 0..<sides {
        term:=k%2==0 ? t.adds[k/2] : t.removes[k/2]
        lists[k]=make([dynamic]Tree_Entry,context.temp_allocator)
        if term.address!={} {folder_get(m.s,term.address,&lists[k],nil,context.temp_allocator) or_return}
    }
    at:=make([]int,sides,context.temp_allocator)
    items:=make([dynamic]Tree_Entry,context.temp_allocator)
    child:=terms_make(Term,context.temp_allocator)
    ids:=terms_make(File_Id,context.temp_allocator)
    for {
        // The smallest name not yet merged.
        name:string
        found:=false
        for k in 0..<sides {
            if at[k]<len(lists[k]) && (!found || lists[k][at[k]].name<name) {name,found=lists[k][at[k]].name,true}
        }
        if !found {break}
        clear(&child.adds)
        clear(&child.removes)
        clear(&ids.adds)
        clear(&ids.removes)
        for k in 0..<sides {
            term:Term
            id:File_Id
            if at[k]<len(lists[k]) && lists[k][at[k]].name==name {
                term,id=term_of(lists[k][at[k]]),lists[k][at[k]].id
                at[k]+=1
            }
            append(k%2==0?&child.adds:&child.removes,term)
            append(k%2==0?&ids.adds:&ids.removes,id)
        }
        child_path:=path_join(path,name)
        e,here:=merge_terms(m,&child,child_path,depth+1) or_return
        if !here {continue}
        e.name=name
        if e.kind!=.Folder {e.id=ids_settled(&ids)}
        append(&items,e)
    }
    if len(items)==0 {return {},false,.None}
    entry=folder_put(m.s,items[:]) or_return
    return entry,true,.None
}

// The id of the file that merged from terms of these ids, zero where a side
// has none.
@(private)
ids_settled :: proc(t:^Terms(File_Id)) -> File_Id {
    first:File_Id
    for list in ([2][]File_Id{t.adds[:],t.removes[:]}) {
        for id in list {if first=={} {first=id}}
    }
    terms_simplify(t)
    id,resolved:=terms_resolved(t)
    return resolved && id!={} ? id : first
}

// Asks the drivers to merge a file of two sides and one base: the result and
// its kind.
@(private)
merge_file :: proc(m:^Merger,t:^Terms(Term),path:string,out:^[dynamic]u8) -> (result:Driver_Result,kind:Entry_Kind) {
    base,ours,theirs:=t.removes[0],t.adds[0],t.adds[1]
    if ours.address=={} || theirs.address=={} {return .Unsupported,.File}
    // The executable bit merges as a value of its own.
    kind=ours.kind
    if ours.kind!=theirs.kind {
        if base.address!={} && base.kind==ours.kind {kind=theirs.kind} else if base.address=={} || base.kind!=theirs.kind {return .Conflicted,.File}
    }
    limit:=m.bytes_max>0 ? m.bytes_max : DRIVER_BYTES_MAX
    if ours.size>u64(limit) || theirs.size>u64(limit) || base.size>u64(limit) {return .Unsupported,kind}
    input:=Driver_Input{path=path,has_base=base.address!={}}
    e:Error
    if input.has_base {
        if input.base,e=file_bytes(m.s,base.address,context.temp_allocator);e!=.None {return .Error,kind}
    }
    if input.ours,e=file_bytes(m.s,ours.address,context.temp_allocator);e!=.None {return .Error,kind}
    if input.theirs,e=file_bytes(m.s,theirs.address,context.temp_allocator);e!=.None {return .Error,kind}
    result=drivers_merge(m.drivers,&input,out)
    return
}

// The bytes of the file object at address, whole; Too_Large past limit bytes, read from the
// object itself before anything is allocated.
file_bytes :: proc(s:^store.Store,address:store.Hash,allocator:=context.allocator,limit:=i64(max(int)/2)) -> (bytes:[]u8,error:Error) {
    o,open:=store.object_open(s,address)
    if open!=.None {return nil,store_error(open)}
    defer store.object_close(&o)
    size:=store.object_size(&o)
    if size>u64(limit) {return nil,.Too_Large}
    made,made_error:=make([]u8,int(size),allocator)
    if made_error!=nil {return nil,.Out_Of_Memory}
    if e:=store.object_read(&o,0,made);e!=.None {
        delete(made,allocator)
        return nil,store_error(e)
    }
    return made,.None
}

// The conflict at address as the file at edited, saved over what a checkout
// wrote for it, leaves it: zero when the file holds no more marker lines than
// a side, or is one, so it resolves it. Else a conflict of the sides the file still
// shows; where they no longer make one, or no driver reads a file that large,
// of the file itself and theirs.
@(private)
conflict_edited :: proc(m:^Merger,address,edited:store.Hash,size:u64) -> (left:store.Hash,error:Error) {
    t:=terms_make(Term,context.temp_allocator)
    conflict_get(m.s,address,&t) or_return
    if len(t.adds)!=2 {return}
    limit:=u64(m.bytes_max>0 ? m.bytes_max : DRIVER_BYTES_MAX)
    // No driver wrote a marker for these.
    if t.removes[0].size>limit {return}
    for a in t.adds {
        if a.address=={} || a.address==edited || a.kind==.Folder || a.size>limit {return}
    }
    marks:=file_marks(m.s,edited) or_return
    if marks==0 {return}
    for a in t.adds {
        least:=file_marks(m.s,a.address) or_return
        if least>=marks {return}
    }
    shown:=terms_make(Term,context.temp_allocator)
    whole:=size>limit
    if !whole {
        texts:[diff.Text]string
        for term,side in ([diff.Text]Term{.Ours=t.adds[0],.Base=t.removes[0],.Theirs=t.adds[1]}) {
            if term.address!={} && term.kind!=.Folder {texts[side]=string(file_bytes(m.s,term.address,context.temp_allocator) or_return)}
        }
        separator:=text_separator(texts) or_return
        sides,shows:=text_sides(string(file_bytes(m.s,edited,context.temp_allocator) or_return),separator) or_return
        if shows {
            for term,side in ([diff.Text]Term{.Ours=t.adds[0],.Base=t.removes[0],.Theirs=t.adds[1]}) {
                if term.address=={} && sides[side]=="" {
                    append(&shown.removes,term)
                    continue
                }
                put,e:=store.put(m.s,transmute([]u8)sides[side])
                if e!=.None {return {},store_error(e)}
                append(side==.Base?&shown.removes:&shown.adds,Term{address=put,size=u64(len(sides[side])),kind=term.kind,path=term.path})
            }
            terms_simplify(&shown)
            _,whole=terms_resolved(&shown)
        } else {
            whole=true
        }
    }
    if whole {
        shown=t
        shown.adds[0]=Term{address=edited,size=size,kind=t.adds[0].kind,path=t.adds[0].path}
        terms_simplify(&shown)
        if _,same:=terms_resolved(&shown);same {return}
    }
    entry:=conflict_put(m.s,&shown) or_return
    return entry.address,.None
}

// What a checkout writes at the path of a conflict: the partial result of the
// driver that judged it for two sides of files (text with markers, a document
// with its conflicts as ours had them), else the first side present that is a
// file. Nothing when no side is a file.
conflict_materialize :: proc(m:^Merger,address:store.Hash,path:string,out:^[dynamic]u8) -> (kind:Entry_Kind,written:bool,error:Error) {
    t:=terms_make(Term,context.temp_allocator)
    conflict_get(m.s,address,&t) or_return
    clear(out)
    if len(t.adds)==2 {
        all_files:=true
        for list in ([2][]Term{t.adds[:],t.removes[:]}) {
            for term in list {if term.address!={} && term.kind==.Folder {all_files=false}}
        }
        if all_files && t.adds[0].address!={} && t.adds[1].address!={} {
            result,k:=merge_file(m,&t,path,out)
            if result==.Resolved || result==.Conflicted {return k,true,.None}
            clear(out)
        }
    }
    for a in t.adds {
        if a.address=={} || a.kind==.Folder {continue}
        bytes:=file_bytes(m.s,a.address,context.temp_allocator) or_return
        if _,e:=append(out,..bytes);e!=nil {return .File,false,.Out_Of_Memory}
        return a.kind,true,.None
    }
    return .File,false,.None
}
