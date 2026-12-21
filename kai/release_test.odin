package kai

import "core:mem"
import "core:testing"
import "mirai:std/base"

@(test)
release_signed_payload :: proc(t:^testing.T) {
    signer:=identity_make()
    m:=Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=2},tree={0=3},entry={0='x'}}
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.None)
    bytes,e:=release_manifest_encode(&m)
    if !testing.expect_value(t,e,Error.None) {return}
    back,de:=release_manifest_decode(bytes)
    testing.expect(t,de==.None && back==m)
    for i in 0..<len(bytes) {
        _,short:=release_manifest_decode(bytes[:i])
        testing.expect_value(t,short,Error.Corrupt)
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
    testing.expect_value(t,bad_version,Error.Version)
    m.version=RELEASE_VERSION
    m.artifact_count=2
    m.artifacts[1]=m.artifacts[0]
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Corrupt)
    m.artifacts[1].target=.Windows_X86_64
    base.text_set(m.artifacts[1].entry[:],"../escape")
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Corrupt)
    base.text_set(m.artifacts[1].entry[:],"bin/play.exe")
    m.artifacts[1].revision[0]~=1
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Corrupt)
    m.artifacts[1].revision=m.artifacts[0].revision
    m.artifacts[1].tree={}
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Corrupt)
    m.artifacts[1].tree=m.artifacts[0].tree
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.None)
}

@(test)
release_history_cannot_supply_an_active_build :: proc(t:^testing.T) {
    signer:=identity_make()
    m:=Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=1},tree={0=3},entry={0='x'}}
    if !testing.expect_value(t,release_manifest_sign(&m,&signer),Error.None) {return}
    // Version 1 signed the archive hash again in the space now holding the revision.
    m.version=1
    m.signature=sign(&signer,mem.ptr_to_bytes(&m)[:offset_of(Release_Manifest,signature)])
    testing.expect_value(t,release_history_verify(&m),Error.None)
    testing.expect_value(t,release_manifest_verify(&m),Error.Version)
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Version)
    m.artifacts[0].size+=1
    testing.expect_value(t,release_history_verify(&m),Error.Unauthorized)
    // Version 2 signed whole archives without a tree, which can no longer be installed.
    m.version=2
    m.artifacts[0].tree={}
    m.signature=sign(&signer,mem.ptr_to_bytes(&m)[:offset_of(Release_Manifest,signature)])
    testing.expect_value(t,release_history_verify(&m),Error.None)
    testing.expect_value(t,release_manifest_verify(&m),Error.Version)
}

@(test)
reads_merge_spans :: proc(t:^testing.T) {
    Case :: struct {spans:[][2]i64,slack,most:i64,reads:[]Span_Read,error:Error}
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
    reads:=make([dynamic]Span_Read,context.temp_allocator)
    for c,i in cases {
        e:=reads_merge(c.spans,c.slack,c.most,&reads)
        testing.expectf(t,e==c.error,"case %d: %v",i,e)
        if e!=.None {continue}
        testing.expectf(t,len(reads)==len(c.reads),"case %d: %v",i,reads[:])
        for r,j in c.reads {
            if j<len(reads) {testing.expectf(t,reads[j]==r,"case %d read %d: %v",i,j,reads[j])}
        }
    }
}
