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

RELEASE_ABOUT :: ".mirai/cache/about.txt"
RELEASE_COVER :: ".mirai/cache/art.png"
COVER_SIDE :: 128
COVER_LIMIT :: 64<<10

catalog_file_valid :: proc(path:string,bytes:[]u8) -> bool {
    if path==RELEASE_ABOUT {return description_valid(string(bytes))}
    return path==RELEASE_COVER && len(bytes)>=8 && len(bytes)<=COVER_LIMIT &&
           string(bytes[:8])=="\x89PNG\r\n\x1a\n"
}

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
Public_Artifact :: struct {target:string,size:i64,tree,entry:string}

Public_Game_Detail :: struct {
    game_id,release_id,publisher,handle,visibility,engine_version,key,thumbnail,description:string,
    net_version:u32,
    artifacts:[]Public_Artifact,
}

RELEASE_VERSION :: 4
RELEASES_MAX :: 128 // of a game its server keeps
RELEASE_BYTES_MAX :: 16<<30
RELEASE_FILES_MAX :: 1_000_000

// What a release is for one system: a folder as a commit of Kai has them (kai.Tree_Entry),
// so what several systems, releases and projects have alike is alike in the store.
Release_Artifact :: struct #packed {
    target:Release_Target,
    tree:store.Hash, // the address of the folder
    size:i64le, // bytes its publisher keeps it in, each chunk once: what a whole download takes
    entry:[224]u8,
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
release_check :: proc(m:^Release_Manifest) -> kai.Error {
    if m==nil || m.domain!=RELEASE_DOMAIN {return .Corrupt}
    if m.version!=RELEASE_VERSION {return .Version}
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
        if a.revision!=m.artifacts[0].revision {return .Corrupt}
        if a.target>.Darwin_Arm64 || i>0 && a.target<=m.artifacts[i-1].target ||
           a.size<=0 || a.size>RELEASE_BYTES_MAX || a.tree=={} || a.revision=={} ||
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
    if m==nil {return .Corrupt}
    release_check(m) or_return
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
    // One of another version has another size.
    at:=int(offset_of(Release_Manifest,version))
    if len(bytes)>=at+2 && int(bytes[at])|int(bytes[at+1])<<8!=RELEASE_VERSION {return {},.Version}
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
