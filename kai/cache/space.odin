package kai_cache

import "mirai:std/blake3"
import "mirai:store"

// What the results of a cache are, and so who may share them. The namespace
// says it (space_of), and a client keeps to it both ways: what it gives and
// what comes, of a peer or of the server.
Space :: enum u8 {
    Data,   // the same bytes on every machine, which nothing runs: of peers and the hosted cache
    Shader, // code readers run on their GPU, the same on every machine: trusted
    Stage,  // whatever a stage of a build made, programs too: trusted
    Native, // programs, and what a compiler made for one CPU and system: trusted, under target_key
    Device, // what a driver compiled for its own GPU, and any family SPACES does not list: never leaves the machine
}

// Results that hold code go through the hosted cache alone, which takes them
// of an admin of the team or a build token, and of no peer.
space_trusted :: proc "contextless" (space:Space) -> bool {return space!=.Data}

// The families whose results leave this machine, by their whole name, and the
// space of each. Nexus holds the same list (docs/KAI_FORMAT.md).
@(private)
SPACES :: [?]struct {namespace:string,space:Space}{
    {store.CACHE_PREFIX+"meshes",.Data},{store.CACHE_PREFIX+"textures",.Data},
    {store.CACHE_PREFIX+"nxc-ir",.Data}, // what nxc makes before it knows the machine
    {store.CACHE_PREFIX+"shaders",.Shader},{store.CACHE_PREFIX+"nxc-spirv",.Shader},
    {store.CACHE_PREFIX+"stages",.Stage},
    {store.CACHE_PREFIX+"nxc-amd64",.Native},{store.CACHE_PREFIX+"nxc-arm64",.Native},
    {store.CACHE_PREFIX+"native-tools",.Native},
}

// The space of a cache by its namespace. One the list does not have stays on
// this machine: whoever adds a family says what it holds before it is shared.
space_of :: proc(namespace:string) -> Space {
    for x in SPACES {
        if x.namespace==namespace {return x.space}
    }
    return .Device
}

// What a result of a Native space runs on or is linked into.
Target :: struct {
    arch,os,abi:string, // as Odin names the first two; abi "" for the only one of the system
    flags:[]string,     // of the compiler, in the order it takes them: a later one overrides
}

TARGET_HOST :: Target{arch=ODIN_ARCH_STRING,os=ODIN_OS_STRING}
LABEL_TARGET_KEY :: "kai-1/ddc-target"

// key as target alone shares it: the hash of the label, key, arch, os, abi, how
// many flags and each of them, every text after its length and every number a
// u32le, so no two targets are written alike.
target_key :: proc(key:store.Hash,target:Target) -> store.Hash {
    number :: proc(h:^blake3.Hasher,n:int) {
        bytes:=transmute([4]u8)u32le(n)
        blake3.update(h,bytes[:])
    }
    text :: proc(h:^blake3.Hasher,s:string) {
        number(h,len(s))
        blake3.update(h,transmute([]u8)s)
    }
    h:blake3.Hasher
    blake3.init(&h)
    text(&h,LABEL_TARGET_KEY)
    key:=key
    blake3.update(&h,key[:])
    text(&h,target.arch)
    text(&h,target.os)
    text(&h,target.abi)
    number(&h,len(target.flags))
    for flag in target.flags {text(&h,flag)}
    return store.Hash(blake3.final(&h))
}

// The key a result of the cache namespace is shared under: key itself, but in a
// Native space.
space_key :: proc(namespace:string,key:store.Hash,target:=TARGET_HOST) -> store.Hash {
    return space_of(namespace)==.Native?target_key(key,target):key
}

// The code bytes that begin with header are, by their magic.
Code :: enum u8 {
    None,
    Program,  // a program, a library or a script
    Shader,   // SPIR-V, DXBC or a Metal library
    Pipeline, // a VkPipelineCache, which only the driver that wrote it reads
}

HEADER_BYTES :: 32 // that code_of looks at: those of a VkPipelineCache

@(private)
code_of :: proc(header:[]u8) -> Code {
    if len(header)>=2 && (string(header[:2])=="MZ" || string(header[:2])=="#!") {return .Program}
    if len(header)<4 {return .None}
    switch string(header[:4]) {
    case "\x7fELF","PE\x00\x00","\xfe\xed\xfa\xce","\xce\xfa\xed\xfe",
         "\xfe\xed\xfa\xcf","\xcf\xfa\xed\xfe","\xca\xfe\xba\xbe","\xbe\xba\xfe\xca",
         "\xca\xfe\xba\xbf","\xbf\xba\xfe\xca","\x00asm":
        return .Program
    case "DXBC","MTLB","\x03\x02\x23\x07": return .Shader
    }
    // VkPipelineCacheHeaderVersionOne: its size, version 1, a vendor (a PCI number or one of Khronos), a device and a UUID.
    if len(header)>=HEADER_BYTES && string(header[:8])=="\x20\x00\x00\x00\x01\x00\x00\x00" {
        vendor:=u32((^u32le)(raw_data(header[8:]))^)
        if vendor!=0 && vendor<0x20000 {return .Pipeline}
    }
    return .None
}

// Whether a result of space may be code.
@(private)
space_takes :: proc(space:Space,code:Code) -> bool {
    switch space {
    case .Data: return code==.None
    case .Shader: return code==.None || code==.Shader
    case .Stage,.Native: return code!=.Pipeline
    case .Device:
    }
    return false
}

// What code the object at address of s begins with, in its meta or in its
// bytes. False when it does not read.
@(private)
object_code :: proc(s:^store.Store,address:store.Hash) -> (code:Code,ok:bool) {
    o,e:=store.object_open(s,address)
    if e!=.None {return}
    defer store.object_close(&o)
    if code=code_of(store.object_meta(&o));code!=.None {return code,true}
    header:[HEADER_BYTES]u8
    part:=header[:min(store.object_size(&o),HEADER_BYTES)]
    if len(part)>0 && store.object_read(&o,0,part)!=.None {return}
    return code_of(part),true
}
