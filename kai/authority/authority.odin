// Authority v2. The catalog coordinates identity, membership and ownership.
package authority

import "base:runtime"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mirai:kai"

DOC_MAGIC :: u32('K')|u32('A')<<8|u32('U')<<16|u32('2')<<24
DOCUMENT_MAX :: 4<<20   // bytes of one document
UPDATE_TRIES :: 16      // times a change is tried again while others write the document
MEMBERS_MAX :: 4096
REPOS_MAX :: 4096
INVITES_MAX :: 256
TOKENS_MAX :: 256
BRANCHES_MAX :: 1024
HEADS_MAX :: 4096
HEADS_DEVICE_MAX :: 64  // of one device in one repository
DEPARTED_MAX :: 4096
REPO_ROLES_MAX :: 256   // members one repository lists with a role of their own
LOCKS_MAX :: 4096       // paths of one repository that are locked
HOLDERS_MAX :: 256      // keys of one hold
MOVES_MAX :: 256        // the last moves of a repository's branches that are kept
OBLITERATED_MAX :: 4096
UPLOADS_MAX :: 256
INVITE_SECONDS_MAX :: 30*24*3600
TOKEN_SECONDS_MAX :: 366*24*3600

// Kinds from 16 on are reserved for the host's Extension.
Doc_Kind :: enum u8 {None,User,Team,Repo,Catalog,Refs,Uploads,Artifacts,Proposal,Extension_Base=16}
DOC_VERSIONS :: #partial #sparse [Doc_Kind]u16{.User=2,.Team=1,.Repo=1,.Catalog=2,.Refs=1,.Uploads=1,.Artifacts=1,.Proposal=1}

@(private)
Doc_Head :: struct #packed {
    magic:u32,
    kind:Doc_Kind,
    reserved:u8,
    version:u16,
}

Error :: enum u8 {
    None,
    Corrupt,          // bytes that are not a document of this version
    Too_Large,        // past one of the bounds above
    Invalid_Argument,
    Out_Of_Memory,
    Io,               // the backing could not read or write
    Missing,          // no such team, repository, member, invite, token or lock
    Exists,           // a team of that id, a repository of that name or a member of that key is there already
    Unauthorized,     // the role of who acts does not allow it
    Last_Admin,       // the last team admin or active account credential
    Expired,          // an invite or a token past its time
    Moved,            // a branch is not where whoever moves it saw it
    Locked,           // another member holds the path
    Busy,             // the document kept changing for UPDATE_TRIES tries
    Conflict,         // a backing's answer: the document is not at the version expected
    Diverged,         // a branch's new place does not come from where it is
    Protected,        // an admin protected the branch, which nobody removes
    Unmerged,         // main does not reach what a branch to remove holds
    Stale,            // what the change stands on is behind what the server holds
    Gone,             // the content was removed from the repository for good
}

error_text :: proc(error:Error) -> string {
    switch error {
    case .None: return "no error"
    case .Corrupt: return "a document of the server does not read: restore it from a backup of the server"
    case .Too_Large: return "past a bound of the team (members, repositories, roles, invites, tokens, branches or locked paths): remove some first"
    case .Invalid_Argument: return "a name, a path, a role or a time out of its range"
    case .Out_Of_Memory: return "memory ran out"
    case .Io: return "the server could not read or write its state: check its disk or its bucket"
    case .Missing: return "the server has no such team, repository, member, invite, token or locked path"
    case .Exists: return "it is there already: a handle, repository name, device or membership is already in use"
    case .Unauthorized: return "the current user lacks permission for this operation"
    case .Last_Admin: return "a team must keep an admin and an account must keep an active credential"
    case .Expired: return "the invite or the token is past its time: ask an admin for a new one"
    case .Moved: return "the branch moved since this machine read it: take it with "+kai.PROGRAM+" pull, then push again"
    case .Locked: return "another member locked that file: ask them to release it, or an admin to take it over"
    case .Busy: return "the server's state kept changing: try again"
    case .Conflict: return "the document changed while it was written"
    case .Diverged: return "the branch's new place does not come from where it is: take it with "+kai.PROGRAM+" pull, then push again"
    case .Protected: return "an admin protected that branch: nobody removes it until an admin ends that"
    case .Unmerged: return "main does not hold all of that branch: merge it first, or remove it with force and lose what only it holds"
    case .Stale: return "this machine is behind what the server holds: take it with "+kai.PROGRAM+" pull, then try again"
    case .Gone: return "that content was removed from the repository for good"
    }
    return ""
}

