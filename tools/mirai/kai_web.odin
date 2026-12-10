package main

import "core:fmt"
import ka "mirai:cook/kai"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:store"

KAI_WEB_USAGE :: "kai org web [<org | server host:port#key>] [--store S]"

// mirai kai org web: prints a link that signs a browser in on a server's web
// view as this device, once and within minutes, named by the server or by an
// org of this machine on it (its one org when none is named). There the
// browser sees what this device's role in each org of that server lets it see.
kai_web :: proc(store_root:string,args:[]string) -> int {
    if len(args)>1 {
        fmt.eprintfln("Usage: mirai %s",KAI_WEB_USAGE)
        return 2
    }
    root:=store_root!=""?store_root:store.default_root(context.temp_allocator)
    s,se:=store.open(root)
    if se!=.None {
        fmt.eprintfln("mirai kai org web: the store at %s does not open (%v): give another with --store",root,se)
        return 1
    }
    defer store.close(&s)
    t:remote.Team
    if remote.team_open(&t,&s)!=.None {
        fmt.eprintfln("mirai kai org web: %s",t.why)
        return 1
    }
    defer remote.team_close(&t)
    l:remote.Session
    defer remote.session_close(&l)
    if len(args)==1 {
        if _,_,named:=kai.server_parse(args[0]);named {
            if e:=remote.session_open(&l,args[0],t.identity);e!=.None {
                fmt.eprintfln("mirai kai org web: %s",remote.session_why(&l,e))
                return 1
            }
        }
    }
    if l.c==nil {
        org:kai.Org_Id
        if len(args)==1 {
            e:kai.Error
            if org,e=ka.org_find(&t,args[0]);e!=.None {
                fmt.eprintfln("mirai kai org web: %s, or name the server as host:port#key",t.why)
                return 1
            }
        } else if ids:=remote.team_org_ids(&t);len(ids)==1 {
            org=ids[0]
        } else {
            fmt.eprintfln("mirai kai org web: this machine is in %d orgs: name one (mirai kai org list)",len(ids))
            return 1
        }
        if remote.team_connect(&t,org,&l)!=.None {
            fmt.eprintfln("mirai kai org web: %s",t.why)
            return 1
        }
    }
    link,e:=remote.web_link(&l)
    if e!=.None {
        fmt.eprintfln("mirai kai org web: %s",remote.session_why(&l,e))
        return 1
    }
    fmt.println(link)
    fmt.printfln("It signs a browser in once, within %d minutes, as this machine: keep it to yourself.",hub.LINK_SECONDS/60)
    return 0
}
