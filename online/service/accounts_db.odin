package service

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:third_party/sqlite"

@(private)
Accounts :: struct {
    lock:sync.Mutex,
    db:^sqlite.Db,
    registrations,pair_ips,pair_users:hub.Rate_Table,
}

@(private)
ACCOUNT_VERSION :: 3 // of the schema below, which sets it

@(private)
ACCOUNT_SCHEMA :: `CREATE TABLE users(
 id BLOB PRIMARY KEY NOT NULL CHECK(length(id)=16), handle TEXT UNIQUE NOT NULL,
 display_name TEXT NOT NULL, presence_opt_in INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
CREATE TABLE devices(
 public_key BLOB PRIMARY KEY NOT NULL CHECK(length(public_key)=32),
 user_id BLOB NOT NULL REFERENCES users(id), device_name TEXT NOT NULL,
 created_at INTEGER NOT NULL, revoked_at INTEGER);
CREATE INDEX devices_user ON devices(user_id);
CREATE TABLE device_requests(
 request_id BLOB PRIMARY KEY NOT NULL, user_id BLOB NOT NULL REFERENCES users(id),
 public_key BLOB NOT NULL, device_name TEXT NOT NULL, code_hash BLOB NOT NULL,
 attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 5,
 created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL, status INTEGER NOT NULL DEFAULT 0);
CREATE INDEX requests_user ON device_requests(user_id,status);
CREATE TABLE recovery_codes(
 code_hash BLOB PRIMARY KEY NOT NULL, user_id BLOB NOT NULL REFERENCES users(id), used_at INTEGER);
CREATE TABLE friendships(
 user_low BLOB NOT NULL REFERENCES users(id), user_high BLOB NOT NULL REFERENCES users(id),
 requester BLOB NOT NULL, status INTEGER NOT NULL, created_at INTEGER NOT NULL,
 updated_at INTEGER NOT NULL, PRIMARY KEY(user_low,user_high), CHECK(user_low<user_high));
CREATE INDEX friends_high ON friendships(user_high);
CREATE TABLE blocks(
 blocker BLOB NOT NULL REFERENCES users(id), blocked BLOB NOT NULL REFERENCES users(id),
 created_at INTEGER NOT NULL, PRIMARY KEY(blocker,blocked), CHECK(blocker!=blocked));
CREATE TABLE friend_invites(
 invite_id BLOB PRIMARY KEY NOT NULL, from_user BLOB NOT NULL REFERENCES users(id),
 to_user BLOB NOT NULL REFERENCES users(id), game_id BLOB NOT NULL, release_id BLOB NOT NULL,
 match_id BLOB NOT NULL, invite_token TEXT NOT NULL, created_at INTEGER NOT NULL,
 expires_at INTEGER NOT NULL);
CREATE INDEX incoming ON friend_invites(to_user,expires_at);
PRAGMA user_version=3;`

@(private)
Sql_Value :: union {
    string,i64,kai.Principal_Id,kai.Key,online.Pair_Request_Id,online.Match_Id,online.Release_Id,
    online.Game_Id,[16]u8,[32]u8,
}

@(private)
sql_prepare :: proc(db:^sqlite.Db,sql:string,args:..Sql_Value) -> (s:^sqlite.Stmt,e:authority.Error) {
    if sqlite.prepare_v2(db,raw_data(sql),c.int(len(sql)),&s,nil)!=sqlite.OK {return nil,.Io}
    for &arg,i in args {
        at:=c.int(i+1)
        rc:c.int
        switch v in arg {
        case string:
            if len(v)>int(max(c.int)) {sqlite.finalize(s);return nil,.Too_Large}
            text:=raw_data(v)
            // SQLite interprets a nil pointer as SQL NULL.
            if text==nil {text=raw_data(string(" "))}
            rc=sqlite.bind_text(s,at,text,c.int(len(v)),sqlite.TRANSIENT)
        case i64: rc=sqlite.bind_int64(s,at,v)
        case kai.Principal_Id,online.Pair_Request_Id,online.Match_Id,online.Game_Id,online.Release_Id,[16]u8:
            rc=sqlite.bind_blob(s,at,&arg,16,sqlite.TRANSIENT)
        case kai.Key,[32]u8: rc=sqlite.bind_blob(s,at,&arg,32,sqlite.TRANSIENT)
        }
        if rc!=sqlite.OK {sqlite.finalize(s);return nil,.Io}
    }
    return
}

@(private)
sql_run :: proc(db:^sqlite.Db,sql:string,args:..Sql_Value) -> authority.Error {
    s:=sql_prepare(db,sql,..args) or_return
    defer sqlite.finalize(s)
    switch sqlite.step(s) {
    case sqlite.DONE: return .None
    case sqlite.BUSY: return .Busy
    case 19: return .Exists // SQLITE_CONSTRAINT
    }
    return .Io
}

@(private)
sql_row :: proc(s:^sqlite.Stmt) -> (bool,authority.Error) {
    switch sqlite.step(s) {
    case sqlite.ROW: return true,.None
    case sqlite.DONE: return false,.None
    }
    return false,.Io
}

