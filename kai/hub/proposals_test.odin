package hub

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
public_proposals_compete_without_branch_or_private_access :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-proposals")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    a,b,c,d:Machine
    names:=[4]string{"owner","guest","reader","writer"}
    for m,i in ([4]^Machine{&a,&b,&c,&d}) {
        if !machine_open(t,m,rig_name(&sv),folder,names[i]) {return}
    }
    defer for m in ([4]^Machine{&a,&b,&c,&d}) {machine_close(m)}
    team,repo,ok:=rig_team(t,&a)
    if !ok {return}
    testing.expect_value(t,test_grant(&a.l,team,&d.l,.Writer),kai.Error.None)
    testing.expect_value(t,remote.repo_update(&a.l,{owner=test_owner(team),id=repo,name="game",visibility=.Public}),kai.Error.None)
    main:=rig_commit(t,&a.s,&a.identity,{{"readme","first"}})
    _,e:=remote.publish(&a.l,&a.s,repo,"main",{},main,nil)
    if !testing.expect_value(t,e,kai.Error.None) {return}
    _,e=remote.proposal_create(&b.l,repo,"anonymous")
    testing.expect_value(t,e,kai.Error.Unauthorized)
    user,ue:=remote.user_register(&b.l,"outsider","Guest","pc")
    if !testing.expect_value(t,ue,kai.Error.None) {return}
    p,pe:=remote.proposal_create(&b.l,repo,"Task","Details")
    if !testing.expectf(t,pe==.None && p.number==1 && p.author==user.user && len(p.solutions)==0,"%v %s",pe,b.l.why) {return}
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,main,nil),kai.Error.None)
    one:=rig_commit(t,&b.s,&b.identity,{{"readme","from guest"}},{main})
    two:=rig_commit(t,&a.s,&a.identity,{{"readme","from owner"}},{main})
    _,e=remote.proposal_submit(&b.l,repo,1,0,one)
    testing.expect_value(t,e,kai.Error.Missing)
    testing.expect_value(t,remote.push(&b.l,&b.s,repo,one,{main}),kai.Error.None)
    _,e=remote.missing(&b.l,repo,{one})
    testing.expect(t,e==.None && b.l.room>0 && b.l.room<PUBLIC_UPLOAD_MAX)
    _,e=remote.branch_move(&b.l,repo,"main",main,one)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    _,e=remote.missing(&b.l,repo,{one},private_store=true)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    testing.expect_value(t,remote.put(&b.l,&b.s,repo,{one},private_store=true),kai.Error.Unauthorized)
    testing.expect(t,!os.exists(team_store_root(&sv,team,repo,true)))
    p,e=remote.proposal_submit(&b.l,repo,1,0,one,"First")
    if !testing.expectf(t,e==.None && len(p.solutions)==1 && p.solutions[0].base==main,"%v %s",e,b.l.why) {return}
    testing.expect_value(t,remote.push(&a.l,&a.s,repo,two,{main}),kai.Error.None)
    p,e=remote.proposal_submit(&a.l,repo,1,0,two,"Second")
    if !testing.expect(t,e==.None && len(p.solutions)==2) {return}
    _,e=remote.proposal_review(&b.l,repo,1,2,.Approve)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    _,e=remote.proposal_merge(&b.l,repo,1,1)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    _,e=remote.proposal_comment(&b.l,repo,1,0,"context")
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.proposal_comment(&b.l,repo,1,2,"line","readme",1)
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.proposal_review(&a.l,repo,1,1,.Request_Changes,"add tests")
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.proposal_review(&d.l,repo,1,2,.Approve)
    testing.expect_value(t,e,kai.Error.None)
    list,le:=remote.proposal_list(&c.l,repo)
    if !testing.expect(t,le==.None && len(list)==1 && len(list[0].comments)==2) {return}
    testing.expect(t,list[0].comments[1].revision==two && list[0].solutions[1].reviews[0].verdict==.Approve)
    later:=time.time_add(time.now(),store.GRACE+time.Minute)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    for tip in ([2]kai.Revision{one,two}) {
        testing.expect_value(t,remote.pull_graph(&c.l,&c.s,repo,tip,nil),kai.Error.None)
        testing.expect_value(t,remote.fetch_files(&c.l,&c.s,repo,tip),kai.Error.None)
    }
    old,_:=kai.commit_get(&a.s,main,context.temp_allocator)
    file,_:=kai.tree_entry(&a.s,old.tree,"readme")
    testing.expect_value(t,remote.lock_set(&d.l,repo,"readme",file.address),kai.Error.None)
    _,e=remote.proposal_merge(&a.l,repo,1,2)
    testing.expect(t,e==.Locked && a.l.holder_path=="readme")
    refs,_,_:=remote.refs_read(&a.l,repo)
    testing.expect_value(t,authority.refs_branch(&refs,"main"),main)
    p,e=remote.proposal_read(&c.l,repo,1)
    testing.expect(t,e==.None && p.status==.Open && p.solutions[1].status==.Open)
    _,e=remote.lock_drop(&d.l,repo,{"readme"})
    testing.expect_value(t,e,kai.Error.None)
    p,e=remote.proposal_merge(&a.l,repo,1,2)
    testing.expect(t,e==.None && p.status==.Merged && p.merged_solution==2 && p.solutions[0].status==.Closed && p.solutions[1].status==.Merged)
    refs,_,_=remote.refs_read(&a.l,repo)
    testing.expect_value(t,authority.refs_branch(&refs,"main"),two)
    testing.expect_value(t,remote.pull_graph(&c.l,&c.s,repo,one,nil),kai.Error.Missing)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    k,_:=store_take(&sv,team,repo)
    if !testing.expect(t,k!=nil) {return}
    defer store_done(&sv,k)
    testing.expect(t,!store.chunk_here(&k.s,one) && store.chunk_here(&k.s,two))
    _,e=remote.proposal_create(&b.l,repo,"New")
    testing.expect_value(t,e,kai.Error.None)
    bad:=rig_commit(t,&b.s,&b.identity,{{"deploy/key.pem","secret"}},{main})
    testing.expect_value(t,remote.push(&b.l,&b.s,repo,bad,{main}),kai.Error.None)
    _,e=remote.proposal_submit(&b.l,repo,2,0,bad)
    testing.expect_value(t,e,kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.push(&b.l,&b.s,repo,one,{main}),kai.Error.None)
    _,e=remote.proposal_submit(&b.l,repo,2,0,one)
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.proposal_merge(&d.l,repo,2,1)
    testing.expect(t,e==.Stale && d.l.refusal==.Diverged)
    _,e=remote.proposal_close(&b.l,repo,2,1)
    testing.expect_value(t,e,kai.Error.None)
}

