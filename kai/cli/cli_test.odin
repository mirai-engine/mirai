package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:sync"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
old_commands_are_usage_errors :: proc(t:^testing.T) {
    for args in ([][]string{{"publish"},{"wip-push"},{"wip-pull"},{"heads"},{"team","me"},{"server-stats","studio"},{"team","repo","studio","add","public"},{"team","repo","studio","access","game","public"},{"log","--published"},{"branch","x","--in","other","--cow"},
        {"branch","x@team","--remove"},{"branch","x@team","--protect"},{"branch","x@remote","--unprotect"},
        {"branch","x","--remote"},{"branch","x","--remove","--force"},{"branch","x","--remote","--protect","--force"},
        {"access","public","--force"},{"log","--backups","--ops"}}) {
        testing.expectf(t,refused(args)==2,"usage for %v",args)
    }
}

// Runs a command that is to be refused before it opens anything: its code.
@(private)
refused :: proc(args:[]string) -> int {
    sync.mutex_lock(&command_lock)
    defer sync.mutex_unlock(&command_lock)
    return run(args)
}

// os.stdout is process-wide, including when the test runner uses several threads.
@(private)
command_lock:sync.Mutex

// Capture a single short reply, including the real pairing and invitation
// codes. Every invocation reopens the machine and workspace from disk.
@(private)
command :: proc(t:^testing.T,path:string,args:[]string,loc:=#caller_location) -> string {
    all:=make([dynamic]string,context.temp_allocator)
    append(&all,..args)
    append(&all,"--store",path)
    r,w,e:=os.pipe()
    if !testing.expect(t,e==nil) {return ""}
    defer os.close(r)
    sync.mutex_lock(&command_lock)
    defer sync.mutex_unlock(&command_lock)
    old:=os.stdout
    os.stdout=w
    code:=run(all[:])
    os.stdout=old
    os.close(w)
    data:=make([]u8,16384,context.temp_allocator)
    n,_:=os.read(r,data)
    testing.expectf(t,code==0,"%v returned %d",args,code,loc=loc)
    return strings.trim_space(string(data[:n]))
}

// Makes an account as signup does, which shows its recovery code to a terminal alone.
@(private)
account :: proc(t:^testing.T,path,server,handle:string,name:="",device:="",loc:=#caller_location) {
    s,se:=store.open(path)
    if !testing.expect_value(t,se,store.Error.None,loc=loc) {return}
    defer store.close(&s)
    m:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&m,&s),vcs.Error.None,loc=loc) {return}
    defer remote.machine_close(&m)
    code,e:=client.register(&m,server,handle,name,device)
    testing.expect(t,e==.None && len(code)==remote.RECOVERY_CODE_LENGTH && m.user_id=={},m.why,loc=loc)
    testing.expect_value(t,client.resume(&m,server),vcs.Error.None,loc=loc)
}

// A commit made while the server is away stands, and says that its backup waits.
@(private)
commit_away :: proc(t:^testing.T,sv:^hub.Server,path,root,text:string,loc:=#caller_location) -> bool {
    folder,port:=strings.clone(sv.root,context.temp_allocator),sv.port
    hub.server_stop(sv)
    said:=command(t,path,{"commit","-m",text,"--project",root},loc)
    testing.expect(t,strings.contains(said,"Not backed up yet: "),said,loc=loc)
    why,ok:=hub.server_start(sv,{root=folder,host="127.0.0.1",port=port,open=true})
    return testing.expect(t,ok,why,loc=loc)
}

