package hub

import "core:mem"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

// Serves the records of the builds of a repository (authority.Artifacts).
// Beside who has the role, a machine that builds bears a token that writes the
// cache, and one that deploys a token that reads.
@(private)
request_artifact :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    repo:=kai.read_value(r,kai.Repo_Id)
    x:authority.Artifact_Record
    x.commit=kai.read_value(r,kai.Revision)
    if kind==.Artifact_Set {
        x.digest=kai.read_value(r,[32]u8)
        x.size=i64(kai.read_value(r,i64le))
        x.keep_count=u16(kai.read_value(r,u16le))
        x.keep_days=u16(kai.read_value(r,u16le))
    }
    x.platform=kai.read_sized(r)
    x.label=kai.read_sized(r)
    if !whole(r) {return false}
    standing,found:=session_standing(se,team,repo)
    scoped:=session_scope(se,team,.Cache_Write) || kind==.Artifact_List && session_scope(se,team,.Read)
    if !found || standing.repo_role<.Reader && !scoped {
        return settle(se,id,standing.role>=.Reader || scoped?.Missing:.Unauthorized)
    }
    // Held, so the repository is not removed while its document is written.
    k,refusal:=store_take(sv,team,repo,kind==.Artifact_Set)
    if k==nil {return refuse_store(se,id,refusal)}
    defer store_done(sv,k)
    now:=time.now()._nsec
    #partial switch kind {
    case .Artifact_Set:
        if _,e:=kai.commit_get(&k.s,x.commit,context.temp_allocator);e!=.None {
            return refuse(se,id,.Missing,"the server has no such commit: push it before its builds")
        }
        return settle(se,id,authority.artifact_set(b,repo,se.key,x,now,scoped))
    case .Artifact_Drop:
        dropped,e:=authority.artifact_drop(b,repo,se.key,x.commit,x.platform,x.label,scoped)
        n:=u16le(dropped)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Artifact_List:
        found,e:=authority.artifact_list(b,repo,se.key,x.commit,x.platform,x.label,now,scoped)
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.artifacts_bytes(&found)
        return settle(se,id,be,bytes)
    }
    return false
}

// What the last sweep of a team's stores did, for an admin of it.
@(private)
request_sweep_stats :: proc(se:^Caller,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    if !whole(r) {return false}
    x,_:=session_standing(se,team)
    if x.role<.Admin {return settle(se,id,.Unauthorized)}
    stats:=sweep_stats(se.sv,team)
    return answer(se,id,mem.ptr_to_bytes(&stats))
}