// What a backing names one write of a document by; zero is no document.
Version :: distinct [32]u8

// Where the documents live. get gives the bytes of name in allocator and their
// version, Missing when there is none. put writes bytes as name only while the
// document is at expect (zero: only while there is none) and gives the new
// version, Conflict otherwise: the one primitive the authority stands on. A
// put of no bytes removes the document. list gives in allocator the names of
// the documents that begin with prefix, in no order: which teams there are and
// which repositories have documents is asked of the backing, wherever it
// keeps them.
Backing :: struct {
    accounts:Accounts,
    data:rawptr,
    get:proc(data:rawptr,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:Version,error:Error),
    put:proc(data:rawptr,name:string,bytes:[]u8,expect:Version) -> (version:Version,error:Error),
    list:proc(data:rawptr,prefix:string,allocator:runtime.Allocator) -> (names:[]string,error:Error),
}

// The first bytes of a document, which doc_version reads.
DOC_HEAD_BYTES :: size_of(Doc_Head)

// The version of the document of kind that begins with head, and the one read
// here; held is 0 when head begins no document of kind.
doc_version :: proc(kind:Doc_Kind,head:[]u8) -> (held,reads:u16) {
    versions:=DOC_VERSIONS
    if kind<=.Proposal {reads=versions[kind]}
    if len(head)<DOC_HEAD_BYTES {return}
    h:=(^Doc_Head)(raw_data(head))^
    if h.magic==DOC_MAGIC && h.kind==kind {held=h.version}
    if held==1 && (kind==.User || kind==.Catalog) {reads=1}
    return
}

// The body of the document name, which must be one of kind.
@(private)
load :: proc(b:Backing,name:string,kind:Doc_Kind,allocator:runtime.Allocator) -> (body:[]u8,version:Version,error:Error) {
    bytes:[]u8
    bytes,version=b.get(b.data,name,allocator) or_return
    body=body_of(bytes,kind) or_return
    return body,version,.None
}

// The body of a document of kind, of any origin.
@(private)
body_of :: proc(bytes:[]u8,kind:Doc_Kind) -> (body:[]u8,error:Error) {
    _,reads:=doc_version(kind,bytes)
    return doc_open(bytes,kind,reads)
}

// The body of a document of kind at version, of any origin.
doc_open :: proc(bytes:[]u8,kind:Doc_Kind,version:u16) -> (body:[]u8,error:Error) {
    if len(bytes)>DOCUMENT_MAX {return nil,.Too_Large}
    if len(bytes)<size_of(Doc_Head) {return nil,.Corrupt}
    head:=(^Doc_Head)(raw_data(bytes))^
    if head.magic!=DOC_MAGIC || head.kind!=kind || head.reserved!=0 || head.version!=version {return nil,.Corrupt}
    return bytes[size_of(Doc_Head):],.None
}

