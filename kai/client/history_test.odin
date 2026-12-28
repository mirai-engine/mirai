package client

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:store"

// A machine in a team of its own server, with a project whose main is
// pushed at one commit.
@(private)
Teamed_Solo :: struct {
    x:Solo,
    sv:hub.Server,
    link:remote.Link,
    team:vcs.Team_Id,
    first:vcs.Revision,
}

@(private)
teamed_open :: proc(t:^testing.T,y:^Teamed_Solo,name:string) -> bool {
    if !solo_open(t,&y.x,name) {return false}
    x:=&y.x
    why,ok:=hub.server_start(&y.sv,{root=strings.concatenate({x.root,"-server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true,cache_quota=hub.CACHE_QUOTA})
    if !testing.expectf(t,ok,"the server starts: %s",why) {return false}
    remote.machine_profile_set(&x.m,"Ana","laptop")
    team,e:=test_team(&x.m,hub.server_name(&y.sv,fmt.tprintf("127.0.0.1:%d",y.sv.port)),"studio",y.sv.operator)
    if !testing.expectf(t,e==.None,"team: %s",x.m.why) {return false}
    y.team=team
    y.link,e=project_join(&x.p,&x.m,authority.team_owner(team),.Private)
    if !testing.expectf(t,e==.None,"join: %s",x.m.why) {return false}
    y.first,_,e=push(&x.p,&x.m,{},nil)
    return testing.expectf(t,e==.None,"push: %s",x.m.why)
}

@(private)
teamed_close :: proc(y:^Teamed_Solo) {
    solo_close(&y.x)
    hub.server_stop(&y.sv)
}

// A line of count commits made now over from, as a machine that worked for long has it.
@(private)
line_make :: proc(t:^testing.T,x:^Solo,from:vcs.Revision,count:int,loc:=#caller_location) -> vcs.Revision {
    base,e:=vcs.commit_get(&x.s,from,context.temp_allocator)
    at,now:=from,time.now()._nsec
    for k in 0..<count {
        c:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),author=x.m.identity.key,created=now+i64(k),written=now+i64(k),parents={at},tree=base.tree,description=fmt.tprintf("%d",k)}
        if e==.None {at,e=vcs.commit_put(&x.s,&c,&x.m.identity)}
    }
    testing.expectf(t,e==.None && store.commit(&x.s)==.None,"a line of %d: %v",count,e,loc=loc)
    return at
}

// What holds what is told over a history of any length: a commit far under
// main needs no backup, and a working copy that far behind has nothing of its own.
@(test)
a_long_history_is_told_whole :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-long") {return}
    x:=&y.x
    LONG :: 1200
    tip:=line_make(t,x,y.first,LONG)
    testing.expect(t,reaches(&x.s,{tip},y.first) && !reaches(&x.s,{y.first},tip))
    testing.expect_value(t,branch_new(&x.p,&x.m,"old"),vcs.Error.None)
    solo_switch(t,x,"main")
    _,e:=switch_to(&x.p,&x.m,{parents={tip},onto="main"},nil)
    testing.expect_value(t,e,vcs.Error.None)
    state:=project_sync_state(&x.s,&x.m,x.root)
    testing.expectf(t,state.sync==.Ahead,"%v",state.sync)
    _,_,pe:=push(&x.p,&x.m,{},nil)
    testing.expectf(t,pe==.None,"push: %s",x.m.why)
    _,line,pending:=backup_pending(&x.s,&x.m,x.root)
    testing.expectf(t,!pending,"main holds every line: %s",hex(line[:4]))
    // On no branch, where main was: a pull takes main, and nothing here is lost by it.
    _,e=switch_to(&x.p,&x.m,{parents={y.first}},nil)
    testing.expect_value(t,e,vcs.Error.None)
    state=project_sync_state(&x.s,&x.m,x.root)
    testing.expectf(t,state.sync==.Behind,"%v",state.sync)
    _,_,pending=backup_pending(&x.s,&x.m,x.root)
    testing.expect(t,!pending)
    // One commit over it is all that is this machine's.
    write(t,x.root,"mine.txt","mine\n")
    mine:=solo_commit(t,x,"mine")
    state=project_sync_state(&x.s,&x.m,x.root)
    testing.expectf(t,state.sync==.Diverged,"%v",state.sync)
    _,line,pending=backup_pending(&x.s,&x.m,x.root)
    testing.expect(t,pending && line==mine)
}

// A device with more lines than its server keeps heads for: the newest are
// kept, backups come to an end, and a push neither waits for room nor takes
// any.
@(test)
more_lines_than_a_device_keeps_come_to_rest :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-many-lines") {return}
    x:=&y.x
    heads :: proc(y:^Teamed_Solo) -> []authority.Head {
        refs,_:=authority.refs_kept(y.sv.backing,y.link.repo)
        return refs.heads[:]
    }
    // What another folder of the device backed up first.
    OTHERS :: 10
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&x.m,&se),vcs.Error.None) {return}
    for _ in 0..<OTHERS {testing.expect_value(t,remote.push_head(&se,&x.s,y.link.repo,line_make(t,x,y.first,1),{y.first}),vcs.Error.None)}
    remote.session_close(&se)
    LINES :: authority.HEADS_DEVICE_MAX+6
    made:[LINES]vcs.Revision
    for &at,i in made {
        at=line_make(t,x,y.first,1)
        _,e:=switch_to(&x.p,&x.m,{parents={at},onto=""},nil)
        if e==.None {e=branch_new(&x.p,&x.m,fmt.tprintf("line%d",i))}
        testing.expectf(t,e==.None,"line %d: %v %s",i,e,x.m.why)
    }
    sent:=0
    teams_sync(&x.m)
    for ;sent<=2*LINES;sent+=1 {
        l,line:=backup_pending(&x.s,&x.m,x.root) or_break
        _,e:=backup(&x.s,&x.m,l,line)
        if !testing.expectf(t,e==.None,"backup: %s",x.m.why) {return}
    }
    testing.expectf(t,sent==authority.HEADS_DEVICE_MAX,"%d backups for %d lines",sent,LINES)
    kept:=heads(&y)
    testing.expect_value(t,len(kept),authority.HEADS_DEVICE_MAX)
    for at in made[LINES-authority.HEADS_DEVICE_MAX:] {
        found:=false
        for h in kept {found||=h.target==at}
        testing.expect(t,found,"a newest line is kept")
    }

    // The push of a new line, with every head taken.
    solo_switch(t,x,"main")
    write(t,x.root,"more.txt","more\n")
    revision,pushed,e:=push(&x.p,&x.m,{closing="more"},nil)
    testing.expectf(t,e==.None && pushed.branch=="main","push: %s",x.m.why)
    refs,_:=authority.refs_kept(y.sv.backing,y.link.repo)
    testing.expect(t,authority.refs_branch(&refs,"main")==revision && len(refs.heads)==authority.HEADS_DEVICE_MAX,"no line went for it")
    _,_,pending:=backup_pending(&x.s,&x.m,x.root)
    testing.expect(t,!pending)
}

