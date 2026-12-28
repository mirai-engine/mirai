// Kai: version control of large files, engine-agnostic. Every record is one
// object of the store with KAI_MAGIC, its kind and its version in the meta of
// its root, and in its bytes a #packed little-endian head, count-prefixed flat
// arrays and a trailing string pool. Stored records hold no pointers, reserved
// bytes are zero, and whatever a decode reads is checked: hostile bytes are
// Corrupt. From v1.0 on every version of a record stays readable, and none is
// rewritten (docs/KAI_FORMAT.md).
package kai

import "base:runtime"
import "core:crypto"
import "core:crypto/ed25519"
import "core:mem"
import "mirai:store"

// 1 in a test build, else 0: a field [TEST_ONLY]T is a fault a test sets,
// read under `when ODIN_TEST`, and ships as nothing.
TEST_ONLY :: 1 when ODIN_TEST else 0

// How whoever runs this build types a command of Kai, as every message says it.
// The kai of its own (tools/kai) is built with -define:KAI_PROGRAM=kai.
PROGRAM :: #config(KAI_PROGRAM,"mirai kai")
IN_MIRAI :: PROGRAM=="mirai kai"
// Before the name of every variable of the environment Kai reads, and of those of Kai itself.
ENV :: "MIRAI_" when IN_MIRAI else "KAI_"
ENV_KAI :: "MIRAI_KAI_" when IN_MIRAI else "KAI_"
SERVER_ENV :: ENV_KAI+"SERVER"
// What a person updates when two machines run different versions.
PRODUCT :: "Mirai" when IN_MIRAI else "Kai"

KAI_MAGIC :: u32('K')|u32('A')<<8|u32('I')<<16|u32('1')<<24

Commit_Id :: distinct [16]u8 // random at creation, kept across rewrites
Revision :: store.Hash        // the address of one Commit object
Key :: distinct [32]u8        // Ed25519 public key
Signature :: distinct [64]u8
Repo_Id :: distinct [16]u8
Workspace_Id :: distinct [16]u8
File_Id :: distinct [16]u8    // of a file of a tree: random as a snapshot first sees it, kept as it is edited and renamed; never zero

// An object of the store a commit carries for its writer: what kind of object
// it is (an id its writer owns, four ASCII letters by convention, which views
// show as text) and its address. Kai interprets none but the two below. What a
// commit attaches is served, kept and walked as its tree is, a folder with
// all it holds (attachment_kind).
Attachment :: struct #packed {
    type:u32,
    object:store.Hash,
}

// The type of the attachment of a Nexus change that holds its code: a folder of
// a folder for each module, whose files are the records of its declarations.
ATTACHED_NEXUS_CODE :: u32('N')|u32('X')<<8|u32('A')<<16|u32('S')<<24
// The type of the attachment that says a commit is a working copy nobody
// committed, which a machine backed up (client.wip_push); its object is WIP_MARK.
ATTACHED_WIP :: u32('K')|u32('W')<<8|u32('I')<<16|u32('P')<<24
WIP_MARK :: "kai-1/wip\n"

// Who signs: an Ed25519 public key and the seed of its private key.
Identity :: struct {
    key:Key,
    seed:[32]u8,
}

Object_Kind :: enum u8 {
    None,Folder,Conflict,Commit,View,Operation,Stat_Index,Note,Told,
}

// The format of each kind of object, which the meta of its root carries: what
// is written, and what meta_check takes. These are those of v1.0: a kind that
// moves on from one keeps the reader of it (docs/KAI_FORMAT.md).
VERSIONS :: [Object_Kind]u16{
    .None=0,.Folder=3,.Conflict=3,.Commit=2,.View=2,.Operation=3,.Stat_Index=1,
    .Note=1,.Told=1,
}

Error :: enum u8 {
    None,
    Corrupt,          // bytes that are not a valid record of this version
    Missing,          // an object or ref that is not in the store
    Too_Large,        // past one of the bounds below
    Invalid_Argument,
    Out_Of_Memory,
    Io,
    No_Space,
    Locked,           // another process holds the workspace
    Stale,            // the workspace's commit is no longer in the view
    Unsupported,      // the system cannot do it here (a reflink across volumes)
    Unauthorized,     // a signature, or the right of its author, does not hold
    Expired,          // past the time a signed record allows
    Unreachable,      // no server answered at the address
    Other_Store,      // the repository of a workspace is not in the store it is opened with
    Pruned,           // an operation behind a prune of the operation log, which undo does not cross
    Merged,           // an operation that only merged what workspaces wrote apart, which has nothing of its own to undo
    Version,          // the other end of a connection speaks another version of Kai's wire
    Ignore,           // the list .kaiignore does not read: a line of it, its size or its name
    Blocked,          // what no commit holds stands where a checkout puts a file
    Depended,         // an undo of what another workspace stands on
    Busy,             // another workspace of the repository wrote at the same moment
    Code_Apart,       // both sides of a merge changed the code a Nexus change attaches, which Kai does not merge
}

