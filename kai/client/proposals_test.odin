package client

import "core:testing"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"

@(test)
proposal_checkout_switches_without_moving_main :: proc(t:^testing.T) {
    a,b:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-proposal-checkout") {return}
    defer hub.server_stop(&sv)
    defer solo_close(&a)
    if !personal_copy(t,&a,&b,"other") {return}
    defer solo_close(&b)
    main:=solo_stands(&b,"main")
    write(t,a.root,"a.txt","one")
    first:=solo_commit(t,&a,"first option")
    p,e:=proposal(&a.p,&a.m,{action=.New,message="Choose",submit=true})
    if !testing.expectf(t,e==.None && len(p.solutions)==1 && p.solutions[0].head==first,"%v %s",e,a.m.why) {return}
    write(t,a.root,"a.txt","two")
    second:=solo_commit(t,&a,"second option")
    p,e=proposal(&a.p,&a.m,{action=.Submit,number=1,message="Other"})
    if !testing.expectf(t,e==.None && len(p.solutions)==2 && p.solutions[1].head==second,"%v %s",e,a.m.why) {return}
    for text,i in ([2]string{"one","two"}) {
        _,e=proposal(&b.p,&b.m,{action=.Checkout,number=1,solution=u16(i+1)})
        testing.expectf(t,e==.None,"%v %s",e,b.m.why)
        testing.expect_value(t,read_text(b.root,"a.txt"),text)
        testing.expect_value(t,solo_stands(&b,"main"),main)
        testing.expect_value(t,branch_current(&b.p.workspace),"")
    }
    _,e=proposal(&b.p,&b.m,{action=.Checkout,number=1,solution=3})
    testing.expect_value(t,e,vcs.Error.Missing)
}

@(test)
public_proposals_scan_only_new_history :: proc(t:^testing.T) {
    a:Solo
    sv:hub.Server
    if !personal_open(t,&a,&sv,"kai-proposal-scan") {return}
    defer hub.server_stop(&sv)
    defer solo_close(&a)
    write(t,a.root,vcs.IGNORE_FILE,"# track all fixtures\n")
    write(t,a.root,"key.pem","fixture only")
    solo_commit(t,&a,"add fixture")
    _,_,pe:=push(&a.p,&a.m,{},nil)
    if !testing.expectf(t,pe==.None,"%v %s",pe,a.m.why) {return}
    l,_:=project_of(&a.p,&a.m)
    testing.expect_value(t,repo_visibility_set(&a.m,l.repo,.Public),vcs.Error.Invalid_Argument)
    // The web force option opens the repository without scanning old tips.
    testing.expect_value(t,authority.repo_set_visibility(sv.backing,l.repo,a.m.identity.key,.Public,1),authority.Error.None)
    write(t,a.root,"a.txt","ordinary change")
    head:=solo_commit(t,&a,"edit text")
    p,e:=proposal(&a.p,&a.m,{action=.New,message="Edit",submit=true})
    if !testing.expectf(t,e==.None && len(p.solutions)==1 && p.solutions[0].head==head,"%v %s",e,a.m.why) {return}
    write(t,a.root,"new.pem","new fixture")
    solo_commit(t,&a,"new key")
    _,e=proposal(&a.p,&a.m,{action=.Submit,number=p.number})
    testing.expect_value(t,e,vcs.Error.Invalid_Argument)
}