// The log of a path is of the commits that touched the file, under the names
// it had before a move and an edit in one commit, or what is in the folder. A
// merge that took it from one side is none of them.
@(test)
a_log_of_a_path_follows_the_file :: proc(t:^testing.T) {
    x:Solo
    if !solo_open(t,&x,"kai-log-path") {return}
    defer solo_close(&x)
    LINES :: "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
    write(t,x.root,"art/hero.txt",LINES)
    solo_commit(t,&x,"made")
    write(t,x.root,"other.txt","other\n")
    solo_commit(t,&x,"other")
    write(t,x.root,"art/hero.txt",LINES+"eleven\n")
    solo_commit(t,&x,"edited")
    testing.expect(t,os.remove(strings.concatenate({x.root,"/art/hero.txt"},context.temp_allocator))==nil)
    write(t,x.root,"people/hero_new.txt",LINES+"eleven\ntwelve\n")
    solo_commit(t,&x,"moved and edited")
    branch_new(&x.p,&x.m,"side")
    write(t,x.root,"people/hero_new.txt",LINES+"eleven\ntwelve\nthirteen\n")
    solo_commit(t,&x,"on the side")
    solo_switch(t,&x,"main")
    write(t,x.root,"other.txt","other, again\n")
    solo_commit(t,&x,"other again")
    _,e:=merge(&x.p,&x.m,"side",nil)
    testing.expectf(t,e==.None,"merge: %s",x.m.why)
    // hero_new.txt goes for a file of its own at the first name.
    write(t,x.root,"art/hero.txt","another\n")
    solo_commit(t,&x,"another at that name")
    for c in ([]struct {path:string,limit:int,says,paths:string}{
        {"people/hero_new.txt",0,"on the side, moved and edited, edited, made","people/hero_new.txt, people/hero_new.txt, art/hero.txt, art/hero.txt"},
        {"people/hero_new.txt",2,"on the side, moved and edited","people/hero_new.txt, people/hero_new.txt"},
        {"people",0,"on the side, moved and edited","people, people"},
        {"other.txt",0,"other again, other","other.txt, other.txt"},
        {"nope.txt",0,"",""},
        {"peop",0,"",""},
    }) {
        rows:=make([dynamic]Log_Row,context.temp_allocator)
        e=log(&x.p.workspace,&x.m,c.limit,&rows,path=c.path)
        names,paths:=make([dynamic]string,context.temp_allocator),make([dynamic]string,context.temp_allocator)
        for row in rows {
            append(&names,row.commit.description)
            append(&paths,row.path)
        }
        says:=strings.join(names[:],", ",context.temp_allocator)
        testing.expectf(t,e==.None && says==c.says && strings.join(paths[:],", ",context.temp_allocator)==c.paths,"%s: %v %s; %v",c.path,e,says,paths)
        for row,i in rows[:max(len(rows)-1,0)] {testing.expectf(t,len(row.parents)==1 && row.parents[0]==rows[i+1].revision,"%s: %d stands on the next",c.path,i)}
    }
}