error_text :: proc(error:Error) -> string {
    switch error {
    case .None: return "no error"
    case .Corrupt: return "a Kai record does not read: fetch it again from the team's server"
    case .Missing: return "an object of the repository is not in the store: "+PROGRAM+" pull takes it from the team's server"
    case .Too_Large: return "past a bound of Kai (files, folder entries, depth, path, parents, sides of a conflict or entries of a log): split it"
    case .Invalid_Argument: return "an argument out of its range"
    case .Out_Of_Memory: return "memory ran out"
    case .Io: return "the file system refused an operation: give this user access to the folder"
    case .No_Space: return "the volume is full: free space there"
    case .Locked: return "another process holds this workspace: close it first"
    case .Stale: return "the workspace's commit is gone from the repository: switch to another commit"
    case .Other_Store: return "the repository of this folder's workspace is not in this store: open it with the store it was made in, or delete the file "+STATE_FOLDER+"/workspace in it to start a new history here"
    case .Unsupported: return "it cannot be done here: the file system does not do it"
    case .Unauthorized: return "a signature or the role of its signer does not hold: ask an admin of the team for the role"
    case .Expired: return "the invite is used or past its time: ask for a new one"
    case .Unreachable: return "no Kai server answered at that address: check that "+PROGRAM+" serve runs there and that the port is open"
    case .Pruned: return "that operation is behind a prune of the operation log, which undo does not cross: restore an older commit with "+PROGRAM+" restore instead"
    case .Version: return "the other end speaks another version of Kai than this machine: update "+PRODUCT+" on one of them, so both run the same"
    case .Ignore: return "the list .kaiignore does not read (a line with a !, a **, a backslash, a pattern of * alone or bytes that are not text, or the list is too long or misnamed): "+PROGRAM+" status says which"
    case .Blocked: return "the commit puts a file where a folder holds what this project does not version: move that folder out of the way, then run it again"
    case .Depended: return "another workspace of the repository stands on what that operation made, or rewrote it: run "+PROGRAM+" undo there first, or switch it to another commit"
    case .Busy: return "another workspace of the repository changed at the same moment what this works on: run it again"
    case .Code_Apart: return "both sides changed the Nexus code of these changes, which Kai does not merge: commit yours and merge them with Nexus, or take yours back with "+PROGRAM+" undo and run it again"
    case .Merged: return "that operation only merged what two workspaces of the repository wrote apart and made no edit of its own: undo the operation under it that made the edit, from the workspace that made it"
    }
    return ""
}

PARENTS_MAX :: 255
COAUTHORS_MAX :: 64
ATTACHMENTS_MAX :: 64
CONFLICT_SIDES_MAX :: 16
CONFLICT_TERMS_MAX :: 2*CONFLICT_SIDES_MAX-1
DESCRIPTION_MAX :: 1<<20      // bytes of the description of a commit or operation
FILES_MAX :: 1<<22            // files of a tree
FOLDER_ENTRIES_MAX :: 1<<16   // entries of one folder
DEPTH_MAX :: 64               // folders on the path of a file
PATH_MAX :: 1024              // bytes of a path
NAME_BYTES_MAX :: 255         // bytes of one name of a path
HEADS_MAX :: 1<<16
WORKSPACES_MAX :: 1024
BRANCHES_MAX :: 1<<16
BRANCH_NAME_MAX :: 255
BRANCH_DEFAULT :: "main"     // what a project publishes to and is pulled from by default, and what a lock is checked against
REWRITES_MAX :: 1<<20
OP_PARENTS_MAX :: 255
RECORD_MAX :: 1<<30           // bytes of one record object

// What the root of every Kai object carries as meta, before what a kind adds.
Meta :: struct #packed {
    magic:u32,
    kind:Object_Kind,
    reserved:u8,
    version:u16,
}

// The Kai error of a store error.
store_error :: proc "contextless" (e:store.Error) -> Error {
    #partial switch e {
    case .None: return .None
    case .Missing: return .Missing
    case .Corrupt,.Unsupported_Layout: return .Corrupt
    case .Out_Of_Memory: return .Out_Of_Memory
    case .No_Space: return .No_Space
    case .Invalid_Argument: return .Invalid_Argument
    }
    return .Io
}

