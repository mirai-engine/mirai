// The client of Kai: what a machine does with a workspace, whatever is in it.
// A project opened (Project), its commits, branches, merges and conflicts, what
// it shares with a team through a server, backups and locks, and the keeping of
// the machine's store. A command line (kai/cli) and an editor run the same
// procedures. What only the program around a workspace knows comes in a Host.
package client

import "base:runtime"
import "core:os"
import "core:strings"
import vcs "mirai:kai"

// What the program whose projects these are adds to the client. All of it may
// be left zero: then files merge as text, a repository is named as its folder
// and a push asks nobody.
Host :: struct {
    data:rawptr, // goes to the procedures that take it; it outlives the projects opened with it
    // Makes what a workspace at root reads while it is open: the drivers that
    // merge its files and the folders another version control makes in it. host
    // is the project's own copy, whose data it may set. state goes to refresh
    // and to close.
    open:proc(host:^Host,root:string,allocator:runtime.Allocator) -> (state:rawptr,options:vcs.Workspace_Options,error:vcs.Error),
    refresh:proc(state:rawptr,root:string), // the files at root were written from another commit
    close:proc(state:rawptr),
    title:proc(data:rawptr,root:string) -> string, // what the project at root calls itself; "": its folder's name
    manifest:string, // the file a workspace that holds only some paths holds too; "": none
    push:proc(root:string) -> (why:string), // what keeps the project from being pushed; "": nothing
    // The fields in conflict of a file, into out, and the file with those whose
    // paths are in theirs taken from the other side: fielded false, and
    // Invalid_Argument, for one that resolves whole.
    fields:proc(data:rawptr,sides:^Conflict_Sides,out:^[dynamic]Field_Conflict,allocator:runtime.Allocator) -> (fielded:bool,error:vcs.Error),
    fields_resolve:proc(data:rawptr,sides:^Conflict_Sides,theirs:[]string,why:^string,allocator:runtime.Allocator) -> (bytes:[]u8,error:vcs.Error),
    // What changed between two files that are no text, as rows of its own;
    // false for one it does not read.
    detail:proc(sides:[2][]u8,out:^File_Detail,allocator:runtime.Allocator) -> bool,
}

// The sides of a file in conflict; nil for one that has no such file.
Conflict_Sides :: struct {
    path:string,
    ours,base,theirs:[]u8,
    has_base:bool,
}

// A token of a team (kai team token), for a machine that is in no team of the
// project it builds or deploys: it clones and pulls with it, and takes from
// and gives to that team's cache.
TOKEN_ENV :: vcs.ENV_KAI+"TOKEN"

// The editor of Mirai offers in its Kai tab what the messages of this package
// name a command for.
@(private) IN_MIRAI :: vcs.IN_MIRAI
@(private) HOW_INIT :: vcs.PROGRAM+" init"+(" (Enable Kai in the Kai tab)" when IN_MIRAI else "")
@(private) HOW_PULL :: vcs.PROGRAM+" pull"+(" (Pull in the Kai tab)" when IN_MIRAI else "")
@(private) HOW_RESOLVE :: vcs.PROGRAM+" resolve"+(" or in the Kai tab" when IN_MIRAI else "")
@(private) SANDBOX_BEGIN :: "mirai session start --sandbox" when IN_MIRAI else "a program that makes them"
@(private) SANDBOX_END :: "mirai session stop" when IN_MIRAI else "the program that made it"

@(private)
host_open :: proc(p:^Project,root:string,host:Host,allocator:runtime.Allocator) -> (options:vcs.Workspace_Options,error:vcs.Error) {
    p.host=host
    if host.open==nil {return}
    p.state,options,error=p.host.open(&p.host,root,allocator)
    return
}

// The files of the project were written from another commit: what its host
// reads of them is read again.
@(private)
host_refresh :: proc(p:^Project) {
    if p.host.refresh!=nil {p.host.refresh(p.state,p.workspace.root)}
}

@(private)
push_refused :: proc(p:^Project) -> (why:string) {
    return p.host.push==nil?"":p.host.push(p.workspace.root)
}

// path of the folder at root, in the temp allocator.
path_join :: proc(root,path:string) -> string {
    if root=="" {return path}
    return strings.concatenate({root,strings.has_suffix(root,"/")?"":"/",path},context.temp_allocator)
}

// location from the root of the file system, with forward slashes and no slash
// at its end, also when nothing is there yet; in the temp allocator.
path_absolute :: proc(location:string) -> string {
    absolute,error:=os.get_absolute_path(location,context.temp_allocator)
    if error!=nil {
        absolute=location
        if working,we:=os.get_working_directory(context.temp_allocator);we==nil && !os.is_absolute_path(location) {
            absolute=strings.concatenate({working,"/",location},context.temp_allocator)
        }
        absolute,_=os.clean_path(absolute,context.temp_allocator)
    }
    result,_:=strings.replace_all(absolute,"\\","/",context.temp_allocator)
    for len(result)>1 && result[len(result)-1]=='/' {result=result[:len(result)-1]}
    return result
}
