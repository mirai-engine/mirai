package hub

import "core:crypto"
import "core:mem"
import "core:sync"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Makes the account of the asking device. recovery: the hash of the code that
// recovers it, which whoever asked is told; zero when nobody is.
@(private)
register :: proc(se:^Caller,handle,name,device:string,now:i64,recovery:=[32]u8{}) -> (user:kai.Principal_Id,error:authority.Error) {
    user=kai.random_id(kai.Principal_Id)
    authority.user_create(se.sv.backing,user,handle,name,{key=se.key,name=device,added_at=now},recovery) or_return
    caller_admit(se)
    return
}

@(private)
request_authority :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    user:=authority.user_of(b,se.key)
    #partial switch kind {
    case .Web_Token:
        if !whole(r) {return false}
        if user=={} {return settle(se,id,.Unauthorized)}
        token:=web_issue(sv,user,se.key,now)
        if token=="" {return settle(se,id,.Busy)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_sized(&w,token)
        kai.write_sized(&w,strings.trim_suffix(sv.options.http_public,"/"))
        return answer(se,id,w.data[:])
    case .User_Profile:
        name:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        if user=={} {return settle(se,id,.Unauthorized)}
        return settle(se,id,authority.user_profile(b,user,se.key,name,device))
    case .User_Find:
        handle:=kai.read_sized(r)
        if !whole(r) {return false}
        if user=={} {return settle(se,id,.Unauthorized)}
        c,e:=authority.catalog_read(b)
        if e!=.None {return settle(se,id,e)}
        owner,ok:=authority.catalog_owner(&c,handle)
        if !ok || owner.kind!=.User {return settle(se,id,.Missing)}
        return answer(se,id,owner.id[:])
    case .Directory:
        scope:=kai.read_value(r,authority.Invite_Scope)
        if !whole(r) || scope.kind>max(authority.Invite_Kind) {return false}
        data,e:=directory(se,user,scope)
        return settle(se,id,e,data)
    case .Token_Repos:
        team:=kai.read_value(r,kai.Team_Id)
        if !whole(r) {return false}
        if !session_scope(se,team,.Read) {return settle(se,id,.Unauthorized)}
        c,e:=authority.catalog_read(b)
        if e!=.None {return settle(se,id,e)}
        ids:=make([dynamic]kai.Repo_Id,context.temp_allocator)
        for x in c.repos {if x.owner==authority.team_owner(team) {append(&ids,x.repo_id)}}
        if len(ids)>int(max(u16)) {return settle(se,id,.Too_Large)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(len(ids)))
        kai.write_bytes(&w,mem.slice_to_bytes(ids[:]))
        return answer(se,id,w.data[:])
    case .User_Register:
        handle:=kai.read_sized(r)
        name:=kai.read_sized(r)
        device:=kai.read_sized(r)
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        free:=!is_operator(sv,secret)
        if free && !sv.options.open {return settle(se,id,.Unauthorized)}
        if free {
            if why:=open_check(se,now);why!="" {return refuse(se,id,.Full,why)}
        }
        if !authority.handle_valid(handle) {return refuse(se,id,.Invalid,authority.HANDLE_RULE)}
        code,digest:=recovery_new()
        created,e:=register(se,handle,name,device,now,digest)
        if free && e==.None {
            if sv.open.made==nil {sv.open.made=make([dynamic]Open_Made,sv.allocator)}
            append(&sv.open.made,Open_Made{rate_ip(kai.ip_of(se.c.remote.address)),now})
        }
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,created)
        kai.write_sized(&w,code)
        return settle(se,id,e,w.data[:])
    case .Pair_Start,.Pair_Poll,.Pair_Approve: return request_pair(se,kind,id,r,user,now)
    case .User_Device_Revoke:
        key:=kai.read_value(r,kai.Key)
        if !whole(r) {return false}
        if user=={} {return settle(se,id,.Unauthorized)}
        e:=authority.user_device_revoke(b,user,key,google_enabled(sv))
        if e==.Last_Admin {return refuse(se,id,.Unauthorized,"pair another device before revoking the last active device")}
        if e!=.None {return settle(se,id,e)}
        sent:=answer(se,id)
        device_revoked(sv,user,key)
        return sent
    case .User_Read,.Repo_List:
        handle:string
        if kind==.Repo_List {handle=kai.read_sized(r)}
        if !whole(r) {return false}
        c,ce:=authority.catalog_read(b)
        if ce!=.None {return settle(se,id,ce)}
        w:=kai.writer_make(context.temp_allocator)
        owner:authority.Owner
        if handle!="" {
            found:bool
            owner,found=authority.catalog_owner(&c,handle)
            if !found {return settle(se,id,.Missing)}
        } else if user=={} {return settle(se,id,.Unauthorized)}
        teams,repos,ae:=authority.catalog_access(b,&c,user,owner)
        if ae!=.None {return settle(se,id,ae)}
        if len(teams)>int(max(u16)) || len(repos)>int(max(u16)) {return settle(se,id,.Too_Large)}
        if kind==.User_Read {
            u,e:=authority.user_read(b,user)
            if e!=.None {return settle(se,id,e)}
            o,oe:=authority.user_public(&u)
            if oe!=.None {return settle(se,id,oe)}
            doc,de:=authority.user_public_bytes(&o)
            if de!=.None {return settle(se,id,de)}
            kai.write_value(&w,u32le(len(doc)))
            kai.write_bytes(&w,doc)
            kai.write_value(&w,u16le(len(teams)))
            kai.write_bytes(&w,mem.slice_to_bytes(teams[:]))
        }
        kai.write_value(&w,u16le(len(repos)))
        kai.write_bytes(&w,mem.slice_to_bytes(repos[:]))
        if w.failed {return settle(se,id,.Out_Of_Memory)}
        return answer(se,id,w.data[:])
    case .Invite_Make,.Invite_Drop,.Invite_Redeem:
        return request_invite(se,kind,id,r,user,now)
    case .Audit_Read:
        owner:=kai.read_value(r,authority.Owner)
        limit:=int(kai.read_value(r,u16le))
        if !whole(r) {return false}
        text,e:=authority.audit_read(b,owner,se.key,limit)
        return settle(se,id,e,text)
    case .Team_Create,.Team_Read,.Team_Member_Set,.Team_Member_Remove,.Token_Make,.Token_Drop:
        team:=kai.read_value(r,kai.Team_Id)
        e:authority.Error
        secret:[32]u8
        #partial switch kind {
        case .Team_Create:
            handle:=kai.read_sized(r)
            name:=kai.read_sized(r)
            if !whole(r) {return false}
            if user=={} {return settle(se,id,.Unauthorized)}
            teams,le:=authority.teams_list(b)
            if le!=.None {return settle(se,id,le)}
            if len(teams)>=sv.options.max_teams {return refuse(se,id,.Full,"the server has reached its team limit")}
            e=authority.team_create(b,team,handle,name,se.key,now)
        case .Team_Read:
            if !whole(r) {return false}
            o,oe:=authority.team_read(b,team)
            if oe!=.None {return settle(se,id,oe)}
            role:=authority.team_role(&o,user)
            if role==.None {return settle(se,id,.Missing)}
            if role!=.Admin {o.invites,o.departed,o.tokens=nil,nil,nil}
            bytes,de:=authority.team_bytes(&o)
            return settle(se,id,de,bytes)
        case .Team_Member_Set,.Team_Member_Remove:
            m:=authority.Team_Member{user=kai.read_value(r,kai.Principal_Id)}
            if kind==.Team_Member_Set {m.role=kai.read_value(r,kai.Role)}
            if !whole(r) {return false}
            if kind==.Team_Member_Set {e=authority.team_member_set(b,team,se.key,m,now)}
            else {e=authority.team_member_remove(b,team,se.key,m.user,now)}
        case .Token_Make:
            scopes:=transmute(authority.Scopes)kai.read_value(r,u8)
            seconds:=i64(kai.read_value(r,u32le))
            label:=kai.read_sized(r)
            if !whole(r) {return false}
            crypto.rand_bytes(secret[:])
            e=authority.team_token_make(b,team,se.key,secret,scopes,label,now,seconds)
        case .Token_Drop:
            hash:=kai.read_value(r,[32]u8)
            if !whole(r) {return false}
            e=authority.team_token_drop(b,team,se.key,hash,now)
        }
        if e==.None {server_event(sv,team,.Team,{})}
        return settle(se,id,e,kind==.Token_Make?secret[:]:nil)
    }
    return request_repo(se,kind,id,r,user,now)
}

