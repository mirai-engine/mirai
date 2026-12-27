package authority

import "base:runtime"
import "mirai:kai"

Cache_Policy :: enum u8 {Writers,Tokens_Only}
Scope :: enum u8 {Read,Cache_Read,Cache_Write}
Scopes :: bit_set[Scope;u8]
SCOPES_ALL :: Scopes{.Read,.Cache_Read,.Cache_Write}
Token :: struct {hash:[32]u8,scopes:Scopes,by:kai.Principal_Id,expires:i64,label:string}
Team_Member :: struct {user:kai.Principal_Id,role:kai.Role}
Departed :: struct {user:kai.Principal_Id,left_at:i64}
Team :: struct {
    id:kai.Team_Id,
    handle,name:string,
    maker:kai.Principal_Id,
    cache_policy:Cache_Policy,
    members:[dynamic]Team_Member,
    departed:[dynamic]Departed,
    invites:[dynamic]Invite,
    tokens:[dynamic]Token,
}

team_role :: proc(o:^Team,user:kai.Principal_Id) -> kai.Role {
    for m in o.members {if m.user==user {return m.role}}
    return .None
}

@(private)
member_role :: proc(role:kai.Role) -> bool {return role>=.Reader && role<=.Admin}

@(private)
time_valid :: proc(expires,now,limit:i64) -> bool {
    return now>=0 && expires>now && expires-now<=limit*1e9
}

@(private)
team_encode :: proc(o:^Team,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Team,allocator)
    kai.write_value(&w,o.id)
    kai.write_sized(&w,o.handle)
    kai.write_sized(&w,o.name)
    kai.write_value(&w,o.maker)
    kai.write_value(&w,o.cache_policy)
    kai.write_value(&w,u16le(len(o.members)))
    for x in o.members {kai.write_value(&w,x.user);kai.write_value(&w,x.role)}
    kai.write_value(&w,u16le(len(o.departed)))
    for d in o.departed {kai.write_value(&w,d.user);kai.write_value(&w,i64le(d.left_at))}
    invites_write(&w,o.invites[:])
    kai.write_value(&w,u16le(len(o.tokens)))
    for x in o.tokens {
        kai.write_value(&w,x.hash)
        kai.write_value(&w,transmute(u8)x.scopes)
        kai.write_value(&w,x.by)
        kai.write_value(&w,i64le(x.expires))
        kai.write_sized(&w,x.label)
    }
    return
}

@(private)
team_decode :: proc(body:[]u8,a:runtime.Allocator) -> (o:Team,error:Error) {
    r:=kai.Reader{data=body}
    o.id=kai.read_value(&r,kai.Team_Id)
    o.handle=kai.read_sized(&r)
    o.name=kai.read_sized(&r)
    o.maker=kai.read_value(&r,kai.Principal_Id)
    o.cache_policy=kai.read_value(&r,Cache_Policy)
    n:=int(kai.read_value(&r,u16le))
    if o.id=={} || o.maker=={} || !handle_formed(o.handle) || !kai.name_valid(o.name) || o.cache_policy>max(Cache_Policy) || n>MEMBERS_MAX {return {},.Corrupt}
    o.members=make([dynamic]Team_Member,a)
    o.departed=make([dynamic]Departed,a)
    o.tokens=make([dynamic]Token,a)
    seen:=make(map[kai.Principal_Id]bool,context.temp_allocator)
    admin:=false
    for _ in 0..<n {
        m:=Team_Member{kai.read_value(&r,kai.Principal_Id),kai.read_value(&r,kai.Role)}
        if m.user=={} || seen[m.user] || !member_role(m.role) {return {},.Corrupt}
        seen[m.user]=true
        admin||=m.role==.Admin
        insert(&o.members,len(o.members),m,MEMBERS_MAX) or_return
    }
    n=int(kai.read_value(&r,u16le))
    if !admin || n>DEPARTED_MAX {return {},.Corrupt}
    for _ in 0..<n {
        d:=Departed{kai.read_value(&r,kai.Principal_Id),i64(kai.read_value(&r,i64le))}
        if d.user=={} || seen[d.user] {return {},.Corrupt}
        seen[d.user]=true
        insert(&o.departed,len(o.departed),d,DEPARTED_MAX) or_return
    }
    o.invites=invites_read(&r,a) or_return
    n=int(kai.read_value(&r,u16le))
    if n>TOKENS_MAX {return {},.Corrupt}
    for _ in 0..<n {
        x:=Token{kai.read_value(&r,[32]u8),transmute(Scopes)kai.read_value(&r,u8),kai.read_value(&r,kai.Principal_Id),i64(kai.read_value(&r,i64le)),kai.read_sized(&r)}
        if x.by=={} || x.hash=={} || x.scopes=={} || x.scopes-SCOPES_ALL!={} || x.expires<=0 || x.label!="" && !kai.name_valid(x.label) {return {},.Corrupt}
        for old in o.tokens {if old.hash==x.hash {return {},.Corrupt}}
        insert(&o.tokens,len(o.tokens),x,TOKENS_MAX) or_return
    }
    if r.short || r.at!=len(body) {return {},.Corrupt}
    return
}