// A protected branch stays when main takes it in, here and on the server; one
// that is not goes, as ever.
@(test)
a_protected_branch_stays_when_main_takes_it_in :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-protect") {return}
    x:=&y.x
    for name in ([]string{"here","there","plain"}) {
        solo_switch(t,x,"main")
        branch_new(&x.p,&x.m,name)
        write(t,x.root,fmt.tprintf("%s.txt",name),name)
        solo_commit(t,x,name)
        _,_,e:=push(&x.p,&x.m,{},nil)
        testing.expectf(t,e==.None,"push %s: %s",name,x.m.why)
    }
    solo_switch(t,x,"main")
    testing.expect_value(t,branch_protect(&x.p,&x.m,"here",true),vcs.Error.None)
    testing.expect_value(t,team_branch_protect(&x.m,y.link,"there",true),vcs.Error.None)
    testing.expect(t,branch_protect(&x.p,&x.m,"nope",true)==.Invalid_Argument && strings.contains(x.m.why,"no branch"))
    testing.expect(t,team_branch_protect(&x.m,y.link,"nope",true)==.Missing && strings.contains(x.m.why,"no branch"))
    testing.expect_value(t,team_branch_protect(&x.m,y.link,"main",true),vcs.Error.Invalid_Argument)
    for name in ([]string{"here","there","plain"}) {
        _,e:=merge(&x.p,&x.m,name,nil)
        testing.expectf(t,e==.None,"merge %s: %s",name,x.m.why)
    }
    _,_,pe:=push(&x.p,&x.m,{},nil)
    testing.expectf(t,pe==.None,"push: %s",x.m.why)
    report,re:=branch_report(&x.p,&x.m)
    testing.expect_value(t,re,vcs.Error.None)
    testing.expectf(t,len(report.branches)==2 && report.branches[0].name=="here" && report.branches[0].protected && report.branches[1].name=="main" && report.branches[1].current,"%v",report.branches)
    testing.expectf(t,len(report.shared)==2 && report.shared[0].name=="main" && report.shared[1].name=="there" && report.shared[1].protected,"%v",report.shared)
    for force in ([]bool{false,true}) {
        _,e:=team_branch_remove(&x.s,&x.m,y.link,"there",force)
        testing.expectf(t,e!=.None && x.m.why!="","nobody removes it: %v",e)
    }
    testing.expect_value(t,team_branch_protect(&x.m,y.link,"there",false),vcs.Error.None)
    _,e:=team_branch_remove(&x.s,&x.m,y.link,"there",false)
    testing.expectf(t,e==.None,"%v %s",e,x.m.why)
}

