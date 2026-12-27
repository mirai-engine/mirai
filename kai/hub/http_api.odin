package hub

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

HTTP_Repo :: struct {
    using q:^HTTP_Request,
    doc:authority.Repo,
    team:kai.Team_Id,
    owner:string,
    role:kai.Role, // explicit or inherited. Public fallback is not membership.
    refs:authority.Refs,
    catalog:^authority.Catalog,
}
WEB_ROLES := [kai.Role]string{.None="guest",.Reader="reader",.Writer="writer",.Admin="admin"}
WEB_MS :: 1_000_000

@(private)
web_result :: proc(e:authority.Error) -> HTTP_Response {
    #partial switch e {
    case .None: return http_json(struct {ok:bool}{true})
    case .Unauthorized: return http_error(403)
    case .Invalid_Argument: return http_error(400,authority.error_text(e))
    case .Missing,.Expired: return http_error(404)
    case .Io,.Corrupt,.Out_Of_Memory: return http_error(500)
    case .Too_Large: return http_error(413)
    }
    return http_error(409,authority.error_text(e))
}

@(private)
web_role :: proc(text:string) -> kai.Role {
    for role in kai.Role {if WEB_ROLES[role]==text {return role}}
    return .None
}

@(private)
web_number :: proc(s:string) -> int {
    if s=="" || len(s)>10 {return -1}
    for c in s {if c<'0' || c>'9' {return -1}}
    n,ok:=strconv.parse_int(s,10)
    return ok && n<=int(max(u32))?n:-1
}

@(private)
web_handle :: proc(c:^authority.Catalog,id:kai.Principal_Id) -> string {
    for h in c.handles {if h.owner==authority.user_owner(id) {return h.handle_lower}}
    return ""
}

@(private)
web_author :: proc(r:^HTTP_Repo,key:kai.Key) -> (handle,name,device:string) {
    for x in r.catalog.devices {
        if x.key!=key {continue}
        u,e:=authority.user_read(r.sv.backing,x.user_id)
        if e==.None {
            for d in u.devices {if d.key==key {return u.handle,u.name,d.name}}
        }
        break
    }
    return "","",id_text(key)[:12]
}

@(private)
http_route :: proc(q:^HTTP_Request) -> HTTP_Response {
    sv:=q.sv
    if !strings.has_prefix(q.path,"/api/") {
        if strings.has_prefix(q.path,"/auth/") || q.path=="/api" || q.path=="/auth" {return http_error(404)}
        if q.method!="GET" {return http_error(405)}
        return {status=200,mime="text/html; charset=utf-8",body=WEB_APP,headers=fmt.tprintf("Content-Security-Policy: default-src 'self'; script-src 'sha256-%s'; style-src 'unsafe-inline'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'\r\n",string(sv.http.script_hash[:]))}
    }
    if !strings.has_prefix(q.path,"/api/v1/") {return http_error(404)}
    route:=q.path[len("/api/v1/"):]
    // The token exchange owns its lock boundaries, including the transfer fence.
    if route=="auth/google" || strings.has_prefix(route,"auth/google/") {
        if !google_enabled(sv) {return http_error(404)}
        if route=="auth/google/callback" {return google_callback(q)}
    }
    if q.method!="GET" && !q.csrf {return http_error(403)}
    if route=="auth/logout" {
        if q.method!="POST" {return http_error(405)}
        sync.mutex_lock(&sv.membership_lock)
        web_forget(q)
        sync.mutex_unlock(&sv.membership_lock)
        res:=web_result(.None)
        res.headers=web_cookie(q,"")
        return res
    }
    if route=="health" && q.method=="GET" {return http_json(struct {ok:bool,protocol:string}{true,kai.PROTOCOL})}
    // A transfer can reassign a live store. Use the same lock order as UDP.
    exclusive:=q.method=="PATCH"
    if exclusive {sync.rw_mutex_lock(&sv.fence)} else {sync.rw_mutex_shared_lock(&sv.fence)}
    defer {
        if exclusive {sync.rw_mutex_unlock(&sv.fence)} else {sync.rw_mutex_shared_unlock(&sv.fence)}
    }
    if q.method!="GET" || strings.has_prefix(route,"auth/") {
        sync.mutex_lock(&sv.membership_lock)
        defer sync.mutex_unlock(&sv.membership_lock)
        if strings.has_prefix(route,"auth/") {return web_auth_route(q,route[5:])}
        return web_dispatch(q,route)
    }
    return web_dispatch(q,route)
}

