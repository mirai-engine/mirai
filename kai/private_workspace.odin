package kai

import "mirai:store"

// An explicit private rule can share a file such as .env that a new
// project's default .kaiignore already excludes. Structural exclusions
// (including .kai, other checkouts and links) always win.
workspace_private_files :: proc(w:^Workspace,rules:^Private_Rules,hash:=false) -> (files:[]File,error:Error) {
    if len(rules.rules)==0 {return}
    a:=context.temp_allocator
    structural:=Ignore{checkouts=w.options.checkouts}
    found:=make([dynamic]Found,a)
    folder_scan(w,&structural,"",0,&found,nil) or_return
    selected:=make([dynamic]^Found,a)
    for &f in found {
        if private_match(rules,f.path) {
            if _,e:=append(&selected,&f);e!=nil {return nil,.Out_Of_Memory}
        }
    }
    if hash {hash_files(w,selected[:])}
    files=make([]File,len(selected),a)
    for f,i in selected {
        if f.error!=.None {return nil,f.error}
        if f.racy {return nil,.Busy}
        files[i]={path=f.path,kind=f.executable?.Executable:.File,address=f.address,size=f.size}
    }
    return sorted_files(files),.None
}

// Never let a remote overlay choose a public destination, write through
// a link, or change the workspace's public index or conflict records.
workspace_private_apply :: proc(w:^Workspace,rules:^Private_Rules,before,after:store.Hash,changed:^[dynamic]string) -> (conflicts:[dynamic]Materialized,error:Error) {
    a:=context.temp_allocator
    diffs:=make([dynamic]Diff,a)
    tree_diff(w.repo.s,before,after,&diffs,a) or_return
    if len(diffs)==0 {return}
    conflicts=make([dynamic]Materialized,a)
    structural:=Ignore{checkouts=w.options.checkouts}
    for d in diffs {
        _,_,blocked:=ignore_path(&structural,d.path)
        if blocked || !private_match(rules,d.path) {return nil,.Blocked}
        kind,here:=checkout_safe(w,d.path) or_return
        if here && kind!=.Regular {return nil,.Blocked}
    }
    buffer,e:=new(Write_Buffer,a)
    if e!=nil {return nil,.Out_Of_Memory}
    content:=make([dynamic]u8,a)
    for d in diffs {
        f:=d.after
        f.path=d.path
        if f.kind==.Conflict {
            kind,has:=conflict_materialize(&w.repo.merger,f.address,d.path,&content) or_return
            if !has {return conflicts,.Blocked}
            address,put:=store.put(w.repo.s,content[:])
            if put!=.None {return conflicts,store_error(put)}
            if _,ce:=append(&conflicts,Materialized{path=d.path,written=address});ce!=nil {return nil,.Out_Of_Memory}
            f.kind,f.address,f.size=kind,address,u64(len(content))
        }
        if f.address=={} {
            file_swap(w,d,"",buffer.bytes[:]) or_return
            folders_prune(w,d.path)
        } else {
            folder_make(w,d.path) or_return
            file_write_object(w,&Stat_Index{},f,path_join(w.root,d.path),buffer,d,durable=true,private_file=true) or_return
        }
        if changed!=nil {append(changed,d.path)}
    }
    if !files_sync(w.root,folders_changed(diffs[:]) or_return) {return conflicts,.Io}
    return
}

private_unresolved :: proc(s:^store.Store,files:[]File,pending:map[string]store.Hash) -> (path:string,error:Error) {
    for f in files {
        written,conflict:=pending[f.path]
        if conflict && (written==f.address || f.size>0 && (file_marks(s,f.address) or_return)>0) {return f.path,.None}
    }
    return
}