// The heads of a device say which nobody goes on with; the end of those leaves
// the lines in use, and nothing for a backup to send again.
@(test)
an_abandoned_head_is_told_and_retired :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-heads") {return}
    x:=&y.x
    lost:=line_make(t,x,y.first,2)
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&x.m,&se),vcs.Error.None) {return}
    testing.expect_value(t,remote.push_head(&se,&x.s,y.link.repo,lost,{y.first}),vcs.Error.None)
    remote.session_close(&se)
    write(t,x.root,"live.txt","live\n")
    live:=solo_commit(t,x,"live")
    l,line,_:=backup_pending(&x.s,&x.m,x.root)
    _,be:=backup(&x.s,&x.m,l,line)
    testing.expectf(t,be==.None,"%s",x.m.why)
    list:=make([dynamic]Head_View,context.temp_allocator)
    testing.expect_value(t,heads(&x.p,&x.m,&list),vcs.Error.None)
    testing.expectf(t,len(list)==2 && list[0].revision==lost && list[0].abandoned && list[1].revision==live && !list[1].abandoned && list[1].description=="live","%v",list)
    live_id:=solo_text(x,live)
    for c in ([]struct {text:string,retired:int,error:vcs.Error}{{"zzzz",0,.Invalid_Argument},{"all",1,.None},{"all",0,.None},{live_id,1,.None}}) {
        n,e:=heads_retire(&x.p,&x.m,c.text)
        testing.expectf(t,n==c.retired && e==c.error,"%s: %d %v %s",c.text,n,e,x.m.why)
        _,_,pending:=backup_pending(&x.s,&x.m,x.root)
        testing.expectf(t,pending==(c.text==live_id),"%s: what is in use goes up again, and it alone",c.text)
    }
}

// A clean gives up the pushed files past its bound that no workspace stands
// on, oldest first, once the server says it holds them. What nobody pushed
// stays whole, and what went comes again when it is asked for.
@(test)
a_clean_gives_up_what_the_server_holds :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-clean") {return}
    x:=&y.x
    SIZE :: 200_000
    body :: proc(seed:u64) -> string {
        bytes:=make([]u8,SIZE,context.temp_allocator)
        at:=seed
        for &b in bytes {
            at=at*6364136223846793005+1442695040888963407
            b=u8(at>>56)
        }
        return string(bytes)
    }
    here :: proc(x:^Solo,revision:vcs.Revision,path:string) -> bool {
        c,_:=vcs.commit_get(&x.s,revision,context.temp_allocator)
        entry,_:=vcs.tree_entry(&x.s,c.tree,path)
        o,e:=store.object_open(&x.s,entry.address)
        if e!=.None {return false}
        store.object_close(&o)
        return entry.address!={}
    }
    versions:[4]vcs.Revision
    for &v,i in versions {
        write(t,x.root,"big.bin",body(u64(i)+1))
        e:vcs.Error
        v,_,e=push(&x.p,&x.m,{closing=fmt.tprintf("v%d",i)},nil)
        testing.expectf(t,e==.None,"push: %s",x.m.why)
    }
    branch_new(&x.p,&x.m,"mine")
    write(t,x.root,"mine.bin",body(100))
    mine:=solo_commit(t,x,"mine")
    write(t,x.root,"mine.bin",body(101))
    solo_commit(t,x,"mine, later")
    solo_switch(t,x,"main")

    now:=time.now()._nsec+2*i64(store.GRACE)
    // files: of versions[0..3], here after it.
    Case :: struct {max:i64,evicted:int,files:[4]bool}
    for c in ([]Case{{CACHE_MAX,0,{true,true,true,true}},{2*SIZE+SIZE/2,1,{false,true,true,true}},{0,2,{false,false,false,true}},{0,0,{false,false,false,true}}}) {
        cleaned,e:=clean(&x.s,&x.m,now,cache_max=c.max)
        testing.expectf(t,e==.None && !cleaned.swept.busy && cleaned.unasked==0,"%v %v",e,cleaned)
        for v,i in versions {testing.expectf(t,here(x,v,"big.bin")==c.files[i],"max %d: version %d %v",c.max,i,cleaned)}
        testing.expectf(t,cleaned.evicted==c.evicted,"max %d: %v",c.max,cleaned)
    }
    testing.expect(t,here(x,mine,"mine.bin"),"what nobody pushed stays")
    if !testing.expectf(t,files_ensure(&x.p,&x.m,versions[0])==.None && here(x,versions[0],"big.bin"),"it comes again: %s",x.m.why) {return}
    testing.expect_value(t,restore(&x.p.workspace,versions[0],{"big.bin"},nil),vcs.Error.None)
    testing.expect(t,read_text(x.root,"big.bin")==body(1))
    testing.expect_value(t,restore(&x.p.workspace,versions[3],nil,nil),vcs.Error.None)
    solo_switch(t,x,"mine")
    testing.expect(t,read_text(x.root,"mine.bin")==body(101))
}

