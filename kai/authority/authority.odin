// The authority of a Kai server: the control plane of its orgs. Who is in an
// org and with what role, its repositories, its open invites and tokens, where
// each repository's bookmarks and each device's pushed head are, and who holds
// which file. All of it is the server's state, in a few small documents: one
// per org (org.odin) and two per repository (refs.odin, uploads.odin).
//
// A document is read whole, changed in memory and written back only if nobody
// wrote it meanwhile (Backing.put with the version read), then tried again: so
// two servers, or two requests of one, never lose each other's change, and
// whatever keeps the documents needs one primitive, a conditional write, which
// a file under a lock, a ref of a store and an object of a bucket all give.
// Nothing here opens a socket, reads a clock or draws a random number: the
// caller says who acts (a key its handshake proved), when, and gives the
// secrets it drew.
package authority

import "base:runtime"
import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mirai:kai"

DOC_MAGIC :: u32('K')|u32('A')<<8|u32('U')<<16|u32('1')<<24
DOCUMENT_MAX :: 4<<20   // bytes of one document
UPDATE_TRIES :: 16      // times a change is tried again while others write the document
MEMBERS_MAX :: 4096
REPOS_MAX :: 4096
INVITES_MAX :: 256
TOKENS_MAX :: 256
BOOKMARKS_MAX :: 1024
HEADS_MAX :: 4096
DEPARTED_MAX :: 4096
REPO_ROLES_MAX :: 256   // members one repository lists with a role of their own
HOLDS_MAX :: 4096       // paths of one repository that are held
HOLDERS_MAX :: 256      // keys of one hold
MOVES_MAX :: 256        // the last moves of a repository's bookmarks that are kept
OBLITERATED_MAX :: 4096
UPLOADS_MAX :: 256
INVITE_SECONDS_MAX :: 30*24*3600
TOKEN_SECONDS_MAX :: 366*24*3600

Doc_Kind :: enum u8 {None,Org,Refs,Uploads}

// The format of each kind of document: a document of another is refused, with
// no migration, so changing a kind's format is one line here.
DOC_VERSIONS :: [Doc_Kind]u16{.None=0,.Org=3,.Refs=2,.Uploads=1}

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
    Missing,          // no such org, repository, member, invite, token or hold
    Exists,           // an org of that id, a repository of that name or a member of that key is there already
    Unauthorized,     // the role of who acts does not allow it
    Last_Admin,       // the change would leave the org with no admin
    Expired,          // an invite or a token past its time
    Moved,            // a bookmark is not where whoever moves it saw it
    Locked,           // another member holds the path
    Busy,             // the document kept changing for UPDATE_TRIES tries
    Conflict,         // a backing's answer: the document is not at the version expected
    Diverged,         // a bookmark's new place does not come from where it is
    Stale,            // what the change stands on is behind what the server holds
    Gone,             // the content was removed from the repository for good
    Mounted,          // another repository mounts it
}