@(test)
dispatch_personal_workflow :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cli")
    if folder=="" {return}
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/hub",folder),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,ok,why) {return}
    defer if sv.root!="" {hub.server_stop(&sv)}
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    a,b,c:=fmt.tprintf("%s/mac/store",folder),fmt.tprintf("%s/pc/store",folder),fmt.tprintf("%s/guest/store",folder)
    root,other:=fmt.tprintf("%s/game",folder),fmt.tprintf("%s/copy",folder)
    os.make_directory_all(root)
    file:=fmt.tprintf("%s/a.txt",root)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("first"))==nil)
    account(t,a,server,"ana","Ana","macpro")
    web:=command(t,a,{"login","--web"})
    testing.expect(t,sv.http_port==0 && len(web)==64 && !strings.contains(web,"\n"))
    reply:=command(t,a,{"login","--web","--json"})
    result:struct {token,url:string}
    testing.expect(t,json.unmarshal(transmute([]u8)reply,&result,allocator=context.temp_allocator)==nil)
    testing.expect(t,len(result.token)==64 && result.url=="" && strings.contains(reply,`"url":""`))
    command(t,a,{"init","--project",root})
    command(t,a,{"push","--project",root,"-m","first","--retry"})
    // The device that asks, held open while the command under test approves it.
    asus:store.Store
    joined:remote.Machine
    asus,_=store.open(b)
    if !testing.expect_value(t,remote.machine_open(&joined,&asus),vcs.Error.None) {return}
    Approver :: struct {t:^testing.T,path:string}
    approver:=Approver{t,a}
    pe:=client.pair(&joined,server,"asus",proc(user:rawptr,x:remote.Pair_Request) {
        w:=(^Approver)(user)
        testing.expect_value(w.t,command(w.t,w.path,{"approve",x.code}),"asus joined @ana.")
    },&approver)
    remote.machine_close(&joined)
    store.close(&asus)
    if !testing.expect_value(t,pe,vcs.Error.None) {return}
    testing.expect(t,strings.contains(command(t,b,{"login"}),"asus (this device)"))
    command(t,b,{"clone","game",other})
    testing.expect(t,strings.contains(command(t,a,{"whoami"}),"asus"))
    status:client.Status_Report
    branch:client.Branch_Report
    st:=command(t,a,{"status","--json","--project",root})
    br:=command(t,b,{"branch","--json","--project",other})
    testing.expect(t,json.unmarshal(transmute([]u8)st,&status,allocator=context.temp_allocator)==nil,st)
    testing.expect(t,json.unmarshal(transmute([]u8)br,&branch,allocator=context.temp_allocator)==nil,br)
    testing.expect(t,len(status.repo_id)==32 && status.repo_id==branch.repo_id && status.owner=="ana" && status.personal && status.owner==branch.owner && status.server==branch.server && status.can_push && branch.can_push,br)
    plain_branches:=command(t,a,{"branch","--project",root})
    testing.expect(t,strings.count(plain_branches,"main")==1 && strings.contains(plain_branches,"(synced)"),plain_branches)
    command(t,a,{"branch","work","--project",root})
    testing.expect(t,strings.contains(command(t,a,{"branch","--project",root}),"(local only)"))
    command(t,a,{"push","-m","work","--project",root})
    command(t,a,{"branch","work","--remote","--protect","--project",root})
    plain_branches=command(t,b,{"branch","--project",other})
    testing.expect(t,strings.count(plain_branches,"work")==1 && strings.contains(plain_branches,"(remote only, protected)"),plain_branches)
    command(t,b,{"branch","work","--remote","--unprotect","--project",other})
    command(t,b,{"branch","work","--remote","--remove","--force","--project",other})
    command(t,a,{"switch","main","--project",root})
    command(t,a,{"branch","work","--remove","--project",root})
    command(t,a,{"branch","task","--cow","--project",root})
    cow:=fmt.tprintf("%s/mac/workspaces/game-%s",folder,status.repo_id[:min(8,len(status.repo_id))])
    testing.expect(t,os.is_dir(fmt.tprintf("%s/task",cow)),cow)
    command(t,a,{"branch","task","--close","--project",root})
    testing.expect(t,!os.exists(cow),cow)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("offline change"))==nil)
    if !commit_away(t,&sv,a,root,"offline") {return}
    event:=command(t,a,{"watch","--once","--json","--project",root})
    testing.expect(t,strings.contains(event,"backed_up"),event)
    testing.expect(t,strings.contains(command(t,a,{"log","--backups","--project",root}),"offline"))
    testing.expect(t,strings.contains(command(t,b,{"status","--project",other}),"macpro has 1 unpushed commit"))
    testing.expect(t,strings.contains(command(t,b,{"log","--project",other}),"Other devices (unpushed):"))
    command(t,b,{"pull","--project",other})
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("draft in progress"))==nil)
    command(t,a,{"push","--wip","--project",root})
    command(t,b,{"pull","--wip","--project",other})
    bytes,_:=os.read_entire_file(fmt.tprintf("%s/a.txt",other),context.temp_allocator)
    testing.expect_value(t,string(bytes),"draft in progress")
    command(t,a,{"clean","--remote","--project",root,"--json"})
    both:=command(t,a,{"clean","--cache-max","1024","--remote","all","--project",root,"--json"})
    testing.expect(t,strings.contains(both,"retired") && strings.contains(both,"chunks"),both)
    command(t,a,{"access","public","--project",root})
    command(t,a,{"access","private","--project",root})
    invite:=command(t,a,{"members","invite","--project",root,"--role","reader","--days","2","--uses","2","--label","testing"})
    if _,valid:=authority.code_hash(invite);!testing.expect(t,valid,invite) {return}
    command(t,c,{"join",fmt.tprintf("https://example.com/invite/%s",invite),"--handle","gus","--server",server})
    command(t,c,{"clone","ana/game",fmt.tprintf("%s/guest-copy",folder)})
    command(t,a,{"members","add","@gus","--project",root})
    testing.expect(t,strings.contains(command(t,a,{"members","--project",root}),"@gus  writer"))
    command(t,a,{"members","add","@gus","--role","admin","--project",root})
    testing.expect(t,strings.contains(command(t,a,{"members","--project",root}),"@gus  admin"))
    command(t,a,{"members","remove","@gus","--project",root})
    unlimited:=command(t,a,{"members","invite","--role","admin","--uses","0","--label","unlimited","--project",root})
    command(t,c,{"join",fmt.tprintf("http://localhost:8080/invite/%s/?from=lan",unlimited),"--server",server})
    testing.expect(t,strings.contains(command(t,a,{"members","--project",root}),"@gus  admin"))
    command(t,a,{"members","remove","@gus","--project",root})
    command(t,a,{"members","invite","--label","default","--project",root})
    invites:=command(t,a,{"members","invites","--project",root})
    testing.expect(t,strings.contains(invites,"unlimited 1/0 uses") && strings.contains(invites,"default 0/1 uses"),invites)
    command(t,a,{"team","new","studio","My Studio"})
    team_root:=fmt.tprintf("%s/kit",folder)
    os.make_directory_all(team_root)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/tool",team_root),transmute([]u8)string("kit"))==nil)
    command(t,b,{"init","--project",team_root})
    command(t,b,{"push","--team","studio","--project",team_root})
    command(t,a,{"access","transfer","studio","--project",root})
    command(t,b,{"clone","studio","game",fmt.tprintf("%s/studio-copy",folder)})
    team_code:=command(t,a,{"team","invite","studio","--role","reader"})
    command(t,c,{"join",team_code})
    testing.expect(t,strings.contains(command(t,a,{"members","list","--project",root}),"@gus  reader (team)"))
    command(t,a,{"team","member","studio","@gus","--remove"})
    command(t,a,{"access","transfer","personal","--project",root})
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("another edit"))==nil)
    if !commit_away(t,&sv,a,root,"another edit") {return}
    plain:=command(t,a,{"watch","--once","--project",root})
    testing.expect(t,strings.has_prefix(plain,"backed up ") && len(plain)>len("backed up "),plain)
    command(t,b,{"whoami","Ana Perez","notebook"})
    testing.expect(t,strings.contains(command(t,a,{"whoami"}),"notebook"))
}