// Of a partial workspace a clean keeps the files it has on disk, and gives up
// those its list leaves out once they left it: main holds them. Their entries
// stay, and so do the files no server holds.
@(test)
a_clean_gives_up_what_a_partial_workspace_leaves_out :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-clean-partial") {return}
    x:=&y.x
    here :: proc(x:^Solo,path:string) -> (listed,held:bool) {
        c,_:=vcs.commit_get(&x.s,vcs.repo_working(&x.p.workspace.repo),context.temp_allocator)
        entry,_:=vcs.tree_entry(&x.s,c.tree,path)
        o,e:=store.object_open(&x.s,entry.address)
        if e==.None {store.object_close(&o)}
        return entry.address!={},e==.None
    }
    for path in ([]string{"assets/hero.txt","levels/one.txt","levels/two.txt"}) {write(t,x.root,path,strings.repeat(path,4000,context.temp_allocator))}
    _,_,e:=push(&x.p,&x.m,{closing="files"},nil)
    testing.expectf(t,e==.None,"push: %s",x.m.why)
    write(t,x.root,"levels/mine.txt",strings.repeat("nobody else's",4000,context.temp_allocator))
    solo_commit(t,x,"mine")
    now:=time.now()._nsec+2*i64(store.GRACE)
    check :: proc(t:^testing.T,x:^Solo,now:i64,what:string,evicted:int,levels:bool,loc:=#caller_location) {
        cleaned,ce:=clean(&x.s,&x.m,now,cache_max=0)
        testing.expectf(t,ce==.None && cleaned.unasked==0 && cleaned.evicted==evicted,"%s: %v %v",what,ce,cleaned,loc=loc)
        for path in ([]string{"a.txt","assets/hero.txt","levels/one.txt","levels/two.txt","levels/mine.txt"}) {
            listed,held:=here(x,path)
            away:=!levels && (path=="levels/one.txt" || path=="levels/two.txt")
            testing.expectf(t,listed && held==!away,"%s: %s is listed %v, held %v",what,path,listed,held,loc=loc)
        }
    }
    check(t,x,now,"whole",0,true)
    _,e=only_set(&x.p,&x.m,{"assets","a.txt"})
    testing.expect_value(t,e,vcs.Error.None)
    check(t,x,now,"left out and still on disk",0,true)
    dropped,de:=only_drop(&x.p,&x.m)
    testing.expectf(t,de==.None && dropped==3,"%v %d",de,dropped)
    check(t,x,now,"off the disk",2,false)
    status,se:=vcs.workspace_status(&x.p.workspace,context.temp_allocator)
    testing.expectf(t,se==.None && len(status.changes)==0,"nothing changed: %v",status.changes)
    write(t,x.root,"assets/hero.txt","edited\n")
    _,_,e=push(&x.p,&x.m,{closing="without them"},nil)
    testing.expectf(t,e==.None,"a push goes on without them: %s",x.m.why)
    // The list of what is not versioned stays whatever the workspace's list
    // says: the one on disk, and the one the working copy changes.
    write(t,x.root,vcs.IGNORE_FILE,"*.pushed\n")
    pushed,_,pe:=push(&x.p,&x.m,{closing="a list"},nil)
    testing.expectf(t,pe==.None,"push: %s",x.m.why)
    write(t,x.root,vcs.IGNORE_FILE,"*.edited\n")
    snapshot(&x.p.workspace)
    cleaned,ce:=clean(&x.s,&x.m,now,cache_max=0)
    testing.expectf(t,ce==.None && cleaned.unasked==0,"%v %v",ce,cleaned)
    for revision in ([]vcs.Revision{pushed,vcs.repo_working(&x.p.workspace.repo)}) {
        c,_:=vcs.commit_get(&x.s,revision,context.temp_allocator)
        entry,_:=vcs.tree_entry(&x.s,c.tree,vcs.IGNORE_FILE)
        o,oe:=store.object_open(&x.s,entry.address)
        testing.expect_value(t,oe,store.Error.None)
        if oe==.None {store.object_close(&o)}
    }
    _,e=only_set(&x.p,&x.m,nil)
    testing.expectf(t,e==.None,"they come again: %s",x.m.why)
    for path in ([]string{"levels/one.txt","levels/two.txt"}) {testing.expect(t,read_text(x.root,path)==strings.repeat(path,4000,context.temp_allocator),path)}
}

