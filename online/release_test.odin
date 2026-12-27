package online

import "core:mem"
import "core:testing"
import "mirai:kai"
import "mirai:std/base"

@(test)
release_signed_payload :: proc(t:^testing.T) {
    signer:=kai.identity_make()
    m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=2},tree={0=3},entry={0='x'}}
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
release_history_cannot_supply_an_active_build :: proc(t:^testing.T) {
    signer:=kai.identity_make()
    m:=Release_Manifest{game_id={0=1},publisher={0=9},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=1},tree={0=3},entry={0='x'}}
    if !testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.None) {return}
    // Version 1 signed the archive hash again in the space now holding the revision.
    m.version=1
    m.signature=kai.sign(&signer,mem.ptr_to_bytes(&m)[:offset_of(Release_Manifest,signature)])
    testing.expect_value(t,release_history_verify(&m),kai.Error.None)
    testing.expect_value(t,release_manifest_verify(&m),kai.Error.Version)
    testing.expect_value(t,release_manifest_sign(&m,&signer),kai.Error.Version)
    m.artifacts[0].size+=1
    testing.expect_value(t,release_history_verify(&m),kai.Error.Unauthorized)
    // Version 2 signed whole archives without a tree, which can no longer be installed.
    m.version=2
    m.artifacts[0].tree={}
    m.signature=kai.sign(&signer,mem.ptr_to_bytes(&m)[:offset_of(Release_Manifest,signature)])
    testing.expect_value(t,release_history_verify(&m),kai.Error.None)
    testing.expect_value(t,release_manifest_verify(&m),kai.Error.Version)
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

// The frames of an archive are where its tree and its table say, and a tree or
// a table that is not of one archive gives none.
@(test)
the_frames_of_an_archive_are_found :: proc(t:^testing.T) {
    // Two files over three distinct chunks, the first of them in both.
    Tree :: struct #packed {
        head:Release_Header,
        a:Release_Record,
        a_path:u8,
        a_chunks:[2]Release_Chunk,
        b:Release_Record,
        b_path:u8,
        b_chunks:[2]Release_Chunk,
    }
    good:=Tree{
        {RELEASE_MAGIC,RELEASE_FORMAT,2,0,3,size_of(Tree)},
        {1,1,2,30},'a',{{{0=1},10},{{0=2},20}},
        {1,0,2,50},'b',{{{0=1},10},{{0=3},40}},
    }
    table:=[3]Release_Frame{{0,10},{0,20},{1,5}}
    size:=i64(size_of(Tree)+35+size_of(table))
    parts,e:=release_parts(mem.ptr_to_bytes(&good),mem.slice_to_bytes(table[:]),size)
    defer delete(parts)
    at:=i64(size_of(Tree))
    testing.expect(t,e==.None && len(parts)==3)
    if len(parts)==3 {
        testing.expect_value(t,parts[0],Release_Part{{0=1},at,10})
        testing.expect_value(t,parts[1],Release_Part{{0=2},at+10,20})
        testing.expect_value(t,parts[2],Release_Part{{0=3},at+30,5})
    }
    for c in ([]struct {name:string,change:proc(x:^Tree,size:^i64)}{
        {"another magic",proc(x:^Tree,size:^i64) {x.head.magic[0]=0}},
        {"another format",proc(x:^Tree,size:^i64) {x.head.version=1}},
        {"a tree past the archive",proc(x:^Tree,size:^i64) {x.head.tree=1<<40}},
        {"a tree below its header",proc(x:^Tree,size:^i64) {x.head.tree=3}},
        {"a table past the archive",proc(x:^Tree,size:^i64) {x.head.chunks=max(u32le)}},
        {"files past the tree",proc(x:^Tree,size:^i64) {x.head.files=max(u32le)}},
        {"a file less",proc(x:^Tree,size:^i64) {x.head.files=1}},
        {"chunks past the tree",proc(x:^Tree,size:^i64) {x.b.chunks=max(u32le)}},
        {"a path past the tree",proc(x:^Tree,size:^i64) {x.b.length=max(u16le)}},
        {"more chunks than frames",proc(x:^Tree,size:^i64) {x.b_chunks[0].address={0=4}}},
        {"fewer chunks than frames",proc(x:^Tree,size:^i64) {x.b_chunks[1].address={0=1}}},
        {"bytes no frame has",proc(x:^Tree,size:^i64) {size^+=1}},
    }) {
        x,n:=good,size
        c.change(&x,&n)
        none,ne:=release_parts(mem.ptr_to_bytes(&x),mem.slice_to_bytes(table[:]),n)
        testing.expectf(t,ne==.Corrupt && none==nil,"%s: %v",c.name,ne)
    }
    bytes:=mem.ptr_to_bytes(&good)
    for cut in 0..<len(bytes) {
        none,ne:=release_parts(bytes[:cut],mem.slice_to_bytes(table[:]),size)
        testing.expectf(t,ne==.Corrupt && none==nil,"cut at %d: %v",cut,ne)
    }
}