@(test)
private_commands :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cli-private")
    if folder=="" {return}
    root,s:=fmt.tprintf("%s/game",folder),fmt.tprintf("%s/store",folder)
    os.make_directory_all(root)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/.env",root),transmute([]u8)string("secret"))==nil)
    command(t,s,{"init","--project",root})
    before:=command(t,s,{"status","--project",root})
    testing.expect(t,!strings.contains(before,".kaiprivate"),before)
    plain:=command(t,s,{"status","--project",root,"--json"})
    testing.expect(t,!strings.contains(plain,"private_files"),plain)
    command(t,s,{"private","add",".env","--project",root})
    command(t,s,{"private","add",".env","--project",root})
    listed:=command(t,s,{"private","list","--project",root,"--json"})
    report:struct {patterns,files:[]string}
    testing.expect(t,json.unmarshal(transmute([]u8)listed,&report,allocator=context.temp_allocator)==nil,listed)
    testing.expect(t,len(report.patterns)==1 && report.patterns[0]==".env" && len(report.files)==1 && report.files[0]==".env",listed)
    status:=command(t,s,{"status","--project",root,"--json"})
    testing.expect(t,strings.contains(status,"\"private_files\":1") && !strings.contains(status,"secret"),status)
    testing.expect(t,strings.contains(command(t,s,{"status","--project",root}),"1 private file"))
    command(t,s,{"private","remove",".env","--project",root})
    testing.expect(t,!strings.contains(command(t,s,{"private","--project",root}),".env"))
}

