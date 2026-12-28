package client

import "core:fmt"
import "core:os"
import "core:strings"
import "kai:std/base"
import vcs "kai:kai"

// The conflicts of a working copy, never blocking: a file in conflict that a
// driver of its host merges is written with ours where the sides disagree, and
// its fields in conflict are read again from the sides of the conflict. Resolving writes the file with a
// side picked per field, or one side whole, and the next snapshot records it.

Field_Kind :: enum u8 {
    Value,   // both sides changed a value apart
    Removed, // one side removed a row the other changed or refers to
    Table,   // a table matched whole changed on both sides
}

// A field, a row or a table both sides changed apart.
Field_Conflict :: struct {
    kind:Field_Kind,
    path:string,        // what resolve takes
    table:string,
    key:u64,            // the entity or row, when it has an id
    name:string,        // of the entity, else the key in hex
    ours_has,theirs_has:bool,
    ours,theirs:string, // of a value, as text
}

Resolve_Whole :: enum u8 {Fields,Ours,Theirs}

// A file in conflict, as a resolve lists it.
Conflict_View :: struct {
    path:string,
    asset:bool, // its fields resolve one by one; else a side whole, or edited by hand and marked
    fields:[]Field_Conflict,
}

// The conflicts of the working copy by path, each asset's with its fields, in allocator.
conflicts :: proc(w:^vcs.Workspace,host:Host,out:^[dynamic]Conflict_View,allocator:=context.temp_allocator) -> vcs.Error {
    for m in w.state.conflicts {
        view:=Conflict_View{path=strings.clone(m.path,allocator)}
        fields:=make([dynamic]Field_Conflict,allocator)
        view.asset,_=conflict_fields(w,host,m.path,&fields,allocator)
        view.fields=fields[:]
        if _,e:=append(out,view);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

// What a resolve is asked. Nothing lists every file in conflict and a file
// alone lists that one; a file with one way settles it, and all with a side
// settles every one.
Resolve :: struct {
    file:string,         // a file in conflict, from the project's folder
    whole:Resolve_Whole, // one side whole
    theirs:[]string,     // field by field: the paths of the fields that take theirs, the others keep ours
    fields:bool,         // field by field though no field takes theirs
    mark:bool,           // the file is resolved as it is now, edited by hand
    all:bool,            // every file in conflict takes the side of whole
}

// Snapshots, settles what ask says and lists into out the files in conflict
// after it, or the one file a listing names: what kai resolve and
// kai.resolve both run. resolved: the files it settled. What is asked wrong
// (ways that do not go together, a file not in conflict, a field that is none
// of its conflicts) is an Invalid_Argument that changes nothing and says in
// why what to give, in the temp allocator.
resolve :: proc(w:^vcs.Workspace,host:Host,ask:Resolve,out:^[dynamic]Conflict_View,why:^string,allocator:=context.temp_allocator) -> (resolved:int,error:vcs.Error) {
    held:=false
    for m in w.state.conflicts {held||=m.path==ask.file}
    // A file marked was settled by hand: recording that is what the mark does.
    if _,error=vcs.workspace_snapshot(w,ask.mark && held?strings.concatenate({"resolve ",ask.file},context.temp_allocator):"");error!=.None {
        why^=vcs.workspace_why(w,error)
        return
    }
    ways:=int(ask.whole!=.Fields)+int(ask.fields || len(ask.theirs)>0)+int(ask.mark)
    if ways>1 || (ask.all && (ask.file!="" || ask.whole==.Fields || ways!=1)) || (ask.file=="" && !ask.all && ways>0) {
        why^="give a file with one way to settle it (a side whole, the fields that take theirs, or mark), all with a side whole, or a file alone or nothing to list what is in conflict"
        return 0,.Invalid_Argument
    }
    if ask.all {
        if resolved,error=conflicts_take(w,host,ask.whole);error!=.None {why^=resolve_why(w,error,"a file in conflict")}
    } else if ask.file!="" {
        listed:=make([dynamic]Conflict_View,context.temp_allocator)
        conflicts(w,host,&listed,allocator) or_return
        at:=-1
        for c,i in listed {
            if c.path==ask.file {at=i}
        }
        switch {
        case at<0 && ask.mark && held: // the snapshot recorded the edit that resolved it
        case at<0:
            why^=fmt.tprintf("%s is not in conflict: a resolve of no file lists the files that are",ask.file)
            return 0,.Invalid_Argument
        case ways==0:
            _,e:=append(out,listed[at])
            return 0,e!=nil?.Out_Of_Memory:.None
        case ask.mark: error=conflict_settle(w,ask.file)
        case ask.whole==.Fields && !listed[at].asset:
            why^=fmt.tprintf("%s is no asset whose fields resolve one by one: take a side whole, or edit it and mark it",ask.file)
            return 0,.Invalid_Argument
        case: error=conflict_resolve(w,host,ask.file,ask.whole,ask.theirs,why)
        }
        if error!=.None && why^=="" {why^=resolve_why(w,error,ask.file)}
        resolved=int(error==.None)
    }
    if error!=.None {return}
    return resolved,conflicts(w,host,out,allocator)
}

@(private)
resolve_why :: proc(w:^vcs.Workspace,e:vcs.Error,file:string) -> string {
    if e==.Io {return fmt.tprintf("%s could not be written or removed: give this user access to it",file)}
    return vcs.workspace_why(w,e)
}

// Resolves every conflict of the working copy with one side whole: how many.
conflicts_take :: proc(w:^vcs.Workspace,host:Host,whole:Resolve_Whole) -> (resolved:int,error:vcs.Error) {
    for len(w.state.conflicts)>0 {
        path:=strings.clone(w.state.conflicts[0].path,context.temp_allocator)
        conflict_resolve(w,host,path,whole,nil) or_return
        resolved+=1
    }
    return
}

// The fields in conflict of the file at path; fielded false for one the host
// does not merge by fields: it resolves whole.
conflict_fields :: proc(w:^vcs.Workspace,host:Host,path:string,out:^[dynamic]Field_Conflict,allocator:=context.temp_allocator) -> (fielded:bool,error:vcs.Error) {
    if host.fields==nil {return false,.None}
    sides:=Conflict_Sides{path=path}
    ok:bool
    sides.ours,sides.base,sides.theirs,sides.has_base,ok=conflict_sides(w,path,allocator)
    if !ok {return false,.Invalid_Argument}
    return host.fields(host.data,&sides,out,allocator)
}

// The bytes of the file at path resolved: one side whole, or the merge with
// ours where they disagree but for the conflicts whose paths are in theirs.
// A path in theirs that is none of the file's conflicts is an
// Invalid_Argument, which names them in why when given, in the temp allocator.
conflict_resolved :: proc(w:^vcs.Workspace,host:Host,path:string,whole:Resolve_Whole,theirs:[]string,why:^string=nil,allocator:=context.temp_allocator) -> (bytes:[]u8,removed:bool,error:vcs.Error) {
    sides:=Conflict_Sides{path=path}
    ok:bool
    sides.ours,sides.base,sides.theirs,sides.has_base,ok=conflict_sides(w,path,allocator)
    if !ok {return nil,false,.Invalid_Argument}
    switch whole {
    case .Ours: return sides.ours,sides.ours==nil,.None
    case .Theirs: return sides.theirs,sides.theirs==nil,.None
    case .Fields:
    }
    if host.fields_resolve==nil {return nil,false,.Invalid_Argument}
    bytes,error=host.fields_resolve(host.data,&sides,theirs,why,allocator)
    return
}

// The file at path is resolved as it is now (written by whoever resolved it,
// or as the checkout left it): the conflict goes and a snapshot records it.
conflict_settle :: proc(w:^vcs.Workspace,path:string) -> vcs.Error {
    for m,k in w.state.conflicts {
        if m.path!=path {continue}
        what:=strings.concatenate({"resolve ",path},context.temp_allocator)
        delete(m.path,w.allocator)
        ordered_remove(&w.state.conflicts,k)
        _,e:=vcs.workspace_snapshot(w,what)
        return e
    }
    return .Invalid_Argument
}

// Resolves the conflict at path: the file written as conflict_resolved says,
// or removed, and settled. Io when the file could not be written or removed.
conflict_resolve :: proc(w:^vcs.Workspace,host:Host,path:string,whole:Resolve_Whole,theirs:[]string,why:^string=nil) -> vcs.Error {
    bytes,removed,e:=conflict_resolved(w,host,path,whole,theirs,why)
    if e!=.None {return e}
    file:=path_join(w.root,path)
    if removed {
        if os.exists(file) && os.remove(file)!=nil {return .Io}
    } else {
        os.make_directory_all(os.dir(file))
        if base.file_write_atomic(file,bytes)!=.None {return .Io}
    }
    return conflict_settle(w,path)
}