// A server that does not answer confirms nothing: every file stays.
@(test)
a_clean_with_the_server_away_gives_up_nothing :: proc(t:^testing.T) {
    y:Teamed_Solo
    stopped:=false
    defer if stopped {solo_close(&y.x)} else {teamed_close(&y)}
    if !teamed_open(t,&y,"kai-clean-away") {return}
    x:=&y.x
    write(t,x.root,"a.txt","two\n")
    _,_,e:=push(&x.p,&x.m,{closing="two"},nil)
    testing.expectf(t,e==.None,"push: %s",x.m.why)
    hub.server_stop(&y.sv)
    stopped=true
    cleaned,ce:=clean(&x.s,&x.m,time.now()._nsec,cache_max=0)
    testing.expectf(t,ce==.None && cleaned.unasked==1 && cleaned.evicted==0,"%v %v",ce,cleaned)
    lacking,le:=remote.files_lacking(&x.s,y.first)
    testing.expect(t,le==.None && len(lacking)==0)
}

// A machine in no team clones and pulls with a token that reads, and does no
// more with it; one that reads no repository, or none, opens nothing.
@(test)
a_token_that_reads_clones_and_pulls :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-token-read") {return}
    x:=&y.x
    folder:=strings.concatenate({x.root,"-deploy"},context.temp_allocator)
    s,se:=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    m:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&m,&s),vcs.Error.None) {return}
    defer remote.machine_close(&m)
    token :: proc(t:^testing.T,y:^Teamed_Solo,scopes:authority.Scopes) -> string {
        l:remote.Session
        if remote.machine_connect(&y.x.m,&l)!=.None {return ""}
        defer remote.session_close(&l)
        secret,e:=remote.token_make(&l,y.team,scopes,"deploy",3600)
        testing.expect_value(t,e,vcs.Error.None)
        server,_:=remote.machine_server(&y.x.m,y.team)
        return remote.token_text(server,y.team,secret,remote.TOKEN_MARK)
    }
    reads:=token(t,&y,{.Read})
    _,e:=token_take(&m,"kait-nothing")
    testing.expect(t,e==.Invalid_Argument && strings.contains(m.why,"no token"))
    team,te:=token_take(&m,reads)
    if !testing.expectf(t,te==.None && team==y.team,"token: %v %s",te,m.why) {return}
    repo,re:=repo_find(&m,"studio","game")
    if !testing.expectf(t,re==.None && repo.id==y.link.repo,"%s",m.why) {return}

    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    os.unset_env(TOKEN_ENV)
    _,e=project_clone_folder(&s,&m,root,repo.id)
    testing.expect(t,e!=.None,"without its token it is nobody")
    os.remove_all(root)
    os.set_env(TOKEN_ENV,reads)
    defer os.unset_env(TOKEN_ENV)
    _,e=project_clone_folder(&s,&m,root,repo.id)
    if !testing.expectf(t,e==.None,"clone: %v %s",e,m.why) {return}
    testing.expect(t,read_text(root,"a.txt")==read_text(x.root,"a.txt"))
    write(t,x.root,"a.txt","newer\n")
    _,_,e=push(&x.p,&x.m,{closing="newer"},nil)
    testing.expectf(t,e==.None,"push: %s",x.m.why)
    _,e=project_pull_folder(&s,&m,root)
    testing.expectf(t,e==.None && read_text(root,"a.txt")=="newer\n","pull: %v %s",e,m.why)
    write(t,root,"a.txt","by nobody\n")
    _,_,e=project_push_folder(&s,&m,root)
    testing.expectf(t,e==.Unauthorized,"it reads alone: %v %s",e,m.why)
}