@(private)
web_owner :: proc(b:authority.Backing,owner:authority.Owner,user:kai.Principal_Id) -> (handle:string,role:kai.Role,error:authority.Error) {
    if owner.kind==.Team {
        team:=authority.team_read(b,kai.Team_Id(owner.id)) or_return
        return team.handle,authority.team_role(&team,user),.None
    }
    u:=authority.user_read(b,kai.Principal_Id(owner.id)) or_return
    return u.handle,u.id==user?.Admin:.None,.None
}

@(private)
web_dispatch :: proc(q:^HTTP_Request,route:string) -> HTTP_Response {
    if q.cookie!="" && !web_authenticate(q,q.cookie) {
        res:=http_error(401)
        res.headers=web_cookie(q,"")
        return res
    }
    b:=q.sv.backing
    c,ce:=authority.catalog_read(b)
    if ce!=.None {return web_result(ce)}
    root,tail:=http_split(route,'/')
    if root=="invites" {return web_invitation(q,&c,tail)}
    if (route=="me" || route=="repos") && q.method=="GET" {return web_index(q,&c,route=="me")}
    if route=="repos" && q.method=="POST" {return web_repo_create(q,&c)}
    if route=="events" && q.method=="GET" {tail=q.query["repo"]}
    else if root!="repos" {return http_error(404)}
    owner,rest:=http_split(tail,'/')
    name,action:=http_split(rest,'/')
    who,found:=authority.catalog_owner(&c,owner)
    if !found {return http_error(404)}
    id,ok:=authority.catalog_repo(&c,who,name)
    if !ok {return http_error(404)}
    doc,e:=authority.repo_read(b,id)
    if e!=.None || doc.owner!=who {return http_error(404)}
    handle,inherited,he:=web_owner(b,who,q.user.id)
    if he!=.None {return web_result(he)}
    role:=authority.repo_grant(&doc,q.user.id,inherited)
    if role==.None && doc.visibility!=.Public {return http_error(404)}
    if route=="events" {
        if action!="" {return http_error(400)}
        return http_subscribe(q,id)
    }
    if q.method!="GET" && q.user.id=={} {return http_error(401)}
    r:=HTTP_Repo{q=q,doc=doc,team=kai.Team_Id(who.id),owner=handle,role=role,catalog=&c}
    part,sub:=http_split(action,'/')
    switch part {
    case "access","members","invites": return web_access(&r,part,sub)
    case "proposals": return web_proposals(&r,sub)
    }
    r.refs,e=authority.refs_read_as(b,id,q.user.id)
    if e!=.None {return web_result(e)}
    if action=="locks" {return web_locks(&r)}
    if q.method!="GET" {return http_error(405)}
    if part=="commits" {return web_commits(&r,sub)}
    switch action {
    case "","tree","blob","raw": return web_files(&r,action)
    }
    return http_error(404)
}

// http_route holds membership_lock through owner resolution and creation.
@(private)
web_repo_create :: proc(q:^HTTP_Request,c:^authority.Catalog) -> HTTP_Response {
    if q.user.id=={} {return http_error(401)}
    input:=struct {name,owner,visibility:string}{owner="personal",visibility="private"}
    if !web_body(q,&input) || !kai.repo_name_valid(input.name) ||
       input.visibility!="private" && input.visibility!="public" {return http_error(400)}
    b:=q.sv.backing
    owner:=authority.user_owner(q.user.id)
    if input.owner!="personal" {
        found:bool
        owner,found=authority.catalog_owner(c,input.owner)
        if !found || owner.kind!=.Team {return http_error(404)}
    }
    handle,role,e:=web_owner(b,owner,q.user.id)
    if e!=.None {return web_result(e)}
    if role!=.Admin {return http_error(403)}
    if _,taken:=authority.catalog_repo(c,owner,input.name);taken {return http_error(409)}
    doc:=authority.Repo{id=kai.random_id(kai.Repo_Id),owner=owner,name=input.name,
                       visibility=input.visibility=="public"?.Public:.Private}
    if err:=authority.repo_create_as(b,q.user.id,doc,time.now()._nsec);err!=.None {return web_result(err)}
    server_event(q.sv,kai.Team_Id(owner.id),.Team,{})
    name,_:=strings.replace_all(doc.name,"'","'\\''",context.temp_allocator)
    clone:=fmt.tprintf("kai clone '%s/%s'",handle,name)
    return http_json(struct {repo_id,owner,name,visibility:string,personal:bool,clone_cmd:string}{
        id_text(doc.id),handle,doc.name,input.visibility,owner.kind==.User,clone},201)
}