@(private)
sql_blob :: proc(s:^sqlite.Stmt,i:c.int,$T:typeid) -> (v:T,e:authority.Error) {
    p:=sqlite.column_blob(s,i)
    if p==nil || sqlite.column_bytes(s,i)!=size_of(T) {return {},.Corrupt}
    mem.copy_non_overlapping(&v,p,size_of(T))
    return
}

@(private)
sql_text :: proc(s:^sqlite.Stmt,i:c.int) -> string {
    p:=sqlite.column_text(s,i)
    if p==nil {return ""}
    return string(p[:sqlite.column_bytes(s,i)])
}

@(private)
sql_scalar :: proc(db:^sqlite.Db,sql:string,args:..Sql_Value) -> (value:i64,e:authority.Error) {
    s:=sql_prepare(db,sql,..args) or_return
    defer sqlite.finalize(s)
    if !(sql_row(s) or_return) {return 0,.Missing}
    return sqlite.column_int64(s,0),.None
}

// Opens accounts.db of the server's folder root, made when there is none, or,
// to verify it, reads it alone. why: "", or what is wrong with it and what to
// do: an older version needs a matching backup.
@(private)
accounts_open :: proc(a:^Accounts,root:string,verify:=false) -> (why:string) {
    path:=strings.concatenate({root,"/accounts.db"},context.temp_allocator)
    marker:=strings.concatenate({root,"/accounts.required"},context.temp_allocator)
    if !os.exists(path) {
        if os.exists(marker) {
            return fmt.tprintf("%s is gone, and with it the accounts: restore it from a backup of the server",path)
        }
        if verify {return ""}
    }
    // What SQLite says of the call that failed.
    failed :: proc(a:^Accounts,path:string) -> string {
        if a.db==nil {return "memory ran out"}
        switch sqlite.errcode(a.db) {
        case sqlite.CORRUPT,sqlite.NOTADB: return fmt.tprintf("%s is damaged: restore it from a backup of the server",path)
        case sqlite.BUSY: return fmt.tprintf("%s is in use by another process: stop it first",path)
        }
        return fmt.tprintf("%s does not open (%s): give this user read and write access to it and its folder",
                           path,sqlite.errmsg(a.db))
    }
    READONLY :: 1
    flags:=verify?READONLY:sqlite.OPEN_READWRITE|sqlite.OPEN_CREATE
    file:=strings.clone_to_cstring(path,context.temp_allocator)
    if file==nil {return "memory ran out"}
    if sqlite.open_v2(file,&a.db,c.int(flags),nil)!=sqlite.OK {return failed(a,path)}
    db:=a.db
    if sqlite.busy_timeout(db,5000)!=sqlite.OK {return failed(a,path)}
    version,e:=sql_scalar(db,"PRAGMA user_version")
    if e!=.None {return failed(a,path)}
    if version!=ACCOUNT_VERSION && (version!=0 || verify) {
        said:=fmt.tprintf("%s is of version %d and this server reads %d: ",path,version,ACCOUNT_VERSION)
        if version>ACCOUNT_VERSION {return strings.concatenate({said,"a newer server wrote it, so run that one"},context.temp_allocator)}
        return strings.concatenate({said,"restore a backup matching this server version"},context.temp_allocator)
    }
    if verify {
        s,se:=sql_prepare(db,"PRAGMA integrity_check")
        if se!=.None {return failed(a,path)}
        defer sqlite.finalize(s)
        if sqlite.step(s)==sqlite.ROW && sql_text(s,0)=="ok" && sqlite.step(s)==sqlite.DONE {return ""}
        return fmt.tprintf("%s is damaged: restore it from a backup of the server",path)
    }
    if sqlite.exec(db,"PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE",
                   nil,nil,nil)!=sqlite.OK {return failed(a,path)}
    // Another process may have made the schema since.
    if version,e=sql_scalar(db,"PRAGMA user_version");e!=.None {return failed(a,path)}
    if version==0 && sqlite.exec(db,ACCOUNT_SCHEMA,nil,nil,nil)!=sqlite.OK || sql_run(db,"COMMIT")!=.None {return failed(a,path)}
    if !os.exists(marker) && os.write_entire_file(marker,"1")!=nil {
        return fmt.tprintf("%s could not be written: give this user write access to its folder",marker)
    }
    return ""
}

@(private)
accounts_close :: proc(a:^Accounts) {
    sqlite.close_v2(a.db)
    a.db=nil
}

// Missing means an unlinked key. A revoked binding stays reserved permanently.
@(private)
device_binding :: proc(db:^sqlite.Db,key:kai.Key) -> (user:kai.Principal_Id,revoked:bool,e:authority.Error) {
    s:=sql_prepare(db,"SELECT user_id,revoked_at IS NOT NULL FROM devices WHERE public_key=?",key) or_return
    defer sqlite.finalize(s)
    if !(sql_row(s) or_return) {return}
    user=sql_blob(s,0,kai.Principal_Id) or_return
    return user,sqlite.column_int64(s,1)!=0,.None
}

@(private)
account_resolve :: proc(data:rawptr,key:kai.Key) -> (kai.Principal_Id,bool) {
    a:=(^Accounts)(data)
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    user,revoked,e:=device_binding(a.db,key)
    return user,revoked || e!=.None
}

