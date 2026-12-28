package online

import "core:mem"
import "core:unicode/utf8"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"

Game_Id :: distinct [16]u8
Release_Id :: distinct [16]u8
Release_Digest :: store.Hash
Release_Visibility :: enum u8 {Private,Public}
Release_Target :: enum u8 {Linux_X86_64,Windows_X86_64,Darwin_Arm64}
RELEASE_TARGETS :: [Release_Target]string{
    .Linux_X86_64="linux_x86_64",.Windows_X86_64="windows_x86_64",.Darwin_Arm64="darwin_arm64",
}

// MREL v3, a tree of content-defined chunks, which begin anew where the bulk of an
// asset does, so that two imports of one source share it: the header, then each file's record, its UTF-8
// path and its chunks; the frames of the distinct chunks in order of first use; then a
// Release_Frame per frame. The header and records are the tree the manifest signs, the same
// bytes whether read from the archive or rebuilt from installed files.
RELEASE_FORMAT :: 3

Release_Header :: struct #packed {
    magic: [4]u8,
    version, files, entry: u32le,
    chunks: u32le, // distinct chunks, one frame each
    tree: u64le,   // bytes of the header and the records
}

Release_Record :: struct #packed {
    length, executable: u16le,
    chunks: u32le,
    size: u64le,
}

Release_Chunk :: struct #packed {
    address: store.Hash, // BLAKE3 of the chunk's bytes
    size: u32le,
}

Release_Frame :: struct #packed {
    codec: u8, // store.CODEC_NONE or store.CODEC_MDC3
    stored: u32le,
}

RELEASE_MAGIC :: [4]u8{'M','R','E','L'}

RELEASE_ABOUT :: ".mirai/cache/about.txt"
RELEASE_COVER :: ".mirai/cache/art.png"
COVER_SIDE :: 128
COVER_LIMIT :: 64<<10

// The packer leaves these first two files uncompressed. Their frames start
// after the tree, which can extend past the hub's first verification buffer.
Catalog_File :: struct {offset:i64,size:int}

release_catalog_file :: proc(prefix:[]u8,want:string) -> Catalog_File {
    r:=kai.Reader{data=prefix}
    h:=kai.read_value(&r,Release_Header)
    if h.magic!=RELEASE_MAGIC || h.version!=RELEASE_FORMAT || h.entry>=h.files ||
       h.tree>u64le(max(i64)-COVER_LIMIT-255) {return {}}
    offset:=i64(h.tree)
    chunks:=u64(0)
    for i in 0..<min(int(h.files),2) {
        f:=kai.read_value(&r,Release_Record)
        path:=string(kai.read_bytes(&r,int(f.length)))
        if r.short || f.executable!=0 || path>want || f.chunks==0 {return {}}
        switch path {
        case RELEASE_ABOUT:
            if i!=0 || f.size==0 || f.size>255 || f.chunks!=1 {return {}}
        case RELEASE_COVER:
            if f.size<8 || f.size>COVER_LIMIT || f.chunks>1+COVER_LIMIT/store.CHUNK_MIN {return {}}
        case: return {}
        }
        chunks+=u64(f.chunks)
        if chunks>u64(h.chunks) {return {}}
        sum:=u64(0)
        for _ in 0..<f.chunks {
            part:=kai.read_value(&r,Release_Chunk)
            if part.size==0 {return {}}
            sum+=u64(part.size)
        }
        if r.short || u64(r.at)>u64(h.tree) || sum!=u64(f.size) {return {}}
        if path==want {return {offset,int(f.size)}}
        offset+=i64(f.size)
    }
    return {}
}

catalog_file_valid :: proc(path:string,bytes:[]u8) -> bool {
    if path==RELEASE_ABOUT {return description_valid(string(bytes))}
    return path==RELEASE_COVER && len(bytes)>=8 && len(bytes)<=COVER_LIMIT &&
           string(bytes[:8])=="\x89PNG\r\n\x1a\n"
}

RELEASE_TREE_MAX :: 256<<20

// The bytes of the tree at the start of an archive of size bytes and of the
// table at its end, by its first bytes. Corrupt for anything but an archive.
release_layout :: proc(head:[]u8,size:i64) -> (tree,table:i64,error:kai.Error) {
    r:=kai.Reader{data=head}
    h:=kai.read_value(&r,Release_Header)
    if r.short || h.magic!=RELEASE_MAGIC || h.version!=RELEASE_FORMAT {return 0,0,.Corrupt}
    table=i64(h.chunks)*size_of(Release_Frame)
    if u64(h.tree)<size_of(h) || u64(h.tree)>RELEASE_TREE_MAX || i64(h.tree)>size-table {
        return 0,0,.Corrupt
    }
    return i64(h.tree),table,.None
}