@(private)
request_repo :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader,user:kai.Principal_Id,now:i64) -> bool {
    sv:=se.sv
    b:=sv.backing
    repo:=kai.read_value(r,kai.Repo_Id)
    if r.short {return false}
    if repo==kai.CACHE || repo==kai.RELEASES {return settle(se,id,.Invalid_Argument)}
    doc:authority.Repo
    e:authority.Error
    if kind==.Repo_Create {
        doc.id=repo
        doc.owner=kai.read_value(r,authority.Owner)
        if r.short {return false}
        if !authority.owner_valid(doc.owner) {return settle(se,id,.Invalid_Argument)}
        if authority.owner_role(b,doc.owner,user)<.Writer {return settle(se,id,.Unauthorized)}
    } else {
        doc,e=authority.repo_read(b,repo)
        if e!=.None {return settle(se,id,e)}
    }
    team:=kai.Team_Id(doc.owner.id)
    #partial switch kind {
    case .Repo_Read:
        if !whole(r) {return false}
        role:=authority.repo_role(b,&doc,user)
        if role==.None && !session_scope(se,team,.Read) {return settle(se,id,.Unauthorized)}
        if role!=.Admin {doc.invites=nil}
        if !authority.repo_is_member(b,&doc,user) {doc.members=nil}
        bytes,de:=authority.repo_bytes(&doc)
        return settle(se,id,de,bytes)
    case .Repo_Create,.Repo_Update:
        was:=doc.visibility
        doc.visibility=kai.read_value(r,authority.Visibility)
        doc.team_access=kai.read_value(r,authority.Team_Access)
        doc.name=kai.read_sized(r)
        if !whole(r) || doc.visibility>max(authority.Visibility) || doc.team_access>max(authority.Team_Access) {return false}
        opens:=kind==.Repo_Update && doc.visibility==.Public && was!=.Public
        if opens && authority.repo_role(b,&doc,user)!=.Admin {return settle(se,id,.Unauthorized)}
        k,refusal:=store_take(sv,team,repo,opens)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        if kind==.Repo_Create {
            if store_exists(sv,team,repo) {
                if _,re:=authority.repo_read(b,repo);re==.Missing {return settle(se,id,.Busy)}
            }
            e=authority.repo_create(b,se.key,doc,now)
        } else if opens {
            why:string
            if why,refusal,e=public_set(sv,k,team,se.key,doc,now);refusal!=.None {return refuse(se,id,refusal,why)}
        } else {e=authority.repo_update(b,se.key,doc,now)}
    case .Repo_Member_Set,.Repo_Member_Remove:
        m:=authority.Repo_Member{user=kai.read_value(r,kai.Principal_Id)}
        if kind==.Repo_Member_Set {m.role=kai.read_value(r,kai.Role)}
        if !whole(r) {return false}
        if kind==.Repo_Member_Set {e=authority.repo_member_set(b,repo,se.key,m,now)}
        else {e=authority.repo_member_remove(b,repo,se.key,m.user,now)}
    case .Repo_Delete:
        if !whole(r) {return false}
        e=authority.repo_delete(b,repo,se.key,now)
        if e==.None {repo_drop(sv,team,repo)}
    case .Repo_Transfer:
        owner:=kai.read_value(r,authority.Owner)
        if !whole(r) {return false}
        e=transfer_repo(sv,team,repo,se.key,owner,now)
    }
    if e==.None {
        server_event(sv,team,.Team,{})
        if kind!=.Repo_Create && kind!=.Repo_Transfer {server_event(sv,team,.Refs,repo)}
    }
    return settle(se,id,e)
}