@(test)
proposal_commands :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-proposal-cli")
    if folder=="" {return}
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/hub",folder),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    a,b:=fmt.tprintf("%s/owner",folder),fmt.tprintf("%s/guest",folder)
    root,copy:=fmt.tprintf("%s/game",folder),fmt.tprintf("%s/copy",folder)
    os.make_directory_all(root)
    file:=fmt.tprintf("%s/title.txt",root)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("main"))==nil)
    account(t,a,server,"ana")
    command(t,a,{"init","--project",root})
    command(t,a,{"push","--project",root,"--public","-m","initial"})
    account(t,b,server,"gus")
    command(t,b,{"clone","ana/game",copy})
    act :: proc(t:^testing.T,s,root:string,args:[]string,loc:=#caller_location) -> (p:client.Proposal_Report) {
        all:=make([dynamic]string,context.temp_allocator)
        append(&all,"proposal","--json","--project",root)
        append(&all,..args)
        text:=command(t,s,all[:],loc)
        testing.expectf(t,json.unmarshal(transmute([]u8)text,&p,allocator=context.temp_allocator)==nil,"%s",text,loc=loc)
        return
    }
    p:=act(t,b,copy,{"new","-m","Task","--body","Choose one","--target","main"})
    testing.expect(t,p.number==1 && p.status==.Open && p.body=="Choose one" && len(p.solutions)==0)
    for text,i in ([2]string{"one","two"}) {
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/title.txt",copy),transmute([]u8)text)==nil)
        command(t,b,{"commit","-m",text,"--project",copy})
        p=act(t,b,copy,{"submit","1","-m",text})
        if !testing.expect(t,len(p.solutions)==i+1 && p.solutions[i].title==text && len(p.solutions[i].head)==64) {return}
    }
    p=act(t,b,copy,{"submit","#1","--solution","2","-m","updated"})
    testing.expect(t,len(p.solutions)==2 && p.solutions[1].title=="updated")
    act(t,b,copy,{"comment","1","-m","general"})
    act(t,b,copy,{"comment","1","-m","inline","--solution","2","--file","title.txt","--line","1"})
    act(t,a,root,{"review","1/1","--request-changes","-m","more"})
    act(t,a,root,{"review","#1/2","--comment","-m","looks good"})
    act(t,a,root,{"review","1/2","--approve"})
    p=act(t,a,root,{"show","1"})
    if !testing.expect(t,len(p.comments)==2 && len(p.solutions)==2 && len(p.solutions[1].reviews)==2) {return}
    testing.expect(t,p.comments[1].path=="title.txt" && p.comments[1].line==1 && p.comments[1].revision==p.solutions[1].head)
    testing.expect(t,p.solutions[0].reviews[0].verdict==.Request_Changes && p.solutions[1].reviews[1].verdict==.Approve)
    for text,i in ([2]string{"one","two"}) {
        command(t,a,{"proposal","checkout",fmt.tprintf("1/%d",i+1),"--project",root})
        data,_:=os.read_entire_file(file,context.temp_allocator)
        testing.expect_value(t,string(data),text)
    }
    testing.expect(t,strings.contains(command(t,a,{"proposal","--project",root}),"#1"))
    p=act(t,a,root,{"merge","1/2"})
    testing.expect(t,p.status==.Merged && p.merged_solution==2 && p.solutions[0].status==.Closed && p.solutions[1].status==.Merged)
    p=act(t,b,copy,{"new","-m","Another","--submit"})
    testing.expect(t,p.number==2 && len(p.solutions)==1)
    p=act(t,b,copy,{"close","2","--solution","1"})
    testing.expect(t,p.status==.Open && p.solutions[0].status==.Closed)
    p=act(t,b,copy,{"close","2"})
    testing.expect(t,p.status==.Closed)
    for f in ([]string{"--open","--merged","--closed","--all"}) {
        text:=command(t,a,{"proposal","list",f,"--project",root,"--json"})
        list:[]client.Proposal_Report
        testing.expect(t,json.unmarshal(transmute([]u8)text,&list,allocator=context.temp_allocator)==nil,text)
        testing.expect_value(t,len(list),f=="--all"?2:f=="--open"?0:1)
    }
}