// A build recorded of a commit is listed by commit, platform and label, with
// the digest of its file, and forgotten; the server says what its sweep did.
@(test)
a_commit_lists_its_builds :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-artifacts") {return}
    x:=&y.x
    file:=strings.concatenate({x.root,"-build.zip"},context.temp_allocator)
    BYTES :: "what the commit became"
    testing.expect(t,os.write_entire_file(file,BYTES)==nil)
    first:=solo_text(x,y.first)
    for c in ([]struct {commit,file,platform,label:string,error:vcs.Error}{
        {first,file,"macos","",.None},{first,file,"linux","server",.None},{first,file,"linux","",.None},
        {"nope",file,"linux","",.Invalid_Argument},{first,"/nowhere/build.zip","linux","",.Io},
    }) {
        made,e:=artifact_record(&x.p,&x.m,c.commit,c.file,c.platform,c.label,0,0)
        testing.expectf(t,e==c.error && (e!=.None || made.size==len(BYTES)),"%v: %v %s",c,e,x.m.why)
    }
    listed :: proc(t:^testing.T,x:^Solo,commit,platform,label:string) -> []Artifact_Report {
        list:=make([dynamic]Artifact_View,context.temp_allocator)
        e:=artifacts(&x.p,&x.m,commit,platform,label,&list)
        testing.expectf(t,e==.None,"%v %s",e,x.m.why)
        return artifacts_report(list[:])
    }
    all:=listed(t,x,"","","")
    testing.expectf(t,len(all)==3 && all[0].platform=="macos" && all[0].commit==first && all[0].size==len(BYTES) && len(all[0].digest)==64 && all[0].by=="Ana@laptop","%v",all)
    testing.expect_value(t,len(listed(t,x,first,"linux","")),2)
    testing.expect_value(t,len(listed(t,x,"","linux","server")),1)
    for expect in ([]bool{true,false}) {
        dropped,e:=artifact_drop(&x.p,&x.m,first,"macos","")
        testing.expectf(t,e==.None && dropped==expect,"%v %v",e,dropped)
    }
    testing.expect_value(t,len(listed(t,x,"","","")),2)

    stats,e:=server_stats(&x.m,y.team)
    testing.expect(t,e==.None && stats.at==0)
    hub.server_sweep(&y.sv,time.now())
    stats,e=server_stats(&x.m,y.team)
    report:=server_stats_report(stats)
    testing.expectf(t,e==.None && report.at>0 && report.stores>0 && report.reason=="","%v %v",e,report)
}

// What --json prints reads as JSON, with the words and values a program goes by.
@(test)
a_report_reads_as_json :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-json") {return}
    x:=&y.x
    write(t,x.root,"a.txt","one, \"edited\"\n")
    status,e:=status_report(&x.p,&x.m)
    testing.expect_value(t,e,vcs.Error.None)
    text,je:=report_json(status)
    testing.expect_value(t,je,vcs.Error.None)
    read:Status_Report
    testing.expectf(t,json.unmarshal_string(text,&read,allocator=context.temp_allocator)==nil,"%s",text)
    testing.expectf(t,read.branch=="main" && read.sync=="ahead" && read.shared=="main" && read.can_push && read.working.author=="Ana@laptop" && len(read.files)==1 && read.files[0].path=="a.txt" && read.files[0].change=="modified","%s",text)
    rows:=make([dynamic]Changed,context.temp_allocator)
    working:=vcs.repo_working(&x.p.workspace.repo)
    changes(&x.p.workspace,working,&rows)
    d:File_Detail
    file_detail(&x.p.workspace,working,"a.txt",&d)
    file:=file_detail_report(rows[0],&d,true)
    testing.expectf(t,file.kind=="text" && file.added==1 && file.removed==5 && len(file.rows)==6 && file.rows[0].change=="removed","%v",file)

    revision,pushed,pe:=push(&x.p,&x.m,{closing="second"},nil)
    testing.expect_value(t,pe,vcs.Error.None)
    sent:=sent_report(&x.p,revision,pushed)
    testing.expectf(t,sent.commit==solo_text(x,revision) && sent.branch=="main" && sent.chunks>0,"%v",sent)
    logged,le:=log_report(&x.p,&x.m,0)
    testing.expect_value(t,le,vcs.Error.None)
    text,_=report_json(logged)
    commits:[]Commit_Report
    testing.expectf(t,json.unmarshal_string(text,&commits,allocator=context.temp_allocator)==nil,"%s",text)
    if !testing.expectf(t,len(commits)==3,"%s",text) {return}
    testing.expect(t,commits[0].working && commits[1].description=="second" && commits[1].branches[0]=="main" && commits[1].author=="Ana@laptop" && commits[1].parents[0]==commits[2].revision)
    testing.expect(t,abs(commits[1].written-time.now()._nsec/NS_PER_MS)<60_000,"a time is in ms")
    pulled,ue:=pull(&x.p,&x.m,"",nil)
    report:=pull_report(&x.p,pulled)
    testing.expectf(t,ue==.None && report.up_to_date && report.branch=="main" && report.commit!="","%v",report)
}