@(private)
Team_Op :: enum {Create,Set,Remove,Invite_Make,Invite_Drop,Redeem,Token_Make,Token_Drop,Policy}
@(private)
Team_Change :: struct {
    op:Team_Op,
    handle,name:string,
    m:Team_Member,
    invite:Invite,
    token:Token,
    policy:Cache_Policy,
    role:^kai.Role,
}

@(private)
team_change :: proc(b:Backing,id:kai.Team_Id,who:Actor,now:i64,q:Team_Change) -> Error {
    if id=={} {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        c,cv:=catalog_load(b) or_return
        actor:=actor_id(b,who)
        if actor=={} {return .Unauthorized}
        o,v,e:=team_load(b,id,context.temp_allocator)
        if q.op==.Create {
            if e==.None {return .Exists}
            if e!=.Missing {return e}
            if !kai.name_valid(q.name) {return .Invalid_Argument}
            index_handle(&c,q.handle,team_owner(id)) or_return
            o={id=id,handle=q.handle,name=q.name,maker=actor,members=make([dynamic]Team_Member,context.temp_allocator)}
            insert(&o.members,0,{actor,.Admin},MEMBERS_MAX) or_return
        } else {
            e or_return
            if team_role(&o,actor)!=.Admin && q.op!=.Redeem && !(q.op==.Remove && q.m.user==actor) {return .Unauthorized}
        }
        switch q.op {
        case .Create:
        case .Set,.Redeem,.Remove:
            m:=q.m
            if q.op==.Redeem {
                if team_role(&o,actor)!=.None {return .Exists}
                m.user=actor
                m.role=invite_use(&o.invites,q.invite.hash,now) or_return
                q.role^=m.role
            }
            if m.user=={} || q.op!=.Remove && !member_role(m.role) {return .Invalid_Argument}
            at,admins:=-1,0
            for x,i in o.members {
                if x.user==m.user {at=i}
                else if x.role==.Admin {admins+=1}
            }
            if admins==0 && (q.op==.Remove || m.role!=.Admin) {return .Last_Admin}
            if q.op==.Remove {
                if at<0 {return .Missing}
                ordered_remove(&o.members,at)
                if len(o.departed)>=DEPARTED_MAX {
                    oldest:=0
                    for d,i in o.departed {if d.left_at<o.departed[oldest].left_at {oldest=i}}
                    ordered_remove(&o.departed,oldest)
                }
                insert(&o.departed,len(o.departed),{m.user,now},DEPARTED_MAX) or_return
            } else if at>=0 {o.members[at]=m}
            else {
                insert(&o.members,len(o.members),m,MEMBERS_MAX) or_return
                for d,i in o.departed {if d.user==m.user {ordered_remove(&o.departed,i);break}}
            }
            if q.op==.Remove || m.role!=.Admin {
                #reverse for x,i in o.tokens {if x.by==m.user {ordered_remove(&o.tokens,i)}}
                #reverse for x,i in o.invites {if x.by==m.user {ordered_remove(&o.invites,i)}}
            }
        case .Invite_Make:
            x:=q.invite
            x.by=actor
            invite_add(&o.invites,x,now) or_return
        case .Invite_Drop: invite_remove(&o.invites,q.invite.id) or_return
        case .Token_Make:
            x:=q.token
            x.by=actor
            if x.hash=={} || x.scopes=={} || x.scopes-SCOPES_ALL!={} || x.label!="" && !kai.name_valid(x.label) || !time_valid(x.expires,now,TOKEN_SECONDS_MAX) {return .Invalid_Argument}
            #reverse for t,i in o.tokens {
                if t.expires<=now {ordered_remove(&o.tokens,i)}
                else if t.hash==x.hash {return .Exists}
            }
            insert(&o.tokens,len(o.tokens),x,TOKENS_MAX) or_return
        case .Token_Drop:
            found:=false
            for t,i in o.tokens {if t.hash==q.token.hash {ordered_remove(&o.tokens,i);found=true;break}}
            if !found {return .Missing}
        case .Policy:
            if q.policy>max(Cache_Policy) {return .Invalid_Argument}
            o.cache_policy=q.policy
        }
        index_invites(&c,{.Team,([16]u8)(id)},o.invites[:]) or_return
        doc:=team_bytes(&o) or_return
        if se:=catalog_commit(b,&c,cv,{.Team,([16]u8)(id),v,doc});se!=.Conflict {
            return logged_as(se,b,([16]u8)(id),{},who,now,context.temp_allocator,"team %s %v %v",o.handle,q.op,q.m.user)
        }
    }
    return .Busy
}

