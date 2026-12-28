package client

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:store"

@(test)
private_overlay_sync :: proc(t:^testing.T) {
    a,b,guest:Solo
    if !solo_open(t,&a,"kai-private-sync") {return}
    defer solo_close(&a)
    sv:hub.Server
    root:=fmt.tprintf("%s-hub",a.root)
    why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=-1,open=true,sweep_reclaim=true})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    if !testing.expect_value(t,test_account(&a.m,server,"ana","Ana","macpro"),vcs.Error.None) {return}
    // Deliberately remove the default .env exclusion. The private rule alone protects it.
    write(t,a.root,vcs.IGNORE_FILE,"# custom\n")
    write(t,a.root,vcs.PRIVATE_FILE,".env\n")
    initial :: "A=one\nB=two\nC=three\n"
    write(t,a.root,".env",initial)
    write(t,a.root,"credentials.json","blocked")
    _,_,e:=push(&a.p,&a.m,{public=true},nil)
    testing.expectf(t,e==.Invalid_Argument && strings.contains(a.m.why,vcs.PRIVATE_FILE) && strings.contains(a.m.why,vcs.IGNORE_FILE),"%v %s",e,a.m.why)
    os.remove(path_join(a.root,"credentials.json"))
    first,_,pe:=push(&a.p,&a.m,{public=true},nil)
    if !testing.expectf(t,pe==.None,"first push: %v %s",pe,a.m.why) {return}
    l,_:=project_of(&a.p,&a.m)
    refs,_:=remote.machine_refs(&a.m,l.repo)
    tip:=refs.private_overlay
    if !testing.expect(t,tip!={}) {return}
    shared,_:=vcs.commit_get(&a.s,first,context.temp_allocator)
    file,_:=vcs.tree_entry(&a.s,shared.tree,".env")
    testing.expect(t,file.address=={})
    report,_:=status_report(&a.p,&a.m)
    testing.expect(t,report.private_files==1)
    // Clone without an account, then pull as a signed-in non-member.
    if !solo_open(t,&guest,"kai-private-reader") {return}
    defer solo_close(&guest)
    guest.m.server=strings.clone(server,guest.m.allocator)
    copy:=fmt.tprintf("%s-copy",guest.root)
    _,ge:=project_clone_folder(&guest.s,&guest.m,copy,l.repo)
    if !testing.expectf(t,ge==.None,"public clone: %v %s",ge,guest.m.why) {return}
    visible,_:=remote.machine_refs(&guest.m,l.repo)
    testing.expect(t,visible.private_overlay=={} && !store.chunk_here(&guest.s,tip))
    testing.expect(t,!store.chunk_here(&guest.s,store.address_of_bytes(transmute([]u8)string(initial))))
    testing.expect_value(t,read_text(copy,".env"),"<missing>")
    testing.expect_value(t,read_text(copy,vcs.PRIVATE_FILE),".env\n")
    if !personal_copy(t,&a,&b,"asus") {return}
    defer solo_close(&b)
    testing.expect_value(t,read_text(b.root,".env"),initial)
    send :: proc(t:^testing.T,x:^Solo,first:vcs.Revision,loc:=#caller_location) {
        rev,_,err:=push(&x.p,&x.m,{},nil)
        testing.expectf(t,err==.None && rev==first,"public main stays put: %v %s",err,x.m.why,loc=loc)
    }
    send(t,&a,first)
    refs,_=remote.machine_refs(&a.m,l.repo)
    testing.expect_value(t,refs.private_overlay,tip)
    write(t,b.root,".env","A=rotated\nB=two\nC=three\n")
    rotated,_,rotation_error:=push(&b.p,&b.m,{closing="rotation"},nil)
    testing.expect(t,rotation_error==.None && rotated==first)
    swept:=hub.server_sweep(&sv)
    testing.expect(t,swept.incomplete==0 && swept.stores>=2)
    pulled,err:=pull(&a.p,&a.m,"",nil)
    testing.expectf(t,err==.None && !pulled.up_to_date && pulled.conflicts==0,"%v %s",err,a.m.why)
    testing.expect_value(t,read_text(a.root,".env"),"A=rotated\nB=two\nC=three\n")
    if !testing.expect_value(t,test_account(&guest.m,server,"gus","Guest","other"),vcs.Error.None) {return}
    _,ge=project_pull_folder(&guest.s,&guest.m,copy)
    testing.expect(t,ge==.None && read_text(copy,".env")=="<missing>")
    // A refresh must not advance the common base of the merge.
    write(t,a.root,".env","A=local\nB=two\nC=three\n")
    write(t,b.root,".env","A=rotated\nB=two\nC=remote\n")
    send(t,&b,first)
    testing.expect_value(t,refresh(&a.p,&a.m),vcs.Error.None)
    send(t,&a,first)
    testing.expect_value(t,read_text(a.root,".env"),"A=local\nB=two\nC=remote\n")
    _,err=pull(&b.p,&b.m,"",nil)
    testing.expect_value(t,err,vcs.Error.None)
    testing.expect_value(t,read_text(b.root,".env"),"A=local\nB=two\nC=remote\n")
    write(t,a.root,".env","A=ours\nB=two\nC=remote\n")
    write(t,b.root,".env","A=theirs\nB=two\nC=remote\n")
    send(t,&b,first)
    pulled,err=pull(&a.p,&a.m,"",nil)
    testing.expectf(t,err==.None && pulled.conflicts==1,"%v %s",err,a.m.why)
    text:=read_text(a.root,".env")
    for part in ([]string{"<<<<<<< ours","A=ours","||||||| base","A=local","A=theirs",">>>>>>> theirs"}) {testing.expect(t,strings.contains(text,part),text)}
    project_close(&a.p)
    if !testing.expect_value(t,project_open(&a.p,a.root,&a.s),vcs.Error.None) {return}
    _,_,err=push(&a.p,&a.m,{},nil)
    testing.expect_value(t,err,vcs.Error.Invalid_Argument)
    write(t,a.root,".env","resolved\n")
    send(t,&a,first)
    refs,_=remote.machine_refs(&a.m,l.repo)
    testing.expect_value(t,authority.refs_branch(&refs,vcs.BRANCH_DEFAULT),first)
    testing.expect_value(t,len(refs.moves),1)
    before,_:=log_report(&a.p,&a.m,100)
    for row in before {testing.expect(t,row.description!="rotation")}
    _,err=pull(&b.p,&b.m,"",nil)
    testing.expect(t,err==.None && read_text(b.root,".env")=="resolved\n")
    os.remove(path_join(b.root,".env"))
    send(t,&b,first)
    _,err=pull(&a.p,&a.m,"",nil)
    testing.expect(t,err==.None && read_text(a.root,".env")=="<missing>")
    write(t,a.root,".env","resolved\n")
    old,_:=vcs.commit_get(&a.s,shared.parents[0],context.temp_allocator)
    solo_switch(t,&a,commit_text(old.id))
    testing.expect_value(t,read_text(a.root,".env"),"resolved\n")
}