// No command makes an account but the one that asks for it.
@(test)
a_push_with_no_account_asks_to_sign_in :: proc(t:^testing.T) {
    x:Solo
    if !solo_open(t,&x,"kai-first-push") {return}
    defer solo_close(&x)
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s-hub",x.root),host="127.0.0.1",port=-1,open=true})
    if !testing.expect(t,ok,why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    old,set:=os.lookup_env(vcs.SERVER_ENV,context.temp_allocator)
    if !testing.expect(t,os.set_env(vcs.SERVER_ENV,server)==nil) {return}
    defer if set {os.set_env(vcs.SERVER_ENV,old)} else {os.unset_env(vcs.SERVER_ENV)}
    local,_:=status_report(&x.p,&x.m)
    testing.expect(t,local.server=="" && local.owner=="" && len(local.repo_id)==32)
    for public in ([]bool{false,true}) {
        x.m.why=""
        _,_,e:=push(&x.p,&x.m,{public=public},nil)
        testing.expectf(t,e==.Unauthorized && strings.contains(x.m.why,"kai login"),"%v %s",e,x.m.why)
    }
    _,_,we:=wip_push(&x.p,&x.m)
    testing.expect(t,we!=.None)
    _,linked:=remote.machine_link_of(&x.m,x.p.workspace.repo.id)
    testing.expect(t,!linked && x.m.user_id=={} && x.m.server=="" && x.m.handle=="")
    testing.expect(t,authority.user_of(sv.backing,x.m.identity.key)=={},"the server knows nothing of this device")
}

// A store another version of Kai wrote to keeps all it holds.
@(test)
a_clean_drops_nothing_beside_a_record_it_does_not_read :: proc(t:^testing.T) {
    x:Solo
    if !solo_open(t,&x,"kai-later-clean") {return}
    defer solo_close(&x)
    // The other version runs apart: a sweep touches no pack of a store still open.
    other,oe:=store.open(x.s.root)
    if !testing.expect_value(t,oe,store.Error.None) {return}
    held,_:=store.put(&other,transmute([]u8)string("a later record names it"))
    p,_:=store.put_begin(&other)
    store.put_write(&p,held[:])
    head:=transmute(vcs.Meta)vcs.object_meta(.Commit)
    head.version+=1
    meta:=transmute([size_of(vcs.Meta)]u8)head
    record,_,pe:=store.put_finish(&p,meta[:])
    testing.expect_value(t,pe,store.Error.None)
    testing.expect_value(t,store.ref_set(&other,"kai-later","tip",record),store.Error.None)
    store.close(&other)
    later:=time.now()._nsec+i64(2*24*time.Hour)
    before,_:=store.usage(&x.s)
    cleaned,e:=clean(&x.s,&x.m,later)
    testing.expectf(t,e==.Corrupt && cleaned.swept=={},"%v %v",e,cleaned.swept)
    _,e=sweep(&x.s)
    testing.expect_value(t,e,vcs.Error.Corrupt)
    after,_:=store.usage(&x.s)
    testing.expect(t,after.packs>=before.packs && after.bytes>=before.bytes)
    testing.expect(t,store.chunk_here(&x.s,held) && store.chunk_here(&x.s,record))
    // What kept it was the record alone.
    testing.expect_value(t,store.ref_remove(&x.s,"kai-later","tip"),store.Error.None)
    cleaned,e=clean(&x.s,&x.m,later)
    testing.expectf(t,e==.None && !store.chunk_here(&x.s,held),"%v %v",e,cleaned.swept)
}

@(test)
abandoned_backups_end_on_drop_and_undo :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-end-backups") {return}
    x:=&y.x
    for remove in ([2]bool{true,false}) {
        write(t,x.root,"draft.txt","temporary")
        revision:=solo_commit(t,x,"temporary")
        _,e:=backup(&x.s,&x.m,y.link,revision)
        testing.expect_value(t,e,vcs.Error.None)
        testing.expect_value(t,len(kept_refs(&y).heads),1)
        if remove {_,e=drop(&x.p,&x.m,solo_text(x,revision),nil)} else {_,e=undo(&x.p.workspace,&x.m,1,"",nil)}
        testing.expect_value(t,e,vcs.Error.None)
        testing.expect_value(t,len(kept_refs(&y).heads),0)
    }
}