// Where an archive keeps the frame of a chunk.
Release_Part :: struct {address:store.Hash,offset,size:i64}

// The frames of an archive of size bytes in their order, from its tree and its table.
release_parts :: proc(tree,table:[]u8,size:i64,allocator:=context.allocator) -> ([]Release_Part,kai.Error) {
    n,m,le:=release_layout(tree,size)
    if le!=.None {return nil,le}
    if n!=i64(len(tree)) || m!=i64(len(table)) {return nil,.Corrupt}
    parts,e:=make([]Release_Part,len(table)/size_of(Release_Frame),allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    if fe:=release_parts_fill(parts,tree,table,size-m);fe!=.None {
        delete(parts,allocator)
        return nil,fe
    }
    return parts,.None
}

// What an archive of size bytes adds to those weighed into seen before: a
// chunk that several hold weighs once, as a server keeps it.
release_weigh :: proc(seen:^map[store.Hash]struct{},tree,table:[]u8,size:i64) -> (bytes:i64,error:kai.Error) {
    parts:=release_parts(tree,table,size) or_return
    defer delete(parts)
    bytes=i64(len(tree)+len(table))
    for part in parts {
        if part.address in seen {continue}
        seen[part.address]={}
        bytes+=part.size
    }
    return
}

// end: where the frames end and the table begins.
@(private)
release_parts_fill :: proc(parts:[]Release_Part,tree,table:[]u8,end:i64) -> kai.Error {
    seen:map[store.Hash]struct{}
    defer delete(seen)
    if reserve(&seen,len(parts))!=nil {return .Out_Of_Memory}
    r,frames:=kai.Reader{data=tree},kai.Reader{data=table}
    h:=kai.read_value(&r,Release_Header)
    at:=i64(len(tree))
    for _ in 0..<h.files {
        f:=kai.read_value(&r,Release_Record)
        kai.read_bytes(&r,int(f.length))
        if r.short {return .Corrupt}
        for _ in 0..<f.chunks {
            c:=kai.read_value(&r,Release_Chunk)
            if r.short {return .Corrupt}
            if c.address in seen {continue}
            if len(seen)==len(parts) {return .Corrupt}
            frame:=kai.read_value(&frames,Release_Frame)
            parts[len(seen)]={c.address,at,i64(frame.stored)}
            seen[c.address]={}
            at+=i64(frame.stored)
        }
    }
    return r.at!=len(tree) || len(seen)!=len(parts) || at!=end?.Corrupt:.None
}

// The HTTPS directory names only public heads. Installation uses the signed native manifest.
CATALOG_PAGE_SIZE :: 100
Public_Catalog :: struct {key:string,games:[]Public_Game,next:string}

// Fixed-width creation time and game ID, both in lowercase hex.
catalog_cursor_valid :: proc(cursor:string) -> bool {
    if len(cursor)!=48 {return false}
    for c in cursor {if !(c>='0' && c<='9' || c>='a' && c<='f') {return false}}
    return true
}

description_valid :: proc(text:string) -> bool {
    if len(text)>255 || !utf8.valid_string(text) {return false}
    for c in text {if c<32 || c==127 {return false}}
    return true
}

Public_Game :: struct {
    game_id,release_id,publisher,handle,thumbnail,description:string,
    artifacts:[]Public_Artifact,
}
Public_Artifact :: struct {target:string,size:i64,digest,entry:string}

Public_Game_Detail :: struct {
    game_id,release_id,publisher,handle,visibility,engine_version,key,thumbnail,description:string,
    net_version:u32,
    artifacts:[]Public_Artifact,
}

RELEASE_VERSION :: 3
// A range of a package.
Release_Span :: struct #packed {offset,size:u64le}
RELEASE_SPANS :: 4096 // that one Release_Locate asks

RELEASES_MAX :: 128 // of a game its server keeps
RELEASE_CHUNK :: 128<<10 // fits a guest frame including request headers
RELEASE_COPY :: 4<<20    // of an earlier release, taken over in one request
RELEASE_BYTES_MAX :: 16<<30

Release_Artifact :: struct #packed {
    target:Release_Target,
    digest:store.Hash, // BLAKE3 of the uploaded bytes
    size:i64le,
    entry:[224]u8,
    tree:store.Hash, // BLAKE3 of the archive's tree, which installed files rebuild
    revision:store.Hash, // The same game sources, engine revision and build mode across targets.
}