@(test)
login_web :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-login-web")
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/hub",folder),host="127.0.0.1",port=-1,open=true,
        http="127.0.0.1:0",http_public="https://kai.test/"})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    path:=fmt.tprintf("%s/mac/store",folder)
    account(t,path,server,"ana","Ana","mac")
    data:=command(t,path,{"login","--web","--server",server,"--json"})
    result:struct {token,url:string}
    testing.expect(t,json.unmarshal(transmute([]u8)data,&result,allocator=context.temp_allocator)==nil)
    testing.expect(t,len(result.token)==64 && result.url==fmt.tprintf("https://kai.test/#token=%s",result.token))
    url:=command(t,path,{"login","--web"})
    testing.expect(t,strings.has_prefix(url,"https://kai.test/#token=") && url!=result.url)
    for args in ([][]string{{"login","--link"},{"login","ABCD-EFGH"},{"login","--json"},{"login","--handle","ana"},{"login","--name","Ana"},{"login","--operator","00"},
                            {"signup"},{"signup","--name","Ana"},{"signup","--handle","@"},{"signup","--handle","ana","--recovery-out","x"},{"join","AAAA-BBBB-CCCC","--handle","@"},
                            {"push","--wip","--public"},{"push","--wip","--team","studio"},
                            {"pair"},{"approve"},{"approve","ABCD"},{"approve","ABCD-EFGH-JKLM"}}) {
        testing.expectf(t,refused(args)==2,"usage for %v",args)
    }
}

// Runs a command with os.stderr and os.stdout in one pipe: what it says and its code.
@(private)
command_said :: proc(t:^testing.T,path:string,args:[]string) -> (said:string,code:int) {
    all:=make([dynamic]string,context.temp_allocator)
    append(&all,..args)
    append(&all,"--store",path)
    r,w,e:=os.pipe()
    if !testing.expect(t,e==nil) {return "",-1}
    defer os.close(r)
    sync.mutex_lock(&command_lock)
    defer sync.mutex_unlock(&command_lock)
    out,err:=os.stdout,os.stderr
    os.stdout,os.stderr=w,w
    code=run(all[:])
    os.stdout,os.stderr=out,err
    os.close(w)
    data:=make([]u8,16384,context.temp_allocator)
    n,_:=os.read(r,data)
    return string(data[:n]),code
}

// An account is made by the command that asks for it alone, and only where a
// person reads its recovery code.
@(test)
signup_needs_a_terminal :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-signup")
    if folder=="" {return}
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/hub",folder),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    a,game:=fmt.tprintf("%s/a/store",folder),fmt.tprintf("%s/game",folder)
    os.make_directory_all(game)
    command(t,a,{"init","--project",game})

    // Only the names of the device, with no account and no server asked.
    said,code:=command_said(t,a,{"whoami","Ana","mac"})
    testing.expect(t,code==0 && strings.contains(said,"Ana on mac") && !strings.contains(said,"@"),said)
    for args in ([][]string{{"push","--project",game},{"push","--wip","--project",game},{"whoami"}}) {
        said,code=command_said(t,a,args)
        testing.expectf(t,code==1,"%v: %s",args,said)
    }
    said,code=command_said(t,a,{"signup","--handle","ana","--server",server})
    testing.expect(t,code==1 && strings.contains(said,"interactive terminal") && !strings.contains(said,"Recovery code:"),said)
    account(t,a,server,"ana") // the handle and the device are free: nothing was made
    said,code=command_said(t,a,{"login"})
    testing.expect(t,code==0 && strings.contains(said,"@ana") && !strings.contains(said,"ecovery"),said)
}