Web_Repo_Row :: struct {
    repo_id,owner,name,visibility:string,
    personal:bool,
    role,default_branch:string,
    branches,open_proposals:int,
}
Web_Team :: struct {id,handle,name,role:string}
@(private)
web_open_count :: proc(b:authority.Backing,id:kai.Repo_Id) -> (count:int) {
    list,_:=authority.proposal_list(b,id,{},true)
    for p in list {if p.status==.Open {count+=1}}
    return
}

@(private)
web_index :: proc(q:^HTTP_Request,c:^authority.Catalog,me:bool) -> HTTP_Response {
    b:=q.sv.backing
    a:=context.temp_allocator
    repos:=make([dynamic]Web_Repo_Row,a)
    teams:=make([dynamic]Web_Team,a)
    handles:=make(map[authority.Owner]string,a)
    roles:=make(map[authority.Owner]kai.Role,a)
    for h in c.handles {
        if h.owner.kind!=.Team || q.user.id=={} {continue}
        t,e:=authority.team_read(b,kai.Team_Id(h.owner.id))
        if e!=.None {return web_result(e)}
        role:=authority.team_role(&t,q.user.id)
        handles[h.owner]=t.handle
        roles[h.owner]=role
        if role!=.None {append(&teams,Web_Team{id_text(h.owner.id),t.handle,t.name,WEB_ROLES[role]})}
    }
    for x in c.repos {
        doc,e:=authority.repo_read(b,x.repo_id)
        if e!=.None || x.owner!=doc.owner {continue}
        role:=authority.repo_grant(&doc,q.user.id,roles[x.owner])
        if role==.None && doc.visibility!=.Public {continue}
        if x.owner not_in handles {
            handle,_,he:=web_owner(b,x.owner,q.user.id)
            if he!=.None {return web_result(he)}
            handles[x.owner]=handle
        }
        refs,_:=authority.refs_kept(b,x.repo_id)
        append(&repos,Web_Repo_Row{id_text(doc.id),handles[x.owner],doc.name,doc.visibility==.Public?"public":"private",
            x.owner.kind==.User,WEB_ROLES[role],kai.BRANCH_DEFAULT,len(refs.branches),web_open_count(b,doc.id)})
    }
    if !me {return http_json(struct {repos:[]Web_Repo_Row}{repos[:]})}
    out:struct {authenticated,has_recovery_code,google_enabled,google_linked:bool,sessions_count:int,user:Maybe(Web_User) `json:",omitempty"`,teams:[]Web_Team,repos:[]Web_Repo_Row}
    u:=web_user(&q.user)
    out.authenticated=q.user.id!={}
    out.google_enabled=google_enabled(q.sv)
    out.google_linked=q.user.google!={}
    if out.authenticated {
        out.user=u
        out.has_recovery_code=q.user.recovery_hash!={}
        out.sessions_count=web_sessions(q,time.now()._nsec)
    }
    out.teams,out.repos=teams[:],repos[:]
    return http_json(out)
}

@(private)
web_owns_lock :: proc(u:^authority.User,x:^authority.Lock) -> bool {
    if x.kind!=.Taken {return false}
    for d in u.devices {if d.key==authority.lock_holder(x) {return true}}
    return false
}

@(private)
web_locks :: proc(r:^HTTP_Repo) -> HTTP_Response {
    if r.method=="GET" {
        Row :: struct {path,holder_handle,device,branch:string,since_ms:i64,own:bool}
        list:=make([dynamic]Row,context.temp_allocator)
        for &x in r.refs.locks {
            key:=authority.lock_holder(&x)
            handle,_,device:=web_author(r,key)
            append(&list,Row{x.path,handle,device,kai.BRANCH_DEFAULT,x.at/WEB_MS,web_owns_lock(&r.user,&x)})
        }
        return http_json(struct {locks:[]Row}{list[:]})
    }
    if r.method!="DELETE" {return http_error(405)}
    path,force:=r.query["path"],r.query["force"]
    if !kai.path_valid(path) || force!="" && force!="0" && force!="1" {return http_error(400)}
    for &x in r.refs.locks {
        if x.path!=path {continue}
        actor:=r.key
        if web_owns_lock(&r.user,&x) {actor=authority.lock_holder(&x)}
        else if r.role!=.Admin || force!="1" {return http_error(403)}
        n,e:=authority.lock_drop_as(r.sv.backing,r.doc.id,r.user.id,{path},time.now()._nsec,force=="1",actor=actor)
        if e!=.None {return web_result(e)}
        if n==0 {return http_error(409)}
        server_event(r.sv,r.team,.Refs,r.doc.id,.locks)
        return web_result(.None)
    }
    return http_error(404)
}

