package authority

import "core:strings"
import "core:testing"
import "mirai:kai"

@(test)
proposals_compete_and_keep_revision_history :: proc(t:^testing.T) {
    m:Memory
    defer memory_destroy(&m)
    b,ok:=studio(t,&m)
    if !ok {return}
    r:=kai.Repo_Id{0=1}
    admin,writer,reader,guest:=kai.Key{0=1},kai.Key{0=2},kai.Key{0=3},kai.Key{0=4}
    _,e:=proposal_create(b,r,guest,"Private","","main",1)
    testing.expect_value(t,e,Error.Unauthorized)
    testing.expect_value(t,repo_set_visibility(b,r,admin,.Public,1),Error.None)
    _,e=proposal_create(b,r,{},"Anonymous","","main",1)
    testing.expect_value(t,e,Error.Unauthorized)
    m.before_put=proc(m:^Memory) {
        p,e:=proposal_create(memory_backing(m),{0=1},{0=4},"Concurrent","","main",1)
        testing.expect(m.t,e==.None && p.number==1)
    }
    p,pe:=proposal_create(b,r,guest,"Task","Explain","main",2)
    testing.expect(t,pe==.None && p.number==2 && m.conflicts==1)
    list,le:=proposal_list(b,r,{})
    if !testing.expect(t,le==.None && len(list)==2 && list[0].number==1 && len(list[0].solutions)==0) {return}
    _,e=proposal_submit(b,r,guest,1,0,"A",{0=1},{},{0=1},3)
    testing.expect_value(t,e,Error.None)
    _,e=proposal_submit(b,r,writer,1,0,"B",{0=2},{},{0=2},4)
    testing.expect_value(t,e,Error.None)
    _,e=proposal_submit(b,r,writer,1,1,"",{0=2},{},{0=2},5)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=proposal_review(b,r,guest,1,2,.Approve,"",5)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=proposal_review(b,r,reader,1,1,.Request_Changes,"test",5)
    testing.expect_value(t,e,Error.None)
    _,e=proposal_comment(b,r,guest,1,1,"src/code",8,"here",6)
    testing.expect_value(t,e,Error.None)
    _,e=proposal_comment(b,r,guest,1,1,"../code",8,"bad",6)
    testing.expect_value(t,e,Error.Invalid_Argument)
    _,e=proposal_check_set(b,r,writer,1,1,{name="CI",status=.Pending},6)
    testing.expect_value(t,e,Error.None)
    p,e=proposal_check_set(b,r,writer,1,1,{name="CI",status=.Passed},7)
    testing.expect(t,e==.None && len(p.solutions[0].checks)==1 && p.solutions[0].checks[0].status==.Passed)
    p,e=proposal_submit(b,r,guest,1,1,"A2",{0=3},{},{0=1},8)
    if !testing.expect(t,e==.None && len(p.solutions)==2 && len(p.comments)==1 && len(p.solutions[0].reviews)==1) {return}
    testing.expect(t,p.comments[0].revision[0]==1 && p.solutions[0].reviews[0].revision[0]==1 && len(p.solutions[0].checks)==0)
    _,e=proposal_close(b,r,guest,1,2,9)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=proposal_mark_merged(b,r,guest,1,1,{0=3},9)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=proposal_mark_merged(b,r,writer,1,1,{0=1},9)
    testing.expect_value(t,e,Error.Stale)
    p,e=proposal_mark_merged(b,r,writer,1,2,{0=2},10)
    testing.expect(t,e==.None && p.status==.Merged && p.merged_solution==2 && p.solutions[0].status==.Closed && p.solutions[1].status==.Merged)
    _,e=proposal_comment(b,r,guest,2,0,"",0,strings.repeat("x",PROPOSAL_BODY_MAX+1,context.temp_allocator),11)
    testing.expect_value(t,e,Error.Invalid_Argument)
    _,e=proposal_close(b,r,reader,2,0,12)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=proposal_close(b,r,guest,2,0,12)
    testing.expect_value(t,e,Error.None)
    testing.expect_value(t,repo_delete(b,r,admin,13),Error.None)
    _,e=proposal_read(b,r,guest,1)
    testing.expect_value(t,e,Error.Missing)
    testing.expect_value(t,repo_create(b,admin,{id=r,owner=user_owner(principal(1)),name="new"},14),Error.Busy)
    testing.expect_value(t,repo_forget(b,r),Error.None)
    names,_:=b.list(b.data,proposal_prefix(r),context.temp_allocator)
    testing.expect_value(t,len(names),0)
}