// Puts bytes as an object of kind, uncommitted: the commit of the operation
// that names it makes it durable.
object_put :: proc(s:^store.Store,kind:Object_Kind,bytes:[]u8,extra:[]u8={}) -> (address:store.Hash,error:Error) {
    if len(bytes)>RECORD_MAX {return {},.Too_Large}
    meta:[size_of(Meta)+64]u8
    if len(extra)>64 {return {},.Invalid_Argument}
    head:=object_meta(kind)
    copy(meta[:],head[:])
    copy(meta[size_of(Meta):],extra)
    if s==nil {
        w:store.Object_Writer
        if e:=address_writer_init(&w);e!=.None {return {},store_error(e)}
        defer store.object_writer_destroy(&w)
        if e:=store.object_write(&w,bytes);e!=.None {return {},store_error(e)}
        a,_,e:=store.object_finish(&w,meta[:size_of(Meta)+len(extra)])
        return a,store_error(e)
    }
    p,begin:=store.put_begin(s)
    if begin!=.None {return {},store_error(begin)}
    if e:=store.put_write(&p,bytes);e!=.None {
        store.put_abandon(&p)
        return {},store_error(e)
    }
    a,_,e:=store.put_finish(&p,meta[:size_of(Meta)+len(extra)])
    return a,store_error(e)
}

// Compute the same chunked object address as a snapshot without writing to the store.
address_writer_init :: proc(w:^store.Object_Writer,allocator:=context.allocator) -> store.Error {
    discard :: proc(data:rawptr,kind:store.Chunk_Kind,address:store.Hash,bytes:[]u8) -> store.Error {return .None}
    return store.object_writer_init(w,{procedure=discard},allocator)
}

// The address object_put gives bytes of kind, without storing them.
object_address :: proc(kind:Object_Kind,bytes:[]u8) -> (address:store.Hash,error:Error) {
    if len(bytes)>RECORD_MAX {return {},.Too_Large}
    w:store.Object_Writer
    if e:=address_writer_init(&w,context.temp_allocator);e!=.None {return {},store_error(e)}
    defer store.object_writer_destroy(&w)
    if e:=store.object_write(&w,bytes);e!=.None {return {},store_error(e)}
    meta:=object_meta(kind)
    a,_,e:=store.object_finish(&w,meta[:])
    return a,store_error(e)
}

// The meta of the root of an object of kind.
object_meta :: proc "contextless" (kind:Object_Kind) -> [size_of(Meta)]u8 {
    versions:=VERSIONS
    return transmute([size_of(Meta)]u8)Meta{magic=KAI_MAGIC,kind=kind,version=versions[kind]}
}