team_create :: proc(b:Backing,id:kai.Team_Id,handle,name:string,key:kai.Key,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Create,handle=handle,name=name})
}
team_member_set :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,m:Team_Member,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Set,m=m})
}
team_member_remove :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,user:kai.Principal_Id,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Remove,m={user=user}})
}
policy_set :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,policy:Cache_Policy,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Policy,policy=policy})
}
team_token_make :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,secret:[32]u8,scopes:Scopes,label:string,now,seconds:i64) -> Error {
    if seconds<=0 || seconds>TOKEN_SECONDS_MAX {return .Invalid_Argument}
    return team_change(b,id,{device=key},now,{op=.Token_Make,token={hash=secret_hash(secret),scopes=scopes,label=label,expires=now+seconds*1e9}})
}
team_token_drop :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,hash:[32]u8,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Token_Drop,token={hash=hash}})
}
team_token_allows :: proc(o:^Team,secret:[32]u8,scope:Scope,now:i64) -> bool {
    hash:=secret_hash(secret)
    for x in o.tokens {if x.hash==hash && x.expires>now && scope in x.scopes {return true}}
    return false
}

@(private)
team_load :: proc(b:Backing,id:kai.Team_Id,a:runtime.Allocator) -> (o:Team,v:Version,error:Error) {
    body,version:=load(b,doc_name("team",id),.Team,a) or_return
    o=team_decode(body,a) or_return
    if o.id!=id {return {},{},.Corrupt}
    return o,version,.None
}

team_read :: proc(b:Backing,id:kai.Team_Id,allocator:=context.temp_allocator) -> (o:Team,error:Error) {
    _=catalog_read(b) or_return
    o,_=team_load(b,id,allocator) or_return
    return
}

team_invite_make :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,x:Invite,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Invite_Make,invite=x})
}
team_invite_drop :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,invite:[16]u8,now:i64) -> Error {
    return team_change(b,id,{device=key},now,{op=.Invite_Drop,invite={id=invite}})
}
team_invite_redeem :: proc(b:Backing,id:kai.Team_Id,key:kai.Key,hash:[32]u8,now:i64) -> (role:kai.Role,error:Error) {
    error=team_change(b,id,{device=key},now,{op=.Redeem,invite={hash=hash},role=&role})
    return
}
team_invite_redeem_as :: proc(b:Backing,id:kai.Team_Id,actor:kai.Principal_Id,hash:[32]u8,now:i64) -> (role:kai.Role,error:Error) {
    error=team_change(b,id,{principal=actor},now,{op=.Redeem,invite={hash=hash},role=&role})
    return
}