Web_Invite :: struct {id,role,label:string,expires_ms:i64,uses,max_uses:u16}
Web_Member :: struct {handle,name,role,source:string}

@(private)
web_members :: proc(r:^HTTP_Repo) -> HTTP_Response {
    a,b:=context.temp_allocator,r.sv.backing
    out:struct {
        visibility,owner:string,personal:bool,role:string,
        members:[dynamic]Web_Member,invites:Maybe([]Web_Invite) `json:",omitempty"`,
    }
    out.visibility=r.doc.visibility==.Public?"public":"private"
    out.owner,out.role,out.personal=r.owner,WEB_ROLES[r.role],r.doc.owner.kind==.User
    out.members=make([dynamic]Web_Member,a)
    inherited:=make(map[kai.Principal_Id]kai.Role,a)
    if out.personal {inherited[kai.Principal_Id(r.doc.owner.id)]=.Admin}
    else {
        t,e:=authority.team_read(b,r.team)
        if e!=.None {return web_result(e)}
        for m in t.members {inherited[m.user]=m.role}
    }
    for m in r.doc.members {if m.user not_in inherited {inherited[m.user]=.None}}
    ids:=make([dynamic]kai.Principal_Id,a)
    for id,base in inherited {if authority.repo_grant(&r.doc,id,base)!=.None {append(&ids,id)}}
    users,ue:=authority.users_read(b,ids[:])
    if ue!=.None {return web_result(ue)}
    for u in users {
        if u.id=={} {return web_result(.Missing)}
        base:=inherited[u.id]
        role:=authority.repo_grant(&r.doc,u.id,base)
        source:=out.personal?"owner":"team"
        for m in r.doc.members {if m.user==u.id && base!=.Admin {source="member"}}
        append(&out.members,Web_Member{u.handle,u.name,WEB_ROLES[role],source})
    }
    invites:[]Web_Invite
    if r.role==.Admin {
        invites=make([]Web_Invite,len(r.doc.invites),a)
        for x,i in r.doc.invites {invites[i]={id_text(x.id),WEB_ROLES[x.role],x.label,x.expires/WEB_MS,x.uses,x.max_uses}}
        out.invites=invites
    }
    return http_json(out)
}

@(private)
web_body :: proc(q:^HTTP_Request,out:^$T) -> bool {
    data:=strings.trim_space(string(q.body))
    return strings.has_prefix(data,"{") && json.unmarshal(q.body,out,.JSON,allocator=context.temp_allocator,flags={.Disallow_Unknown_Fields})==nil
}

