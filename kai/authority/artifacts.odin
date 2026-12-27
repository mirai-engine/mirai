package authority

import "base:runtime"
import "mirai:kai"

// The builds of a repository by the commit they were made of, in one document:
// which platform and label, and the address and size of what the build gave,
// so who looks for the commit that broke something finds the builds there are
// and does not make them again. A record names bytes and holds none: they are
// kept where the build put them (the cache, a release, a bucket). It goes
// keep_days after it was made, or once keep_count newer ones of its platform
// and label are there. The records stand in the order they were made.

ARTIFACTS_MAX :: 4096
ARTIFACT_NAME_MAX :: 64 // bytes of a platform or a label

Artifact_Record :: struct {
    commit:kai.Revision,
    platform:string,
    label:string,     // of builds of one commit and platform, "" for the only one
    digest:[32]u8,    // BLAKE3 of the bytes
    size:i64,
    by:kai.Key,       // the device that recorded it
    created_at:i64,   // ns, the server's clock
    keep_count:u16,   // newest of its platform and label that stay; 0: any number
    keep_days:u16,    // 0: for ever
}

Artifacts :: struct {
    records:[dynamic]Artifact_Record,
}

@(private)
artifact_name_valid :: proc(name:string) -> bool {
    return len(name)<=ARTIFACT_NAME_MAX && (name=="" || branch_valid(name))
}

@(private)
artifact_valid :: proc(r:^Artifact_Record) -> bool {
    return r.commit!={} && r.digest!={} && r.size>=0 && r.by!={} && r.platform!="" &&
           artifact_name_valid(r.platform) && artifact_name_valid(r.label)
}

// Whether r is of commit, platform and label, each any when it is zero.
artifact_is :: proc(r:^Artifact_Record,commit:kai.Revision,platform,label:string) -> bool {
    return (commit=={} || r.commit==commit) && (platform=="" || r.platform==platform) &&
           (label=="" || r.label==label)
}

@(private)
artifacts_encode :: proc(a:^Artifacts,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Artifacts,allocator)
    kai.write_value(&w,u16le(len(a.records)))
    for x in a.records {
        kai.write_value(&w,x.commit)
        kai.write_value(&w,x.digest)
        kai.write_value(&w,x.by)
        kai.write_value(&w,i64le(x.size))
        kai.write_value(&w,i64le(x.created_at))
        kai.write_value(&w,u16le(x.keep_count))
        kai.write_value(&w,u16le(x.keep_days))
        kai.write_sized(&w,x.platform)
        kai.write_sized(&w,x.label)
    }
    return
}

@(private)
artifacts_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (a:Artifacts,error:Error) {
    r:=kai.Reader{data=body}
    count:=int(kai.read_value(&r,u16le))
    if r.short || count>ARTIFACTS_MAX {return {},.Corrupt}
    a.records=make([dynamic]Artifact_Record,allocator)
    for _ in 0..<count {
        x:Artifact_Record
        x.commit=kai.read_value(&r,kai.Revision)
        x.digest=kai.read_value(&r,[32]u8)
        x.by=kai.read_value(&r,kai.Key)
        x.size=i64(kai.read_value(&r,i64le))
        x.created_at=i64(kai.read_value(&r,i64le))
        x.keep_count=u16(kai.read_value(&r,u16le))
        x.keep_days=u16(kai.read_value(&r,u16le))
        x.platform=kai.read_sized(&r)
        x.label=kai.read_sized(&r)
        if r.short || !artifact_valid(&x) {return {},.Corrupt}
        if _,e:=append(&a.records,x);e!=nil {return {},.Out_Of_Memory}
    }
    if r.at!=len(r.data) {return {},.Corrupt}
    return a,.None
}

artifacts_bytes :: proc(a:^Artifacts,allocator:=context.temp_allocator) -> ([]u8,Error) {
    w:=artifacts_encode(a,allocator)
    return w.data[:],w.failed?.Out_Of_Memory:.None
}

artifacts_of_bytes :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (a:Artifacts,error:Error) {
    return artifacts_decode(body_of(bytes,.Artifacts) or_return,allocator)
}

