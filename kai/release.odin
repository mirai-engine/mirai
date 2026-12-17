package kai

import "core:mem"
import "core:unicode/utf8"
import "mirai:std/base"
import "mirai:store"

Game_Id :: distinct [16]u8
Principal_Id :: distinct [16]u8
Release_Id :: distinct [16]u8
Release_Digest :: store.Hash
Release_Visibility :: enum u8 {Private,Public}
Release_Target :: enum u8 {Linux_X86_64,Windows_X86_64,Darwin_Arm64}
RELEASE_TARGETS :: [Release_Target]string{
    .Linux_X86_64="linux_x86_64",.Windows_X86_64="windows_x86_64",.Darwin_Arm64="darwin_arm64",
}

// MREL v1. Each record is followed by its UTF-8 path and raw file bytes.
// The signed release manifest carries the digest of the entire stream.
Release_Header :: struct #packed {
    magic: [4]u8,
    version, files, entry: u32le,
}

Release_Record :: struct #packed {
    length, executable: u16le,
    size: u64le,
}

RELEASE_MAGIC :: [4]u8{'M','R','E','L'}

RELEASE_COVER :: ".mirai/cache/art.png"
COVER_SIDE :: 128
COVER_LIMIT :: 64<<10

// The cover sorts before the game files. Inspect only the prefix already read by
// object verification. Never unpack a game or decode an image on the server.
release_cover :: proc(prefix:[]u8) -> []u8 {
    r:=Reader{data=prefix}
    h:=read_value(&r,Release_Header)
    if h.magic!=RELEASE_MAGIC || h.version!=1 || h.entry>=h.files {return nil}
    for _ in 0..<h.files {
        f:=read_value(&r,Release_Record)
        path:=string(read_bytes(&r,int(f.length)))
        if r.short || path=="" || path>RELEASE_COVER || u64(f.size)>u64(len(prefix)-r.at) {
            return nil
        }
        bytes:=read_bytes(&r,int(f.size))
        if path!=RELEASE_COVER {continue}
        if len(bytes)<8 || len(bytes)>COVER_LIMIT || f.executable!=0 ||
           string(bytes[:8])!="\x89PNG\r\n\x1a\n" {return nil}
        return bytes
    }
    return nil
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

Public_Game :: struct {
    game_id,release_id,publisher,handle,thumbnail:string,
    artifacts:[]Public_Artifact,
}
Public_Artifact :: struct {target:string,size:i64,digest,entry:string}

Public_Game_Detail :: struct {
    game_id,release_id,publisher,handle,visibility,engine_version,key,thumbnail:string,
    net_version:u32,
    artifacts:[]Public_Artifact,
}

RELEASE_VERSION :: 2
RELEASE_CHUNK :: 128<<10 // fits a guest frame including request headers
RELEASE_BYTES_MAX :: 16<<30

Release_Artifact :: struct #packed {
    target:Release_Target,
    digest:store.Hash, // BLAKE3 of the uploaded bytes
    size:i64le,
    entry:[256]u8,
    revision:store.Hash, // The same game sources, engine revision and build mode across targets.
}

// The wire image is also the signing payload up to signature. All integers are
// little endian, all spare bytes zero, targets in ascending order.
Release_Manifest :: struct #packed {
    domain:[8]u8,
    version:u16le,
    game_id:Game_Id,
    release_id:Release_Id,
    publisher:Principal_Id,
    signing_key:Key,
    created_at:i64le,
    visibility:Release_Visibility,
    engine_version:[32]u8,
    net_version:u32le,
    artifact_count:u8,
    artifacts:[3]Release_Artifact,
    signature:Signature,
}

@(private)
RELEASE_DOMAIN :: [8]u8{'M','I','R','A','I','R','E','L'}

// Used once when binding a publisher. Later devices sign with this same principal.
release_principal :: proc(key:Key) -> (id:Principal_Id) {
    k:=key
    hash:=store.address_of_bytes(k[:])
    copy(id[:],hash[:])
    return
}

@(private)
release_text :: proc(bytes:[]u8) -> string {
    s:=base.text_get(bytes)
    if len(s)==len(bytes) || !utf8.valid_string(s) {return ""}
    for b in bytes[len(s):] {if b!=0 {return ""}}
    return s
}

@(private)
release_check :: proc(m:^Release_Manifest,history:=false) -> Error {
    if m==nil || m.domain!=RELEASE_DOMAIN {return .Corrupt}
    if m.version!=RELEASE_VERSION && !(history && m.version==1) {return .Version}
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
        if m.version==RELEASE_VERSION && a.revision!=m.artifacts[0].revision {return .Corrupt}
        if a.target>.Darwin_Arm64 || i>0 && a.target<=m.artifacts[i-1].target ||
           a.size<=0 || a.size>RELEASE_BYTES_MAX || a.digest=={} || a.revision=={} ||
           !path_valid(release_text(a.entry[:])) {return .Corrupt}
    }
    return .None
}

release_manifest_sign :: proc(m:^Release_Manifest,identity:^Identity) -> Error {
    if m==nil || identity==nil {return .Invalid_Argument}
    m.domain=RELEASE_DOMAIN
    if m.version==0 {m.version=RELEASE_VERSION}
    m.signing_key=identity.key
    if m.publisher=={} {m.publisher=release_principal(identity.key)}
    release_check(m) or_return
    m.signature=sign(identity,mem.ptr_to_bytes(m)[:offset_of(Release_Manifest,signature)])
    return release_manifest_verify(m)
}

release_manifest_verify :: proc(m:^Release_Manifest) -> Error {
    if m==nil || m.version!=RELEASE_VERSION {return .Version}
    return release_history_verify(m)
}

// The authority authenticates immutable history even when the build must be republished.
// Only the current version may be signed, installed, carried forward or selected for rollback.
release_history_verify :: proc(m:^Release_Manifest) -> Error {
    release_check(m,history=true) or_return
    payload:=mem.ptr_to_bytes(m)[:offset_of(Release_Manifest,signature)]
    if !signature_valid(m.signing_key,payload,m.signature) {return .Unauthorized}
    return .None
}

// Borrowed from m. A caller retaining the bytes must copy them.
release_manifest_encode :: proc(m:^Release_Manifest) -> (bytes:[]u8,error:Error) {
    release_manifest_verify(m) or_return
    return mem.ptr_to_bytes(m),.None
}

release_manifest_decode :: proc(bytes:[]u8) -> (m:Release_Manifest,error:Error) {
    if len(bytes)!=size_of(Release_Manifest) {return {},.Corrupt}
    r:=Reader{data=bytes}
    m=read_value(&r,Release_Manifest)
    if e:=release_manifest_verify(&m);e!=.None {return {},e}
    return
}

release_manifest_hash :: proc(m:^Release_Manifest) -> Release_Digest {
    if m==nil {return {}}
    return store.address_of_bytes(mem.ptr_to_bytes(m))
}