@(private)
request_invite :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader,user:kai.Principal_Id,now:i64) -> bool {
    sv:=se.sv
    b:=sv.backing
    scope:authority.Invite_Scope
    e:authority.Error
    result:[]u8
    if kind==.Invite_Redeem {
        if !code_allowed(se,now) {return settle(se,id,.Busy)}
        code:=kai.read_sized(r)
        handle:=kai.read_sized(r)
        name:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        hash,ok:=authority.code_hash(code)
        if !ok {return settle(se,id,.Invalid_Argument)}
        c,ce:=authority.catalog_read(b)
        if ce!=.None {return settle(se,id,ce)}
        scope,ok=authority.catalog_invite(&c,hash)
        if !ok {return settle(se,id,.Missing)}
        if user=={} {
            // A valid invitation can bootstrap a new account on a closed host.
            // One that would not redeem makes none.
            list:[]authority.Invite
            if scope.kind==.Repo {
                x,re:=authority.repo_read(b,kai.Repo_Id(scope.id))
                if re!=.None {return settle(se,id,re)}
                list=x.invites[:]
            } else {
                x,te:=authority.team_read(b,kai.Team_Id(scope.id))
                if te!=.None {return settle(se,id,te)}
                list=x.invites[:]
            }
            valid:=false
            for x in list {if x.hash==hash && x.expires>now && (x.max_uses==0 || x.uses<x.max_uses) {valid=true}}
            if !valid {return settle(se,id,.Expired)}
            if !authority.handle_valid(handle) {return refuse(se,id,.Invalid,authority.HANDLE_RULE)}
            if _,e=register(se,handle,name,device,now);e!=.None {return settle(se,id,e)}
        }
        out:=remote.Redemption{scope=scope}
        if scope.kind==.Team {out.role,e=authority.team_invite_redeem(b,kai.Team_Id(scope.id),se.key,hash,now)}
        else {out.role,e=authority.repo_invite_redeem(b,kai.Repo_Id(scope.id),se.key,hash,now)}
        result=mem.ptr_to_bytes(&out)
    } else {
        scope=kai.read_value(r,authority.Invite_Scope)
        if scope.kind>max(authority.Invite_Kind) || scope.id=={} {return settle(se,id,.Invalid_Argument)}
        if kind==.Invite_Make {
            x:=authority.Invite{id=kai.random_id([16]u8)}
            x.role=kai.read_value(r,kai.Role)
            seconds:=i64(kai.read_value(r,u32le))
            x.max_uses=u16(kai.read_value(r,u16le))
            x.label=kai.read_sized(r)
            if !whole(r) {return false}
            if seconds<=0 || seconds>authority.INVITE_SECONDS_MAX {return settle(se,id,.Invalid_Argument)}
            x.expires=now+seconds*1e9
            code:=authority.code_make()
            x.hash,_=authority.code_hash(code)
            if scope.kind==.Team {e=authority.team_invite_make(b,kai.Team_Id(scope.id),se.key,x,now)}
            else {e=authority.repo_invite_make(b,kai.Repo_Id(scope.id),se.key,x,now)}
            result=transmute([]u8)code
        } else {
            invite:=kai.read_value(r,[16]u8)
            if !whole(r) {return false}
            if scope.kind==.Team {e=authority.team_invite_drop(b,kai.Team_Id(scope.id),se.key,invite,now)}
            else {e=authority.repo_invite_drop(b,kai.Repo_Id(scope.id),se.key,invite,now)}
        }
    }
    if e==.None {
        if scope.kind==.Team {server_event(sv,kai.Team_Id(scope.id),.Team,{})}
        else if repo,re:=authority.repo_read(b,kai.Repo_Id(scope.id));re==.None {
            server_event(sv,kai.Team_Id(repo.owner.id),.Refs,repo.id)
        }
    }
    return settle(se,id,e,result)
}