// The bytes of the object at address, which must be a record of kind of at
// most limit bytes; extra is what the meta carries after Meta, into extra_out.
object_get :: proc(s:^store.Store,address:store.Hash,kind:Object_Kind,allocator:=context.allocator,extra_out:[]u8=nil,limit:=RECORD_MAX) -> (bytes:[]u8,error:Error) {
    o,open:=store.object_open(s,address)
    if open!=.None {return nil,store_error(open)}
    defer store.object_close(&o)
    meta:=store.object_meta(&o)
    meta_check(meta,kind,len(extra_out)) or_return
    copy(extra_out,meta[size_of(Meta):])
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

@(private)
meta_check :: proc "contextless" (meta:[]u8,kind:Object_Kind,extra:int) -> Error {
    if len(meta)!=size_of(Meta)+extra {return .Corrupt}
    head:=(^Meta)(raw_data(meta))^
    versions:=VERSIONS
    if head.magic!=KAI_MAGIC || head.kind!=kind || head.reserved!=0 || head.version!=versions[kind] {return .Corrupt}
    return .None
}

// The kind of the Kai record at address; None when it is none.
object_kind :: proc(s:^store.Store,address:store.Hash) -> Object_Kind {
    kind,_:=object_kind_read(s,address)
    return kind
}

// The same, with why it is not known: Missing when the object is not here,
// Corrupt when its root does not read or it is a record of a kind or a version
// this program does not know.
@(private)
object_kind_read :: proc(s:^store.Store,address:store.Hash) -> (kind:Object_Kind,error:Error) {
    o,e:=store.object_open(s,address)
    if e!=.None {return .None,store_error(e)}
    defer store.object_close(&o)
    meta:=store.object_meta(&o)
    if len(meta)<size_of(Meta) {return .None,.None}
    head:=(^Meta)(raw_data(meta))^
    if head.magic!=KAI_MAGIC {return .None,.None}
    versions:=VERSIONS
    if head.kind>max(Object_Kind) || head.version==0 || head.version!=versions[head.kind] {return .None,.Corrupt}
    return head.kind,.None
}

// Random bytes for ids.
random_id :: proc($T:typeid) -> (id:T) {
    crypto.rand_bytes(mem.ptr_to_bytes(&id))
    return
}

// A new signing identity.
identity_make :: proc() -> (identity:Identity) {
    crypto.rand_bytes(identity.seed[:])
    identity_derive(&identity)
    return
}

// Sets the key of identity from its seed.
identity_derive :: proc(identity:^Identity) -> bool {
    private:ed25519.Private_Key
    if !ed25519.private_key_set_bytes(&private,identity.seed[:]) {return false}
    defer ed25519.private_key_clear(&private)
    ed25519.private_key_public_bytes(&private,identity.key[:])
    return true
}

sign :: proc(identity:^Identity,message:[]u8) -> (signature:Signature) {
    private:ed25519.Private_Key
    if !ed25519.private_key_set_bytes(&private,identity.seed[:]) {return}
    defer ed25519.private_key_clear(&private)
    ed25519.sign(&private,message,signature[:])
    return
}

signature_valid :: proc(key:Key,message:[]u8,signature:Signature) -> bool {
    public:ed25519.Public_Key
    k,sig:=key,signature
    if !ed25519.public_key_set_bytes(&public,k[:]) {return false}
    return ed25519.verify(&public,message,sig[:])
}

// Writes records: appends to a buffer of the caller's allocator.
Writer :: struct {
    data:[dynamic]u8,
    failed:bool,
}

writer_make :: proc(allocator:runtime.Allocator) -> Writer {
    return {data=make([dynamic]u8,allocator)}
}

write_bytes :: proc(w:^Writer,bytes:[]u8) {
    if w.failed {return}
    if _,e:=append(&w.data,..bytes);e!=nil {w.failed=true}
}

write_value :: proc(w:^Writer,value:$T) {
    v:=value
    write_bytes(w,mem.ptr_to_bytes(&v))
}

write_string :: proc(w:^Writer,text:string) {write_bytes(w,transmute([]u8)text)}

// A text of at most 65535 bytes, its length first.
write_sized :: proc(w:^Writer,text:string) {
    if len(text)>int(max(u16)) {
        w.failed=true
        return
    }
    write_value(w,u16le(len(text)))
    write_string(w,text)
}

// Reads records: a read past the end marks the reader short and gives zeros.
Reader :: struct {
    data:[]u8,
    at:int,
    short:bool,
}

read_bytes :: proc "contextless" (r:^Reader,count:int) -> []u8 {
    if r.short || count<0 || count>len(r.data)-r.at {
        r.short=true
        return nil
    }
    bytes:=r.data[r.at:][:count]
    r.at+=count
    return bytes
}

read_value :: proc "contextless" (r:^Reader,$T:typeid) -> (value:T) {
    bytes:=read_bytes(r,size_of(T))
    if bytes!=nil {mem.copy_non_overlapping(&value,raw_data(bytes),size_of(T))}
    return
}

// What write_sized wrote: a slice of the reader's bytes.
read_sized :: proc "contextless" (r:^Reader) -> string {
    return string(read_bytes(r,int(read_value(r,u16le))))
}

// A count of items of size bytes each that the bytes left can hold.
count_fits :: proc "contextless" (r:^Reader,count:u64,size:int) -> bool {
    return !r.short && count<=u64(len(r.data)-r.at)/u64(max(size,1))
}

@(private)
zero :: proc "contextless" (bytes:[]u8) -> bool {
    for b in bytes {if b!=0 {return false}}
    return true
}

@(private)
hash_less :: proc(a,b:store.Hash) -> bool {
    for k in 0..<len(a) {
        if a[k]!=b[k] {return a[k]<b[k]}
    }
    return false
}

// The bytes as lowercase hex into buffer, as many as it holds.
hex_text :: proc(bytes:[]u8,buffer:[]u8) -> string {
    DIGITS:=[16]u8{'0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f'}
    n:=min(len(bytes),len(buffer)/2)
    for k in 0..<n {
        buffer[2*k]=DIGITS[bytes[k]>>4]
        buffer[2*k+1]=DIGITS[bytes[k]&15]
    }
    return string(buffer[:2*n])
}

// The bytes of hex text into out, which it must fill exactly.
hex_parse :: proc(text:string,out:[]u8) -> bool {
    if len(text)!=2*len(out) {return false}
    for &b,k in out {
        high,high_ok:=hex_value(text[2*k])
        low,low_ok:=hex_value(text[2*k+1])
        if !high_ok || !low_ok {return false}
        b=high<<4|low
    }
    return true
}

// A string of at most 255 bytes, its length first.
@(private)
tail_string :: proc "contextless" (r:^Reader) -> string {
    n:=read_value(r,u8)
    return string(read_bytes(r,int(n)))
}

@(private)
hex_value :: proc "contextless" (c:u8) -> (u8,bool) {
    switch c {
    case '0'..='9': return c-'0',true
    case 'a'..='f': return c-'a'+10,true
    }
    return 0,false
}

@(private)
id_less :: proc "contextless" (a,b:Workspace_Id) -> bool {
    for k in 0..<len(a) {
        if a[k]!=b[k] {return a[k]<b[k]}
    }
    return false
}
