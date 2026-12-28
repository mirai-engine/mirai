package authority

import "base:runtime"
import "core:crypto"
import "core:strings"
import "kai:kai"

Invite_Kind :: enum u8 {Repo,Team}
Invite_Scope :: struct #packed {kind:Invite_Kind,id:[16]u8}
Invite :: struct {
    id:[16]u8,
    hash:[32]u8,
    role:kai.Role,
    by:kai.Principal_Id,
    expires:i64,
    max_uses,uses:u16,
    label:string,
}

// 32 distinct symbols. L and U replace Crockford's 0 and 1 so each
// character retains all five bits without using 0, O, 1 or I.
CODE_ALPHABET :: "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
#assert(len(CODE_ALPHABET)==32)

code_make :: proc(groups:=3) -> string {
    if groups!=2 && groups!=3 {return ""}
    buf:=make([]u8,groups*5-1,context.temp_allocator)
    crypto.rand_bytes(buf)
    alphabet:=CODE_ALPHABET
    for &ch,i in buf {ch=i%5==4?'-':alphabet[ch&31]}
    return string(buf)
}

code_hash :: proc(text:string,groups:=3) -> (digest:[32]u8,ok:bool) {
    if groups!=2 && groups!=3 || len(text)!=groups*5-1 && len(text)!=groups*4 {return}
    secret:[32]u8
    n:=0
    for ch,i in transmute([]u8)text {
        if len(text)==groups*5-1 && i%5==4 {
            if ch!='-' {return}
            continue
        }
        c:=ch
        if c>='a' && c<='z' {c-=32}
        if strings.index_byte(CODE_ALPHABET,c)<0 {return}
        secret[n]=c
        n+=1
    }
    return secret_hash(secret),true
}

@(private)
invites_write :: proc(w:^kai.Writer,list:[]Invite) {
    kai.write_value(w,u16le(len(list)))
    for x in list {
        kai.write_value(w,x.id)
        kai.write_value(w,x.hash)
        kai.write_value(w,x.role)
        kai.write_value(w,x.by)
        kai.write_value(w,i64le(x.expires))
        kai.write_value(w,u16le(x.max_uses))
        kai.write_value(w,u16le(x.uses))
        kai.write_sized(w,x.label)
    }
}

@(private)
invites_read :: proc(r:^kai.Reader,a:runtime.Allocator) -> (list:[dynamic]Invite,error:Error) {
    n:=int(kai.read_value(r,u16le))
    if n>INVITES_MAX {return nil,.Corrupt}
    list=make([dynamic]Invite,a)
    for _ in 0..<n {
        x:=Invite{kai.read_value(r,[16]u8),kai.read_value(r,[32]u8),kai.read_value(r,kai.Role),
                  kai.read_value(r,kai.Principal_Id),i64(kai.read_value(r,i64le)),
                  u16(kai.read_value(r,u16le)),u16(kai.read_value(r,u16le)),kai.read_sized(r)}
        if r.short || x.id=={} || x.hash=={} || x.by=={} || x.expires<=0 || !member_role(x.role) ||
           x.max_uses>0 && x.uses>=x.max_uses || x.label!="" && !kai.name_valid(x.label) {return nil,.Corrupt}
        for old in list {if old.id==x.id || old.hash==x.hash {return nil,.Corrupt}}
        insert(&list,len(list),x,INVITES_MAX) or_return
    }
    return
}

@(private)
index_invites :: proc(c:^Catalog,scope:Invite_Scope,list:[]Invite) -> Error {
    #reverse for x,i in c.invites {
        if x.scope_kind==scope.kind && x.scope_id==scope.id {ordered_remove(&c.invites,i)}
    }
    for x in list {
        if _,known:=catalog_invite(c,x.hash);known {return .Exists}
        if _,e:=append(&c.invites,Invite_Entry{x.hash,scope.kind,scope.id});e!=nil {return .Out_Of_Memory}
    }
    return .None
}

@(private)
invite_add :: proc(list:^[dynamic]Invite,x:Invite,now:i64) -> Error {
    if x.id=={} || x.hash=={} || !member_role(x.role) || x.label!="" && !kai.name_valid(x.label) ||
       x.uses!=0 || !time_valid(x.expires,now,INVITE_SECONDS_MAX) {return .Invalid_Argument}
    #reverse for held,i in list^ {
        if held.expires<=now {ordered_remove(list,i)}
        else if held.id==x.id || held.hash==x.hash {return .Exists}
    }
    return insert(list,len(list^),x,INVITES_MAX)
}

@(private)
invite_remove :: proc(list:^[dynamic]Invite,id:[16]u8) -> Error {
    for x,i in list^ {if x.id==id {ordered_remove(list,i);return .None}}
    return .Missing
}

// Whether x lets somebody in at now: asked before an account is made for it.
invite_live :: proc(x:Invite,now:i64) -> bool {return x.expires>now && (x.max_uses==0 || x.uses<x.max_uses)}

@(private)
invite_use :: proc(list:^[dynamic]Invite,hash:[32]u8,now:i64) -> (kai.Role,Error) {
    for &x,i in list^ {
        if x.hash!=hash {continue}
        if x.expires<=now {return {},.Expired}
        role:=x.role
        if x.uses<max(u16) {x.uses+=1}
        if x.max_uses>0 && x.uses>=x.max_uses {ordered_remove(list,i)}
        return role,.None
    }
    return {},.Missing
}