@(test)
join_asks_for_a_handle_and_the_server_of_the_link :: proc(t:^testing.T) {
    for c in ([]struct {text,host:string,ok:bool}{
        {"AAAA-BBBB-CCCC","",true},{" https://kai.mirai.net.ar/invite/AAAA-BBBB-CCCC ","kai.mirai.net.ar",true},
        {"https://kai.mirai.net.ar:443/invite/AAAA-BBBB-CCCC/?x=1","kai.mirai.net.ar",true},
        {"http://localhost:8080/invite/AAAA-BBBB-CCCC#x","localhost:8080",true},
        {"https://kai.mirai.net.ar@evil.test/invite/AAAA-BBBB-CCCC","",false},
        {"https://evil.test/kai.mirai.net.ar/invite/AAAA-BBBB-CCCC","",false},
        {"https:///invite/AAAA-BBBB-CCCC","",false},{"https://a.test/invite/","",false},
    }) {
        _,host,ok:=invite_parse(c.text)
        testing.expectf(t,ok==c.ok && (!ok || host==c.host),"%s: %q %v",c.text,host,ok)
    }
    folder:=base.test_folder(t,"kai-join")
    if folder=="" {return}
    sv:hub.Server
    why,started:=hub.server_start(&sv,{root=fmt.tprintf("%s/hub",folder),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,started,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    a,b:=fmt.tprintf("%s/a/store",folder),fmt.tprintf("%s/b/store",folder)
    account(t,a,server,"ana")
    command(t,a,{"team","new","studio"})
    invite:=command(t,a,{"team","invite","studio","--uses","2"})
    link:=fmt.tprintf("https://other.test/invite/%s",invite)
    // The link of another web names no server: neither the official one nor that of the login gets the code.
    said,code:=command_said(t,b,{"join",link,"--handle","ben"})
    testing.expect(t,code==1 && strings.contains(said,"--server") && strings.contains(said,"other.test"),said)
    said,code=command_said(t,a,{"join",link})
    testing.expect(t,code==1 && strings.contains(said,"--server"),said)
    said,code=command_said(t,b,{"join",invite,"--server",server})
    testing.expect(t,code==1 && strings.contains(said,"--handle"),said)
    said,code=command_said(t,b,{"join",link,"--handle","ben","--server",server})
    testing.expect(t,code==0 && strings.contains(said,"Joined studio") && strings.contains(said,"no recovery code"),said)
    // One that is spent makes no account.
    once:=command(t,a,{"team","invite","studio","--uses","1"})
    c,d:=fmt.tprintf("%s/c/store",folder),fmt.tprintf("%s/d/store",folder)
    said,code=command_said(t,c,{"join",once,"--handle","@cai","--server",server})
    testing.expect(t,code==0 && strings.contains(said,"@cai has no recovery code"),said)
    said,code=command_said(t,d,{"join",once,"--handle","dan","--server",server})
    testing.expect(t,code==1 && !strings.contains(said,"no recovery code"),said)
    account(t,d,server,"dan")
    // With an account it needs neither, and says nothing of a code.
    said,code=command_said(t,b,{"join",invite})
    testing.expect(t,!strings.contains(said,"no recovery code") && !strings.contains(said,"--handle"),said)
}

@(test)
invite_use_limits :: proc(t:^testing.T) {
    a:Args
    testing.expect_value(t,args_read("members",{"invite","--uses","65535"},&a),0)
    testing.expect(t,a.uses_given && a.uses==65535)
    testing.expect_value(t,args_read("team",{"invite","studio","--uses","0"},&a),0)
    testing.expect(t,a.uses_given && a.uses==0)
    for args in ([][]string{{"members","invite","--uses","-1"},{"members","invite","--uses","65536"},{"members","add","@gus","--uses","0"}}) {
        testing.expect_value(t,refused(args),2)
    }
}