@(private)
web_access :: proc(r:^HTTP_Repo,part,sub:string) -> HTTP_Response {
    if r.role<.Reader {return http_error(403)}
    if part=="access" && sub=="" && r.method=="GET" {return web_members(r)}
    if r.role!=.Admin {return http_error(403)}
    b,id,now:=r.sv.backing,r.doc.id,time.now()._nsec
    e:authority.Error
    switch part {
    case "access":
        if r.method!="PATCH" || sub!="" {return http_error(405)}
        input:struct {visibility,transfer:string}
        if !web_body(r.q,&input) || (input.visibility=="")==(input.transfer=="") {return http_error(400)}
        if input.transfer!="" {
            owner:=authority.user_owner(r.user.id)
            if input.transfer!="personal" {
                found:bool
                owner,found=authority.catalog_owner(r.catalog,input.transfer)
                if !found || owner.kind!=.Team {return http_error(404)}
            }
            e=transfer_repo(r.sv,r.team,id,r.key,owner,now,r.user.id)
        } else {
            if input.visibility!="public" && input.visibility!="private" {return http_error(400)}
            doc:=r.doc
            doc.visibility=input.visibility=="public"?.Public:.Private
            if doc.visibility==.Public && r.doc.visibility!=.Public {
                k,_:=store_take(r.sv,r.team,id)
                if k==nil {return http_error(503)}
                defer store_done(r.sv,k)
                why,no,err:=public_set(r.sv,k,r.team,r.key,doc,now,r.user.id)
                if no!=.None {return http_error(409,why)}
                e=err
            } else {e=authority.repo_update_as(b,r.user.id,doc,now)}
        }
    case "members":
        input:struct {handle,role:string}
        if r.method=="POST" && sub=="" {
            if !web_body(r.q,&input) || web_role(input.role)==.None {return http_error(400)}
        } else if r.method=="DELETE" && sub!="" {input.handle=sub}
        else {return http_error(405)}
        user,ok:=authority.catalog_owner(r.catalog,strings.trim_prefix(input.handle,"@"))
        if !ok || user.kind!=.User {return http_error(404)}
        if r.method=="POST" {e=authority.repo_member_set_as(b,id,r.user.id,{kai.Principal_Id(user.id),web_role(input.role)},now)}
        else {e=authority.repo_member_remove_as(b,id,r.user.id,kai.Principal_Id(user.id),now)}
    case "invites":
        if r.method=="POST" && sub=="" {
            input:=struct {role,label:string,days:int,max_uses:u16}{days=3,max_uses=1}
            if !web_body(r.q,&input) || input.days<1 || input.days>authority.INVITE_SECONDS_MAX/86400 {return http_error(400)}
            code:=authority.code_make()
            hash,_:=authority.code_hash(code)
            x:=authority.Invite{id=kai.random_id([16]u8),hash=hash,role=web_role(input.role),label=input.label,
                expires=now+i64(input.days)*86400*1e9,max_uses=input.max_uses}
            e=authority.repo_invite_make_as(b,id,r.user.id,x,now)
            if e!=.None {return web_result(e)}
            server_event(r.sv,r.team,.Refs,id)
            url:=fmt.tprintf("%s/invite/%s",strings.trim_suffix(r.sv.options.http_public,"/"),code)
            return http_json(struct {id,code,url:string}{id_text(x.id),code,url})
        }
        if r.method!="DELETE" {return http_error(405)}
        invite:[16]u8
        if !kai.hex_parse(sub,invite[:]) {return http_error(400)}
        e=authority.repo_invite_drop_as(b,id,r.user.id,invite,now)
    }
    if e==.None {
        server_event(r.sv,r.team,.Team,{})
        server_event(r.sv,r.team,.Refs,id)
    }
    return web_result(e)
}

@(private)
web_invitation :: proc(q:^HTTP_Request,c:^authority.Catalog,tail:string) -> HTTP_Response {
    code,action:=http_split(tail,'/')
    hash,ok:=authority.code_hash(code)
    scope,found:=authority.catalog_invite(c,hash)
    now,b:=time.now()._nsec,q.sv.backing
    if !ok || !found {return http_error(404)}
    if action=="redeem" && q.method=="POST" {
        if q.user.id=={} {return http_error(401)}
        role,e:=web_redeem_invite(q.sv,q.user.id,scope,hash,now)
        if e!=.None {return web_result(e)}
        return http_json(struct {ok:bool,role:string}{true,WEB_ROLES[role]})
    }
    if action!="" || q.method!="GET" {return http_error(405)}
    list:[]authority.Invite
    if scope.kind==.Team {
        t,e:=authority.team_read(b,kai.Team_Id(scope.id))
        if e!=.None {return http_error(404)}
        list=t.invites[:]
    } else {
        doc,e:=authority.repo_read(b,kai.Repo_Id(scope.id))
        if e!=.None {return http_error(404)}
        list=doc.invites[:]
    }
    for x in list {
        if x.hash==hash {
            return http_json(struct {valid:bool,kind,role,label:string,expires_ms:i64,uses,max_uses:u16}{
                x.expires>now,scope.kind==.Team?"team":"repo",WEB_ROLES[x.role],x.label,x.expires/WEB_MS,x.uses,x.max_uses})
        }
    }
    return http_error(404)
}

@(private)
web_redeem_invite :: proc(sv:^Server,user:kai.Principal_Id,scope:authority.Invite_Scope,hash:[32]u8,now:i64) -> (kai.Role,authority.Error) {
    b:=sv.backing
    role:kai.Role
    e:authority.Error
    if scope.kind==.Team {
        team:=kai.Team_Id(scope.id)
        role,e=authority.team_invite_redeem_as(b,team,user,hash,now)
        if e==.None {server_event(sv,team,.Team,{})}
    } else {
        repo:=kai.Repo_Id(scope.id)
        role,e=authority.repo_invite_redeem_as(b,repo,user,hash,now)
        if e==.None {
            doc,_:=authority.repo_read(b,repo)
            server_event(sv,kai.Team_Id(doc.owner.id),.Refs,repo)
        }
    }
    return role,e
}
