package client

import "core:fmt"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/remote"

Device_Work :: struct {
    key:vcs.Key,
    device:string,
    target,wip:vcs.Revision,
    commits:int,
    at,wip_at:i64,
}

// Device keys, never display names, establish account ownership. A WIP
// can subsume the backup of its parent. Keep that parent available to pull
// without integrating the uncommitted changes.
own_device_work :: proc(p:^Project,t:^remote.Machine) -> []Device_Work {
    r:=&p.workspace.repo
    if t==nil || t.user_id=={} {return nil}
    l,ok:=remote.machine_link_of(t,r.id)
    if !ok || l.server!=t.server {return nil}
    u,e:=remote.machine_user(t)
    if e!=.None || u.id!=t.user_id {return nil}
    refs,re:=remote.machine_refs(t,l.repo)
    if re!=.None || len(refs.heads)==0 {return nil}
    working:=vcs.repo_working(r)
    g:=graph_of(r.s,{working})
    out:=make([dynamic]Device_Work,context.temp_allocator)
    for d in u.devices {
        if d.revoked || d.key==t.identity.key {continue}
        x:=Device_Work{device=d.name,key=d.key}
        for h in refs.heads {
            if h.key!=d.key || vcs.graph_extend(&g,r.s,{h.target})!=.None || vcs.graph_is_ancestor(&g,h.target,working) {continue}
            at:=h.target
            if c,wip:=wip_commit(r.s,at);wip {
                if x.wip=={} || h.at>x.wip_at {x.wip,x.wip_at=at,h.at}
                if len(c.parents)==0 {continue}
                at=c.parents[0]
            }
            if vcs.graph_is_ancestor(&g,at,working) || x.target!={} && h.at<x.at {continue}
            x.target,x.at=at,h.at
        }
        if x.target!={} {
            seen:=make([]bool,len(g.revisions),context.temp_allocator)
            ahead:=make([dynamic]vcs.Revision,context.temp_allocator)
            if vcs.graph_mark(&g,{working},seen)!=.None || vcs.graph_mark(&g,{x.target},seen,&ahead)!=.None {continue}
            x.commits=len(ahead)
        }
        if x.commits>0 || x.wip!={} {append(&out,x)}
    }
    return out[:]
}

@(private)
device_name :: proc(o:^remote.Directory,key:vcs.Key) -> string {
    for m in o.members {for d in m.user.devices {if d.key==key {return d.name}}}
    return ""
}

@(private)
own_target :: proc(p:^Project,t:^remote.Machine,wip:bool) -> (at:vcs.Revision,name:string,error:vcs.Error) {
    choices:=make([dynamic]string,context.temp_allocator)
    for x in own_device_work(p,t) {
        target:=wip?x.wip:x.target
        if target=={} {continue}
        at,name=target,x.device
        append(&choices,fmt.tprintf("%s pull %s%s",vcs.PROGRAM,wip?"--wip ":"",name))
    }
    if len(choices)>1 {
        t.why=fmt.tprintf("several devices have work: choose %s",strings.join(choices[:]," or ",context.temp_allocator))
        return {},"",.Invalid_Argument
    }
    return
}

// Refresh only this workspace's server state. Local status and history
// remain available when the server is offline.
refresh :: proc(p:^Project,t:^remote.Machine) -> vcs.Error {
    l,ok:=remote.machine_link_of(t,p.workspace.repo.id)
    if !ok {return .None}
    se:remote.Session
    repo_connect(t,l,&se,within=BACKUP_WAIT) or_return
    defer remote.session_close(&se)
    _,e:=refs_sync(t,&se,l)
    return e
}