// A document as a server answers with it and a machine reads it: the bytes a
// backing keeps. What a machine reads is the server's word, checked as any
// document is; its texts stay in bytes.
team_bytes :: proc(o:^Team,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=team_encode(o,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

team_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:Team,error:Error) {
    return team_decode(body_of(bytes,.Team) or_return,allocator)
}

refs_bytes :: proc(r:^Refs,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=refs_encode(r,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

refs_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (r:Refs,error:Error) {
    return refs_decode(body_of(bytes,.Refs) or_return,allocator)
}

uploads_bytes :: proc(u:^Uploads,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=uploads_encode(u,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

uploads_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (u:Uploads,error:Error) {
    return uploads_decode(body_of(bytes,.Uploads) or_return,allocator)
}

// Writes what w holds as the document name, while it is at expect.
save :: proc(b:Backing,name:string,w:^kai.Writer,expect:Version) -> Error {
    if w.failed {return .Out_Of_Memory}
    if len(w.data)>DOCUMENT_MAX {return .Too_Large}
    _,e:=b.put(b.data,name,w.data[:],expect)
    return e
}

// The bytes the longest name of a document takes.
@(private)
DOC_NAME :: len("artifacts")+1+32+1+32

@(private)
doc_name :: proc(prefix:string,id:$T) -> string {
    x:=id
    buf:[32]u8
    return strings.concatenate({prefix,"/",kai.hex_text(x[:],buf[:])},context.temp_allocator)
}

@(private)
repo_doc :: proc(kind:string,repo:kai.Repo_Id,buffer:[]u8) -> string {
    r:=repo
    n:=copy(buffer,kind)
    n+=copy(buffer[n:],"/")
    return string(buffer[:n+len(kai.hex_text(r[:],buffer[n:]))])
}

REPO_DOCS :: [?]string{"refs","uploads","artifacts","proposal"}

@(private)
repo_doc_names :: proc(b:Backing,repo:kai.Repo_Id) -> (out:[]string,error:Error) {
    names:=b.list(b.data,proposal_prefix(repo),context.temp_allocator) or_return
    all:=make([dynamic]string,context.temp_allocator)
    if _,e:=append(&all,..names);e!=nil {return nil,.Out_Of_Memory}
    for kind in REPO_DOCS {
        if kind=="proposal" {continue}
        if _,e:=append(&all,doc_name(kind,repo));e!=nil {return nil,.Out_Of_Memory}
    }
    return all[:],.None
}

repo_forget :: proc(b:Backing,repo:kai.Repo_Id) -> Error {
    for name in repo_doc_names(b,repo) or_return {
        for attempt in 0..<UPDATE_TRIES {
            _,v,e:=b.get(b.data,name,context.temp_allocator)
            if e==.Missing {break}
            e or_return
            _,pe:=b.put(b.data,name,nil,v)
            if pe!=.Conflict {pe or_return;break}
            if attempt==UPDATE_TRIES-1 {return .Busy}
        }
    }
    return .None
}

repos_kept :: proc(b:Backing,allocator:=context.temp_allocator) -> (repos:[]kai.Repo_Id,error:Error) {
    found:=make([dynamic]kai.Repo_Id,allocator)
    seen:=make(map[kai.Repo_Id]bool,context.temp_allocator)
    for kind in REPO_DOCS {
        prefix:=strings.concatenate({kind,"/"},context.temp_allocator)
        names:=b.list(b.data,prefix,allocator) or_return
        for name in names {
            id:kai.Repo_Id
            text:=name[len(prefix):]
            if kind=="proposal" && len(text)>32 {text=text[:32]}
            if kai.hex_parse(text,id[:]) && !seen[id] {append(&found,id); seen[id]=true}
        }
    }
    return found[:],.None
}

refs_kept :: proc(b:Backing,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:Refs,error:Error) {
    refs,_=refs_load(b,repo,allocator) or_return
    return
}

uploads_kept :: proc(b:Backing,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (uploads:Uploads,error:Error) {
    uploads,_=uploads_load(b,repo,allocator) or_return
    return
}

@(private)
id_of :: proc{head_id,published_id,key_id,obliterated_id,upload_id}
@(private)
key_id :: proc(k:^kai.Key) -> kai.Key {return k^}
@(private)
role_valid :: proc(role:kai.Role) -> bool {return role<=max(kai.Role)}

// The SHA-256 of a secret: what a document keeps of an invite or a token, so
// reading the server's state gives nobody a way in.
secret_hash :: proc(secret:[32]u8) -> (out:[32]u8) {
    s:=secret
    hash.hash_bytes_to_buffer(.SHA256,s[:],out[:])
    return
}

// Whether path names a file of a repository: 1 to kai.PATH_MAX bytes of UTF-8
// without control characters, its names joined by '/', none empty, "." or "..".
path_valid :: proc(path:string) -> bool {
    if len(path)==0 || len(path)>kai.PATH_MAX || !utf8.valid_string(path) {return false}
    start:=0
    for k in 0..=len(path) {
        if k<len(path) {
            c:=path[k]
            if c<0x20 || c==0x7f || c=='\\' {return false}
            if c!='/' {continue}
        }
        name:=path[start:k]
        if name=="" || name=="." || name==".." || len(name)>kai.NAME_BYTES_MAX {return false}
        start=k+1
    }
    return true
}

// Whether name names a branch: 1 to kai.BRANCH_NAME_MAX bytes of UTF-8
// without control characters.
branch_valid :: proc(name:string) -> bool {
    if len(name)==0 || len(name)>kai.BRANCH_NAME_MAX || !utf8.valid_string(name) {return false}
    for c in transmute([]u8)name {
        if c<0x20 || c==0x7f {return false}
    }
    return true
}

// Where the item of id is in items, sorted by id, or where it goes.
@(private)
place :: proc(items:[]$T,id:$K) -> (at:int,found:bool) {
    wanted:=id
    low,high:=0,len(items)
    for low<high {
        mid:=(low+high)/2
        held:=id_of(&items[mid])
        c:=mem.compare(mem.ptr_to_bytes(&held),mem.ptr_to_bytes(&wanted))
        if c==0 {return mid,true}
        if c<0 {low=mid+1} else {high=mid}
    }
    return low,false
}

// Where the item named text is in items, sorted by name, or where it goes.
@(private)
place_text :: proc(items:[]$T,text:string) -> (at:int,found:bool) {
    low,high:=0,len(items)
    for low<high {
        mid:=(low+high)/2
        held:=text_of(&items[mid])
        if held==text {return mid,true}
        if held<text {low=mid+1} else {high=mid}
    }
    return low,false
}

@(private)
insert :: proc(items:^[dynamic]$T,at:int,item:T,limit:int) -> Error {
    if len(items)>=limit {return .Too_Large}
    if ok,_:=inject_at(items,at,item);!ok {return .Out_Of_Memory}
    return .None
}

// A writer of a document of kind: its head, then what its encoder writes.
@(private)
doc_writer :: proc(kind:Doc_Kind,allocator:runtime.Allocator) -> (w:kai.Writer) {
    versions:=DOC_VERSIONS
    return doc_begin(kind,versions[kind],allocator)
}

// A writer of a document of kind at version, its head written.
doc_begin :: proc(kind:Doc_Kind,version:u16,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=kai.writer_make(allocator)
    kai.write_value(&w,Doc_Head{magic=DOC_MAGIC,kind=kind,version=version})
    return
}

// A host resolves a proved key. Revoked keys retain the historical binding.
Accounts :: struct {
    data:rawptr,
    lookup:proc(data:rawptr,key:kai.Key) -> (user:kai.Principal_Id,revoked:bool),
}

resolve :: proc(a:Accounts,key:kai.Key) -> (user:kai.Principal_Id,revoked:bool) {
    if a.lookup==nil || key=={} {return}
    return a.lookup(a.data,key)
}

// Device callers resolve their binding on every CAS retry. HTTP callers
// supply the principal verified by the server for this request.
@(private)
Actor :: struct {device:kai.Key,principal:kai.Principal_Id}

@(private)
actor_id :: proc(b:Backing,who:Actor) -> kai.Principal_Id {
    if who.device!={} {return user_of(b,who.device)}
    return who.principal
}