// A public reader or build token sees only the owner handle. Membership
// reveals devices within this scope, never the user's other repositories.
@(private)
directory :: proc(se:^Caller,user:kai.Principal_Id,scope:authority.Invite_Scope) -> (data:[]u8,error:authority.Error) {
    b:=se.sv.backing
    owner:=authority.team_owner(kai.Team_Id(scope.id))
    x:authority.Repo
    members:=make(map[kai.Principal_Id]kai.Role,context.temp_allocator)
    listed:=false
    if scope.kind==.Repo {
        x=authority.repo_read(b,kai.Repo_Id(scope.id)) or_return
        owner=x.owner
        listed=authority.repo_is_member(b,&x,user)
        if !listed && x.visibility!=.Public && !(owner.kind==.Team && session_scope(se,kai.Team_Id(owner.id),.Read)) {return nil,.Unauthorized}
        if listed {for m in x.members {members[m.user]=m.role}}
    }
    handle:string
    if owner.kind==.Team {
        o:=authority.team_read(b,kai.Team_Id(owner.id)) or_return
        handle=o.handle
        if scope.kind==.Team {
            listed=authority.team_role(&o,user)!=.None
            if !listed {return nil,.Unauthorized}
        }
        if listed {
            for m in o.members {
                role:=scope.kind==.Team?m.role:authority.repo_grant(&x,m.user,m.role)
                if role!=.None {members[m.user]=role}
            }
        }
    } else {
        u:=authority.user_read(b,kai.Principal_Id(owner.id)) or_return
        handle=u.handle
        if listed {members[u.id]=.Admin}
    }
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,handle)
    ids:=make([dynamic]kai.Principal_Id,context.temp_allocator)
    for id in members {append(&ids,id)}
    for u in authority.users_read(b,ids[:]) or_return {
        if u.id=={} {return nil,.Missing}
        kai.write_value(&w,u.id)
        kai.write_value(&w,members[u.id])
        kai.write_sized(&w,u.handle)
        kai.write_sized(&w,u.name)
        for d in u.devices {
            if d.revoked {continue}
            kai.write_value(&w,d.key)
            kai.write_sized(&w,d.name)
        }
        kai.write_value(&w,kai.Key{})
        if w.failed || len(w.data)>kai.FRAME_FILL {return nil,.Too_Large}
    }
    return w.data[:],.None
}