@(test)
proposal_pages_and_upload_limit :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-proposal-pages")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"owner") {return}
    defer machine_close(&a)
    team,repo,ok:=rig_team(t,&a)
    if !ok {return}

    // One more byte than the remaining allowance fails before any write.
    se:=Caller{sv=&sv,key=a.identity.key,contribution_bytes=PUBLIC_UPLOAD_MAX-1}
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u16le(1))
    kai.write_value(&w,store.Hash{0=1})
    kai.write_value(&w,u8(0))
    kai.write_value(&w,u32le(2))
    kai.write_value(&w,u32le(2))
    kai.write_bytes(&w,{1,2})
    r:=kai.Reader{data=w.data[:]}
    testing.expect(t,put_frame(&se,team,repo,.Repos,&r,true) && se.put_refusal==.Full && whole(&r))

    // Build two valid documents larger than half a page. Each read needs
    // several frames, and List must continue at the next proposal number.
    body:=strings.repeat("x",authority.PROPOSAL_BODY_MAX,context.temp_allocator)
    for n in 1..=2 {
        p,e:=remote.proposal_create(&a.l,repo,"Long discussion")
        if !testing.expect_value(t,e,kai.Error.None) {return}
        p.comments=make([dynamic]authority.Proposal_Comment,65,context.temp_allocator)
        for &x,i in p.comments {x={id=u32(i+1),body=body,author=p.author,at=p.created_at}}
        bytes,be:=authority.proposal_bytes(&p)
        if !testing.expect_value(t,be,authority.Error.None) {return}
        b:=sv.backing
        name:=strings.concatenate({"proposal/",id_text(repo),n==1?"/1":"/2"},context.temp_allocator)
        _,v,_:=b.get(b.data,name,context.temp_allocator)
        _,pe:=b.put(b.data,name,bytes,v)
        testing.expect_value(t,pe,authority.Error.None)
    }
    list,e:=remote.proposal_list(&a.l,repo)
    if !testing.expect(t,e==.None && len(list)==2) {return}
    for p,i in list {
        testing.expect(t,int(p.number)==i+1 && len(p.comments)==65 && p.comments[64].body==body)
    }
}