// Before the list existed the public tree really did contain the file.
@(test)
public_checkout_leaves_private_files_alone :: proc(t:^testing.T) {
    x:Solo
    if !solo_open(t,&x,"kai-private-switch") {return}
    defer solo_close(&x)
    write(t,x.root,vcs.IGNORE_FILE,"# custom\n")
    write(t,x.root,".env","old version\n")
    old:=solo_commit(t,&x,"before private files")
    write(t,x.root,vcs.IGNORE_FILE,".kaiprivate\n")
    write(t,x.root,vcs.PRIVATE_FILE,".env\nprivate/**\n!private/example\n")
    write(t,x.root,".env","rotated\n")
    write(t,x.root,"private/local","hidden")
    write(t,x.root,"private/example","example")
    current:=solo_commit(t,&x,"private rules")
    c,_:=vcs.commit_get(&x.s,current,context.temp_allocator)
    for path in ([]string{".env","private/local",vcs.PRIVATE_FILE,"private/example"}) {
        entry,_:=vcs.tree_entry(&x.s,c.tree,path)
        testing.expectf(t,(entry.address!={})==(path==vcs.PRIVATE_FILE || path=="private/example"),"%s",path)
    }
    solo_switch(t,&x,solo_text(&x,old))
    testing.expect_value(t,read_text(x.root,".env"),"rotated\n")
    testing.expect_value(t,read_text(x.root,"private/local"),"hidden")
}
