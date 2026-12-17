package kai

import "core:mem"
import "core:testing"
import "mirai:std/base"

@(test)
release_signed_payload :: proc(t:^testing.T) {
    signer:=identity_make()
    m:=Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=2},entry={0='x'}}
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
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.None)
}

@(test)
release_history_cannot_supply_an_active_build :: proc(t:^testing.T) {
    signer:=identity_make()
    m:=Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
                        engine_version={0='1'},net_version=1,artifact_count=1}
    m.artifacts[0]={size=1,digest={0=1},revision={0=1},entry={0='x'}}
    if !testing.expect_value(t,release_manifest_sign(&m,&signer),Error.None) {return}
    // Version 1 signed the archive hash again in the space now holding the revision.
    m.version=1
    m.signature=sign(&signer,mem.ptr_to_bytes(&m)[:offset_of(Release_Manifest,signature)])
    testing.expect_value(t,release_history_verify(&m),Error.None)
    testing.expect_value(t,release_manifest_verify(&m),Error.Version)
    testing.expect_value(t,release_manifest_sign(&m,&signer),Error.Version)
    m.artifacts[0].size+=1
    testing.expect_value(t,release_history_verify(&m),Error.Unauthorized)
}
