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
    missing:=sv.accounts.db==nil
    accounts_close(&sv.accounts)
    if why!="" {
        hub.problem(v,"%s",why)
    } else if missing {
        verify_linked(v)
    }
    if sv.blobs.list!=nil {verify_releases(v,sv)}
    verify_matches(v)
}

// The first team with a member of an account, which no accounts.db holds.
@(private)
verify_linked :: proc(v:^hub.Verify) {
    teams,_:=authority.teams_list(v.sv.backing)
    for team in teams {
        o,_:=authority.team_read(v.sv.backing,team)
        for m in o.members {
            if _,e:=authority.user_read(v.sv.backing,m.user);e==.None {continue}
            hub.problem(v,"accounts.db missing for account-linked team %s",hub.id_text(team))
            return
        }
    }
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
            owners,oe:=release_objects(b,&entry)
            if oe!=.None {hub.problem(v,"%s: invalid release object keys",name);continue}
            for &a,i in entry.artifacts[:entry.artifact_count] {
                key:=Object_Key{owners[i],a.digest}
                if object_verify(sv,key,i64(a.size))!=.None {
                    hub.problem(v,"%s release %s: artifact %s missing or corrupt",
                            name,hub.id_text(entry.release_id),hub.id_text(a.digest))
                }
            }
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
