package service

import "core:strings"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"

@(private)
service_verify :: proc(data:rawptr,v:^hub.Verify) {
    sv:=(^Service)(data)
    sv.server=&v.sv
    why:=accounts_open(&sv.accounts,sv.root,true)
    accounts_close(&sv.accounts)
    if why!="" {hub.problem(v,"%s",why)}
    verify_releases(v,sv)
    verify_matches(v)
}

@(private)
verify_releases :: proc(v:^hub.Verify,sv:^Service) {
    b:=sv.backing
    names,e:=b.list(b.data,RELEASE_PREFIX,context.temp_allocator)
    if e!=.None {hub.problem(v,"release documents do not list");return}
    for name in names {
        game:online.Game_Id
        if !strings.has_prefix(name,RELEASE_PREFIX) ||
           !kai.hex_parse(name[len(RELEASE_PREFIX):],game[:]) ||
           name[len(RELEASE_PREFIX):]!=hub.id_text(game) {
            hub.problem(v,"invalid release document name %s",name)
            continue
        }
        d,de:=release_read(b,game)
        if de!=.None {hub.problem(v,"%s: %s",name,authority.error_text(de));continue}
        for &entry in d.releases {
            // Whether what is there reads whole, the server's own check of its stores says.
            r,te:=hub.releases_take(sv,d.publisher)
            defer hub.releases_done(sv,r)
            h:=holding_make()
            lacking:=1
            if te==.None {lacking,te=holding_add(&h,r.s,&entry.manifest)}
            if te!=.None || lacking>0 {hub.problem(v,"%s release %s: some of its files are not there",name,hub.id_text(entry.release_id))}
        }
    }
}

@(private)
verify_matches :: proc(v:^hub.Verify) {
    b:=v.sv.backing
    names,e:=b.list(b.data,MATCH_PREFIX,context.temp_allocator)
    if e!=.None {hub.problem(v,"match documents do not list");return}
    for name in names {
        id:online.Match_Id
        if !strings.has_prefix(name,MATCH_PREFIX) ||
           !kai.hex_parse(name[len(MATCH_PREFIX):],id[:]) ||
           name[len(MATCH_PREFIX):]!=hub.id_text(id) {
            hub.problem(v,"invalid match document name")
            continue
        }
        if _,_,err:=match_read(b,id);err!=.None {
            hub.problem(v,"%s: %s",name,authority.error_text(err))
        }
    }
}