// The wire image is also the signing payload up to signature. All integers are
// little endian, all spare bytes zero, targets in ascending order.
Release_Manifest :: struct #packed {
    domain:[8]u8,
    version:u16le,
    game_id:Game_Id,
    release_id:Release_Id,
    publisher:kai.Principal_Id, // the user of Kai who owns the game
    signing_key:kai.Key,
    created_at:i64le,
    visibility:Release_Visibility,
    engine_version:[32]u8,
    net_version:u32le,
    artifact_count:u8,
    artifacts:[3]Release_Artifact,
    signature:kai.Signature,
}

@(private)
RELEASE_DOMAIN :: [8]u8{'M','I','R','A','I','R','E','L'}

@(private)
release_text :: proc(bytes:[]u8) -> string {
    s:=base.text_get(bytes)
    if len(s)==len(bytes) || !utf8.valid_string(s) {return ""}
    for b in bytes[len(s):] {if b!=0 {return ""}}
    return s
}

@(private)
release_check :: proc(m:^Release_Manifest,history:=false) -> kai.Error {
    if m==nil || m.domain!=RELEASE_DOMAIN {return .Corrupt}
    if m.version!=RELEASE_VERSION && !(history && (m.version==1 || m.version==2)) {return .Version}
    if m.game_id=={} || m.release_id=={} || m.publisher=={} || m.signing_key=={} ||
       m.created_at<=0 || m.visibility>.Public || m.net_version==0 ||
       m.artifact_count==0 || int(m.artifact_count)>len(m.artifacts) {return .Corrupt}
    version:=release_text(m.engine_version[:])
    if version=="" {return .Corrupt}
    for c in version {if c<'!' || c>'~' {return .Corrupt}}
    for &a,i in m.artifacts {
        if i>=int(m.artifact_count) {
            if a!={} {return .Corrupt}
            continue
        }
        if m.version>=2 && a.revision!=m.artifacts[0].revision {return .Corrupt}
        if m.version==RELEASE_VERSION && a.tree=={} {return .Corrupt}
        if a.target>.Darwin_Arm64 || i>0 && a.target<=m.artifacts[i-1].target ||
           a.size<=0 || a.size>RELEASE_BYTES_MAX || a.digest=={} || a.revision=={} ||
           !kai.path_valid(release_text(a.entry[:])) {return .Corrupt}
    }
    return .None
}

release_manifest_sign :: proc(m:^Release_Manifest,identity:^kai.Identity) -> kai.Error {
    if m==nil || identity==nil {return .Invalid_Argument}
    m.domain=RELEASE_DOMAIN
    if m.version==0 {m.version=RELEASE_VERSION}
    m.signing_key=identity.key
    release_check(m) or_return
    m.signature=kai.sign(identity,mem.ptr_to_bytes(m)[:offset_of(Release_Manifest,signature)])
    return release_manifest_verify(m)
}

release_manifest_verify :: proc(m:^Release_Manifest) -> kai.Error {
    if m==nil || m.version!=RELEASE_VERSION {return .Version}
    return release_history_verify(m)
}

// The authority authenticates immutable history even when the build must be republished.
// Only the current version may be signed, installed, carried forward or selected for rollback.
release_history_verify :: proc(m:^Release_Manifest) -> kai.Error {
    release_check(m,history=true) or_return
    payload:=mem.ptr_to_bytes(m)[:offset_of(Release_Manifest,signature)]
    if !kai.signature_valid(m.signing_key,payload,m.signature) {return .Unauthorized}
    return .None
}

// Borrowed from m. A caller retaining the bytes must copy them.
release_manifest_encode :: proc(m:^Release_Manifest) -> (bytes:[]u8,error:kai.Error) {
    release_manifest_verify(m) or_return
    return mem.ptr_to_bytes(m),.None
}

release_manifest_decode :: proc(bytes:[]u8) -> (m:Release_Manifest,error:kai.Error) {
    if len(bytes)!=size_of(Release_Manifest) {return {},.Corrupt}
    r:=kai.Reader{data=bytes}
    m=kai.read_value(&r,Release_Manifest)
    if e:=release_manifest_verify(&m);e!=.None {return {},e}
    return
}

release_manifest_hash :: proc(m:^Release_Manifest) -> Release_Digest {
    if m==nil {return {}}
    return store.address_of_bytes(mem.ptr_to_bytes(m))
}