// Caller holds the server fence exclusively while quota ownership changes.
@(private)
transfer_repo :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,key:kai.Key,owner:authority.Owner,now:i64,principal:=kai.Principal_Id{}) -> authority.Error {
    next:=kai.Team_Id(owner.id)
    if !authority.owner_valid(owner) {return .Invalid_Argument}
    e:authority.Error
    if principal!={} {e=authority.repo_transfer_as(sv.backing,repo,principal,owner,now)}
    else {e=authority.repo_transfer(sv.backing,repo,key,owner,now)}
    if e==.None && next!=team {
        sync.mutex_lock(&sv.lock)
        from,to:=team_stores(sv,team),team_stores(sv,next)
        if k:=from.repos[repo];k!=nil {
            delete_key(&from.repos,repo)
            k.of=to
            to.repos[repo]=k
        }
        from.measured[.Repos],to.measured[.Repos]={},{}
        for &slot in sv.slots {
            if slot.watch_repo==repo {slot.watch_team=next}
            if slot.live.repo==repo {live_forget(sv,&slot);slot.live={}}
            if slot.holds_repo==repo {slot.holds_repo,slot.holds={},{}}
        }
        sync.mutex_unlock(&sv.lock)
        server_event(sv,next,.Team,{})
        server_event(sv,next,.Refs,repo)
    }
    return e
}
