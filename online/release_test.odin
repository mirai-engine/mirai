package online

import "core:mem"
import "core:testing"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"

@(test)
release_signed_payload :: proc(t:^testing.T) {
    signer:=kai.identity_make()
    m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,revision={0=2},tree={0=3},entry={0='x'}}
    m.publisher={}
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Corrupt)
    m.publisher={0=9}
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.None)
    bytes,e:=release_manifest_encode(&m)
    if !testing.expect_value(t,e,kai.Error.None) {return}
    back,de:=release_manifest_decode(bytes)
    testing.expect(t,de==.None && back==m)
    for i in 0..<len(bytes) {
        _,short:=release_manifest_decode(bytes[:i])
        testing.expect_value(t,short,kai.Error.Corrupt)
    }
    for at in ([5]int{0,int(offset_of(Release_Manifest,publisher)),
                     int(offset_of(Release_Manifest,visibility)),
                     int(offset_of(Release_Manifest,artifact_count)),len(bytes)-1}) {
        bytes[at]~=0xff
        _,invalid:=release_manifest_decode(bytes)
        testing.expect(t,invalid!=.None)
        bytes[at]~=0xff
    }
    m.version+=1
    _,bad_version:=release_manifest_decode(mem.ptr_to_bytes(&m))
    testing.expect_value(t,bad_version,kai.Error.Version)
    m.version=RELEASE_VERSION
    m.artifact_count=2
    m.artifacts[1]=m.artifacts[0]
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Corrupt)
    m.artifacts[1].target=.Windows_X86_64
    base.text_set(m.artifacts[1].entry[:],"../escape")
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Corrupt)
    base.text_set(m.artifacts[1].entry[:],"bin/play.exe")
    m.artifacts[1].revision[0]~=1
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Corrupt)
    m.artifacts[1].revision=m.artifacts[0].revision
    m.artifacts[1].tree={}
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Corrupt)
    m.artifacts[1].tree=m.artifacts[0].tree
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.None)
}

@(test)
reads_merge_spans :: proc(t:^testing.T) {
    Case :: struct {spans:[][2]i64,slack,most:i64,reads:[]kai.Span_Read,error:kai.Error}
    cases:=[]Case{
        {spans={{10,5},{15,5},{20,5}},slack=0,most=100,reads={{10,15,0,3}}},
        {spans={{10,5},{16,5}},slack=0,most=100,reads={{10,5,0,1},{16,5,1,1}}},
        {spans={{10,5},{16,5}},slack=1,most=100,reads={{10,11,0,2}}},
        {spans={{0,40},{40,40},{80,40}},slack=0,most=80,reads={{0,80,0,2},{80,40,2,1}}},
        {spans={{0,200},{200,10}},slack=0,most=100,reads={{0,200,0,1},{200,10,1,1}}},
        {spans={},slack=0,most=1,reads={}},
        {spans={{10,5},{12,5}},slack=0,most=100,error=.Invalid_Argument},
        {spans={{10,0}},slack=0,most=100,error=.Invalid_Argument},
        {spans={{-1,2}},slack=0,most=100,error=.Invalid_Argument},
    }
    reads:=make([dynamic]kai.Span_Read,context.temp_allocator)
    for c,i in cases {
        e:=kai.reads_merge(c.spans,c.slack,c.most,&reads)
        testing.expectf(t,e==c.error,"case %d: %v",i,e)
        if e!=.None {continue}
        testing.expectf(t,len(reads)==len(c.reads),"case %d: %v",i,reads[:])
        for r,j in c.reads {
            if j<len(reads) {testing.expectf(t,reads[j]==r,"case %d read %d: %v",i,j,reads[j])}
        }
    }
}

// Puts a folder of files ({path, bytes}, by path) in s and adds it to m, for the
// system after those it has. "a" is its program.
release_sample :: proc(t:^testing.T,s:^store.Store,m:^Release_Manifest,files:[][2]string,loc:=#caller_location) {
    entries:=make([]kai.File,len(files),context.temp_allocator)
    size:=0
    for x,i in files {
        address,e:=store.put(s,transmute([]u8)x[1])
        testing.expect_value(t,e,store.Error.None,loc)
        entries[i]={path=x[0],kind=x[0]=="a"?.Executable:.File,address=address,size=u64(len(x[1]))}
        size+=len(x[1])
    }
    tree,e:=kai.tree_build(s,entries)
    testing.expect_value(t,e,kai.Error.None,loc)
    m.artifacts[m.artifact_count]={target=Release_Target(m.artifact_count),entry={0='a'},size=i64le(size),tree=tree,revision={0=1}}
    m.artifact_count+=1
}