// The records of a repository as they stand, whether or not the team lists it.
artifacts_kept :: proc(b:Backing,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (a:Artifacts,error:Error) {
    a,_=artifacts_load(b,repo,allocator) or_return
    return
}

@(private)
artifacts_load :: proc(b:Backing,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (a:Artifacts,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("artifacts",repo,name[:]),.Artifacts,allocator)
    if e==.Missing {return {records=make([dynamic]Artifact_Record,allocator)},{},.None}
    if e!=.None {return {},{},e}
    a=artifacts_decode(body,allocator) or_return
    return a,held,.None
}

// The last record to go takes the document with it.
@(private)
artifacts_save :: proc(b:Backing,repo:kai.Repo_Id,a:^Artifacts,expect:Version,allocator:runtime.Allocator) -> Error {
    name:[DOC_NAME]u8
    w:=artifacts_encode(a,allocator)
    if len(a.records)==0 {clear(&w.data)}
    return save(b,repo_doc("artifacts",repo,name[:]),&w,expect)
}

// Takes out the records past what they say they are kept.
@(private)
artifacts_end :: proc(a:^Artifacts,now:i64,allocator:runtime.Allocator) -> (ended:int,error:Error) {
    newer:=make(map[[2]string]int,allocator)
    defer delete(newer)
    #reverse for x,i in a.records {
        name:=[2]string{x.platform,x.label}
        n:=newer[name]
        if x.keep_count>0 && n>=int(x.keep_count) || x.keep_days>0 && now-x.created_at>=i64(x.keep_days)*DAY {
            ordered_remove(&a.records,i)
            ended+=1
            continue
        }
        newer[name]=n+1
        if name not_in newer {return ended,.Out_Of_Memory}
    }
    return
}

// Who may change the records of a repository, or read them: a writer or a
// member of it, or the bearer of a token the caller vouches for (scoped).
@(private)
artifacts_role :: proc(b:Backing,repo:kai.Repo_Id,who:kai.Key,write,scoped:bool,allocator:runtime.Allocator) -> Error {
    doc:=repo_read(b,repo,allocator) or_return
    if scoped {return .None}
    user:=user_of(b,who)
    if !repo_is_member(b,&doc,user) || write && repo_role(b,&doc,user)<.Writer {return .Unauthorized}
    return .None
}

// --- What a server calls, in allocator, which the caller frees at once.

// Records a build as actor's at now. One of the same commit, platform and
// label takes the place of the one before it. Too_Large when the repository
// has ARTIFACTS_MAX that are all to be kept.
artifact_set :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,record:Artifact_Record,now:i64,scoped:=false,allocator:=context.temp_allocator) -> Error {
    x:=record
    x.by,x.created_at=actor,now
    if !artifact_valid(&x) {return .Invalid_Argument}
    artifacts_role(b,repo,actor,true,scoped,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        a,version:=artifacts_load(b,repo,allocator) or_return
        for &old,i in a.records {
            if old.commit==x.commit && old.platform==x.platform && old.label==x.label {
                ordered_remove(&a.records,i)
                break
            }
        }
        if _,e:=append(&a.records,x);e!=nil {return .Out_Of_Memory}
        _=artifacts_end(&a,now,allocator) or_return
        if len(a.records)>ARTIFACTS_MAX {return .Too_Large}
        if e:=artifacts_save(b,repo,&a,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// The records artifact_is says are asked for, oldest first.
artifact_list :: proc(b:Backing,repo:kai.Repo_Id,who:kai.Key,commit:kai.Revision,platform,label:string,now:i64,scoped:=false,allocator:=context.temp_allocator) -> (a:Artifacts,error:Error) {
    artifacts_role(b,repo,who,false,scoped,allocator) or_return
    a=artifacts_kept(b,repo,allocator) or_return
    _=artifacts_end(&a,now,allocator) or_return
    #reverse for &x,i in a.records {
        if !artifact_is(&x,commit,platform,label) {ordered_remove(&a.records,i)}
    }
    return
}

// Takes out the records of a commit, all or those of a platform and a label.
artifact_drop :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,commit:kai.Revision,platform,label:string,scoped:=false,allocator:=context.temp_allocator) -> (dropped:int,error:Error) {
    if commit=={} {return 0,.Invalid_Argument}
    artifacts_role(b,repo,actor,true,scoped,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        a,version:=artifacts_load(b,repo,allocator) or_return
        dropped=0
        #reverse for &x,i in a.records {
            if !artifact_is(&x,commit,platform,label) {continue}
            ordered_remove(&a.records,i)
            dropped+=1
        }
        if dropped==0 {return}
        if e:=artifacts_save(b,repo,&a,version,allocator);e!=.Conflict {return e==.None?dropped:0,e}
    }
    return 0,.Busy
}

// Ends what is past its time at now, as a sweep does.
artifacts_expire :: proc(b:Backing,repo:kai.Repo_Id,now:i64,allocator:=context.temp_allocator) -> (ended:int,error:Error) {
    for _ in 0..<UPDATE_TRIES {
        a,version:=artifacts_load(b,repo,allocator) or_return
        ended=artifacts_end(&a,now,allocator) or_return
        if ended==0 {return}
        if e:=artifacts_save(b,repo,&a,version,allocator);e!=.Conflict {return e==.None?ended:0,e}
    }
    return 0,.Busy
}