error_text :: proc(error:Error) -> string {
    switch error {
    case .None: return "no error"
    case .Corrupt: return "a document of the server does not read: restore it from a backup of the server"
    case .Too_Large: return "past a bound of the org (members, repositories, roles, invites, tokens, bookmarks or held files): remove some first"
    case .Invalid_Argument: return "a name, a path, a role or a time out of its range"
    case .Out_Of_Memory: return "memory ran out"
    case .Io: return "the server could not read or write its state: check its disk or its bucket"
    case .Missing: return "the server has no such org, repository, member, invite, token or held file"
    case .Exists: return "it is there already: an org of that id, a repository of that name or that device in the org"
    case .Unauthorized: return "the role of this device in the org does not allow it: ask an admin of the org for the role"
    case .Last_Admin: return "the org would have no admin left: make another member an admin first"
    case .Expired: return "the invite or the token is past its time: ask an admin for a new one"
    case .Moved: return "the bookmark moved since this machine read it: take it with mirai kai pull, then publish again"
    case .Locked: return "another member holds that file: ask them to release it, or an admin to take it over"
    case .Busy: return "the server's state kept changing: try again"
    case .Conflict: return "the document changed while it was written"
    case .Diverged: return "the bookmark's new place does not come from where it is: take it with mirai kai pull, then publish again"
    case .Stale: return "this machine is behind what the server holds: take it with mirai kai pull, then try again"
    case .Gone: return "that content was removed from the repository for good"
    case .Mounted: return "another repository mounts that one where its bookmarks stand: take the mount out of it first, or remove it with force"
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
// the documents that begin with prefix, in no order: which orgs there are and
// which repositories have documents is asked of the backing, wherever it
// keeps them.
Backing :: struct {
    data:rawptr,
    get:proc(data:rawptr,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:Version,error:Error),
    put:proc(data:rawptr,name:string,bytes:[]u8,expect:Version) -> (version:Version,error:Error),
    list:proc(data:rawptr,prefix:string,allocator:runtime.Allocator) -> (names:[]string,error:Error),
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
    if len(bytes)>DOCUMENT_MAX {return nil,.Too_Large}
    if len(bytes)<size_of(Doc_Head) {return nil,.Corrupt}
    head:=(^Doc_Head)(raw_data(bytes))^
    versions:=DOC_VERSIONS
    if head.magic!=DOC_MAGIC || head.kind!=kind || head.reserved!=0 || head.version!=versions[kind] {return nil,.Corrupt}
    return bytes[size_of(Doc_Head):],.None
}

// A document as a server answers with it and a machine reads it: the bytes a
// backing keeps. What a machine reads is the server's word, checked as any
// document is; its texts stay in bytes.
org_bytes :: proc(o:^Org,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=org_encode(o,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

org_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (o:Org,error:Error) {
    return org_decode(body_of(bytes,.Org) or_return,allocator)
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

// Keeps bytes, the document of org as another server holds it, in place of
// whatever b holds of it: what a server that follows another writes, the one
// writer of its documents. changed: b held other bytes. Corrupt when they are
// no org's document or another org's.
org_mirror :: proc(b:Backing,org:kai.Org_Id,bytes:[]u8) -> (changed:bool,error:Error) {
    o:=org_of_bytes(bytes) or_return
    if o.id!=org || admins(&o)==0 {return false,.Corrupt}
    name:[DOC_NAME]u8
    return mirror(b,org_doc(org,name[:]),bytes)
}

// Keeps bytes, the refs of a repository as another server holds them, as
// org_mirror keeps an org's.
refs_mirror :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,bytes:[]u8) -> (changed:bool,error:Error) {
    refs_of_bytes(bytes) or_return
    name:[DOC_NAME]u8
    return mirror(b,repo_doc("refs",org,repo,name[:]),bytes)
}

@(private)
mirror :: proc(b:Backing,name:string,bytes:[]u8) -> (changed:bool,error:Error) {
    if len(bytes)>DOCUMENT_MAX {return false,.Too_Large}
    for _ in 0..<UPDATE_TRIES {
        was,held,e:=b.get(b.data,name,context.temp_allocator)
        if e!=.None && e!=.Missing {return false,e}
        if e==.None && mem.compare(was,bytes)==0 {return false,.None}
        if _,e=b.put(b.data,name,bytes,held);e!=.Conflict {return e==.None,e}
    }
    return false,.Busy
}

// Writes what w holds as the document name, while it is at expect.
@(private)
save :: proc(b:Backing,name:string,w:^kai.Writer,expect:Version) -> Error {
    if w.failed {return .Out_Of_Memory}
    if len(w.data)>DOCUMENT_MAX {return .Too_Large}
    _,e:=b.put(b.data,name,w.data[:],expect)
    return e
}

// The bytes the longest name of a document takes.
@(private)
DOC_NAME :: len("uploads")+1+32+1+32

// The name of the document of an org, in buffer (DOC_NAME bytes).
@(private)
org_doc :: proc(org:kai.Org_Id,buffer:[]u8) -> string {
    id:=org
    n:=copy(buffer,"org/")
    return string(buffer[:n+len(kai.hex_text(id[:],buffer[n:]))])
}

// The name of the document of kind ("refs" or "uploads") of a repository of
// an org, in buffer (DOC_NAME bytes).
@(private)
repo_doc :: proc(kind:string,org:kai.Org_Id,repo:kai.Repo_Id,buffer:[]u8) -> string {
    o,r:=org,repo
    n:=copy(buffer,kind)
    n+=copy(buffer[n:],"/")
    n+=len(kai.hex_text(o[:],buffer[n:]))
    n+=copy(buffer[n:],"/")
    return string(buffer[:n+len(kai.hex_text(r[:],buffer[n:]))])
}

// The documents of a repository, by the first part of their names.
@(private)
REPO_DOCS :: [2]string{"refs","uploads"}

// The orgs the backing keeps, in allocator.
orgs_list :: proc(b:Backing,allocator:=context.temp_allocator) -> (orgs:[]kai.Org_Id,error:Error) {
    names:=b.list(b.data,"org/",allocator) or_return
    found,me:=make([dynamic]kai.Org_Id,0,len(names),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    for name in names {
        id:kai.Org_Id
        if kai.hex_parse(name[len("org/"):],id[:]) {append(&found,id)}
    }
    return found[:],.None
}

// The repositories of org the backing keeps a document of, whether the org
// lists them or not, in allocator.
repos_kept :: proc(b:Backing,org:kai.Org_Id,allocator:=context.temp_allocator) -> (repos:[]kai.Repo_Id,error:Error) {
    found:=make([dynamic]kai.Repo_Id,allocator)
    for kind in REPO_DOCS {
        buffer:[DOC_NAME]u8
        prefix:=repo_doc(kind,org,{},buffer[:])
        prefix=prefix[:len(prefix)-2*size_of(kai.Repo_Id)]
        names:=b.list(b.data,prefix,allocator) or_return
        next: for name in names {
            id:kai.Repo_Id
            if !kai.hex_parse(name[len(prefix):],id[:]) {continue}
            for held in found {
                if held==id {continue next}
            }
            append(&found,id)
        }
    }
    return found[:],.None
}

// The refs and the uploads the backing keeps of a repository, whether the org
// lists it or not, as a check of a server's folder reads them: a repository
// with no document of a kind has none of it.
refs_kept :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:Refs,error:Error) {
    refs,_=refs_load(b,org,repo,allocator) or_return
    return
}

uploads_kept :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (uploads:Uploads,error:Error) {
    uploads,_=uploads_load(b,org,repo,allocator) or_return
    return
}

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

// Whether name names a bookmark: 1 to kai.BOOKMARK_NAME_MAX bytes of UTF-8
// without control characters.
bookmark_valid :: proc(name:string) -> bool {
    if len(name)==0 || len(name)>kai.BOOKMARK_NAME_MAX || !utf8.valid_string(name) {return false}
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
    w=kai.writer_make(allocator)
    versions:=DOC_VERSIONS
    kai.write_value(&w,Doc_Head{magic=DOC_MAGIC,kind=kind,version=versions[kind]})
    return
}
