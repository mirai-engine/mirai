package client

import "core:os"
import "core:time"
import "core:strings"
import "mirai:kai/authority"
import vcs "mirai:kai"
import "mirai:kai/remote"

// A machine that is nobody's in a team (a deploy script, a web backend) bears a
// token of it (TOKEN_ENV): one with read clones and pulls every repository of
// the team. What a member's machine asks goes by its device key, as ever.

// Only offer a token to its own server, for a repo of its team.
repo_connect :: proc(t:^remote.Machine,l:remote.Link,se:^remote.Session,cancel:^bool=nil,within:time.Duration=0) -> vcs.Error {
    remote.machine_dial(t,l.server,se,cancel,within) or_return
    if _,member:=remote.machine_role(t,l.repo);member {return .None}
    text,_:=os.lookup_env(TOKEN_ENV,context.temp_allocator)
    server,of,secret,ok:=remote.token_parse(text,remote.TOKEN_MARK)
    if !ok || server!=l.server {return .None}
    if x,e:=remote.machine_repo(t,l.repo);e!=.None || x.owner!=authority.team_owner(of) {return .None}
    return token_bear(t,se,of,secret)
}

// Reads the team of a token from its server and keeps it, as a join does for a
// member: its repositories are found by name after it.
token_take :: proc(t:^remote.Machine,text:string,cancel:^bool=nil) -> (team:vcs.Team_Id,error:vcs.Error) {
    server,of,secret,ok:=remote.token_parse(text,remote.TOKEN_MARK)
    if !ok {
        t.why="that is no token of a team: copy all of it, as "+vcs.PROGRAM+" team token <team> new said it"
        return {},.Invalid_Argument
    }
    se:remote.Session
    remote.machine_dial(t,server,&se,cancel) or_return
    token_bear(t,&se,of,secret) or_return
    defer remote.session_close(&se)
    ids:=remote.token_repos(&se,of) or_return
    for id in ids {remote.machine_repo_refresh(t,&se,id) or_return}
    if t.server!=server {
        delete(t.server,t.allocator)
        t.server=strings.clone(server,t.allocator)
        t.user_id={}
    }
    return of,.None
}

// Gives the session what the token allows; it is closed when the server refuses it.
@(private="file")
token_bear :: proc(t:^remote.Machine,se:^remote.Session,team:vcs.Team_Id,secret:[32]u8) -> vcs.Error {
    _,e:=remote.token_use(se,team,secret)
    if e==.None {return .None}
    remote.machine_said(t,se,e)
    if e==.Missing || e==.Expired || e==.Unauthorized {t.why="the server takes that token no more: ask an admin of the team for another ("+vcs.PROGRAM+" team token <team> new --read-only)"}
    remote.session_close(se)
    return e
}
