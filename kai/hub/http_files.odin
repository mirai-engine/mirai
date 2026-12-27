package hub

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/diff"
import "mirai:store"

WEB_TEXT_MAX :: 512<<10

@(private)
web_revision :: proc(r:^HTTP_Repo,k:^Kept,ref:string) -> (rev:kai.Revision,ok:bool) {
    for b in r.refs.branches {if b.name==ref {return b.target,true}}
    if ref==kai.BRANCH_DEFAULT {return {},true}
    if !kai.hex_parse(ref,rev[:]) || rev=={} {return {},false}
    // A store can contain backups and incomplete uploads. A hash alone is
    // never authority to read them, even when the repository is public.
    tips,_,read:=shown_tips(r.sv,k,&r.refs,.Anyone)
    return rev,read && tips_reach(r.sv,k,tips,rev)
}

@(private)
web_raw_url :: proc(r:^HTTP_Repo,ref,path:string) -> string {
    return fmt.tprintf("/api/v1/repos/%s/%s/raw?ref=%s&path=%s",http_encode(r.owner),http_encode(r.doc.name),http_encode(ref),http_encode(path))
}

@(private)
web_mime :: proc(path:string) -> string {
    i:=strings.last_index_byte(path,'.')
    if i>=0 {
        switch strings.to_lower(path[i+1:],context.temp_allocator) {
        case "png": return "image/png"
        case "jpg","jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "txt","md","odin","gd","rs","go","py","js","css","html","json","toml","yaml","yml","ts","cpp","h","c","xml","csv","sh": return "text/plain; charset=utf-8"
        }
    }
    return "application/octet-stream"
}

@(private)
web_text :: proc(k:^Kept,hash:store.Hash,size:u64) -> (text:string,binary:bool) {
    if hash=={} {return "",false}
    o,e:=store.object_open(&k.s,hash)
    if e!=.None {return "",true}
    defer store.object_close(&o)
    if store.object_size(&o)!=size {return "",true}
    data:=make([]u8,size>WEB_TEXT_MAX?8192:int(size),context.temp_allocator)
    if store.object_read(&o,0,data)!=.None || strings.index_byte(string(data),0)>=0 {return "",true}
    if size>WEB_TEXT_MAX {
        for i in 0..<4 {if utf8.valid_string(string(data[:len(data)-i])) {return "",false}}
        return "",true
    }
    if !utf8.valid_string(string(data)) {return "",true}
    return string(data),false
}

Web_Entry :: struct {name,path,kind:string,size:u64,private:bool}
Web_Root :: struct {k:^Kept,tree:store.Hash}
@(private)
web_files :: proc(r:^HTTP_Repo,action:string) -> (res:HTTP_Response) {
    ref,path:=r.query["ref"],r.query["path"]
    if action=="" || ref=="" {ref=kai.BRANCH_DEFAULT}
    if path!="" && !kai.path_valid(path) {return http_error(400)}
    k,_:=store_take(r.sv,r.team,r.doc.id)
    if k==nil {return http_error(503)}
    defer if res.kept!=k {store_done(r.sv,k)}
    rev,ok:=web_revision(r,k,ref)
    if !ok {return http_error(404)}
    roots:[2]Web_Root
    roots[0].k=k
    if rev!={} {
        c,e:=kai.commit_get(&k.s,rev,context.temp_allocator)
        if e!=.None {return http_error(404)}
        roots[0].tree=c.tree
    }
    // Only the named main branch is a working view. Historical reads and
    // diffs use the immutable public tree, even at the current revision.
    if ref==kai.BRANCH_DEFAULT && r.role>=.Reader && r.refs.private_overlay!={} {
        overlay,_:=store_take(r.sv,r.team,r.doc.id,true,true)
        if overlay==nil {return http_error(503)}
        roots[1].k=overlay
    }
    defer if roots[1].k!=nil && res.kept!=roots[1].k {store_done(r.sv,roots[1].k)}
    if roots[1].k!=nil {
        c,e:=kai.commit_get(&roots[1].k.s,r.refs.private_overlay,context.temp_allocator)
        if e!=.None {return http_error(500)}
        roots[1].tree=c.tree
    }
    if action=="" {
        Branch :: struct {name,head:string}
        branches:=make([]Branch,len(r.refs.branches),context.temp_allocator)
        for b,i in r.refs.branches {branches[i]={b.name,id_text(b.target)}}
        readme:=""
        count:u32
        for x,i in roots {
            if x.tree=={} {continue}
            if i==1 {totals,_:=kai.tree_totals(&x.k.s,x.tree);count=totals.files}
            entry,_:=kai.tree_entry(&x.k.s,x.tree,"README.md")
            if entry.address!={} && entry.kind!=.Folder {readme,_=web_text(x.k,entry.address,entry.size)}
        }
        return http_json(struct {
            repo_id,owner,name,visibility:string,personal:bool,role,default_branch:string,branches:[]Branch,
            locks_count,open_proposals_count:int,private_files_count:u32,readme:string,
        }{id_text(r.doc.id),r.owner,r.doc.name,r.doc.visibility==.Public?"public":"private",r.doc.owner.kind==.User,
          WEB_ROLES[r.role],kai.BRANCH_DEFAULT,branches,len(r.refs.locks),web_open_count(r.sv.backing,r.doc.id),count,readme})
    }
    if action=="tree" {
        entries:=make([dynamic]Web_Entry,context.temp_allocator)
        index:=make(map[string]int,context.temp_allocator)
        found:=path==""
        for x,i in roots {
            if x.tree=={} {continue}
            dir:=x.tree
            if path!="" {
                entry,e:=kai.tree_entry(&x.k.s,x.tree,path)
                if e!=.None || entry.kind!=.Folder {continue}
                dir=entry.address
            }
            found=true
            items:=make([dynamic]kai.Tree_Entry,context.temp_allocator)
            if _,e:=kai.folder_get(&x.k.s,dir,&items,nil,context.temp_allocator);e!=.None {return http_error(404)}
            for f in items {
                row:=Web_Entry{f.name,path==""?f.name:fmt.tprintf("%s/%s",path,f.name),f.kind==.Folder?"dir":"file",f.size,i==1}
                if at,exists:=index[f.name];exists {
                    if row.kind=="dir" && entries[at].kind=="dir" {entries[at].size+=row.size}
                    else {entries[at]=row}
                } else {index[f.name]=len(entries);append(&entries,row)}
            }
        }
        if !found {return http_error(404)}
        slice.sort_by(entries[:],proc(a,b:Web_Entry) -> bool {return a.kind==b.kind?a.name<b.name:a.kind=="dir"})
        return http_json(struct {ref,rev,path:string,entries:[]Web_Entry}{ref,id_text(rev),path,entries[:]})
    }
    #reverse for x,i in roots {
        if x.tree=={} {continue}
        entry,e:=kai.tree_entry(&x.k.s,x.tree,path)
        if e!=.None || entry.address=={} {continue}
        if entry.kind==.Folder || entry.kind==.Conflict {return http_error(404)}
        mime:=web_mime(path)
        if action=="raw" {
            return {status=200,mime=mime,kept=x.k,raw=entry.address,size=entry.size,
                    headers="Content-Security-Policy: sandbox; default-src 'none'\r\n"}
        }
        text,binary:=web_text(x.k,entry.address,entry.size)
        content:Maybe(string)
        if !binary && entry.size<=WEB_TEXT_MAX {content=text}
        return http_json(struct {path:string,size:u64,private,binary:bool,mime,raw_url:string,content:Maybe(string) `json:",omitempty"`}{
            path,entry.size,i==1,binary,mime,web_raw_url(r,ref,path),content})
    }
    return http_error(404)
}

Web_Line :: struct {kind:string,old,new:i32,text:string}
Web_Hunk :: struct {lines:[dynamic]Web_Line}
Web_Change :: struct {
    path,status:string,binary:bool,old_size,new_size:u64,additions,deletions:int,
    hunks:[dynamic]Web_Hunk,old_raw_url,new_raw_url:string `json:",omitempty"`,
    truncated:bool,
}

@(private)
web_diff :: proc(r:^HTTP_Repo,k:^Kept,base,head:kai.Revision) -> ([]Web_Change,bool) {
    a:=context.temp_allocator
    old,new:store.Hash
    if base!={} {
        c,e:=kai.commit_get(&k.s,base,a)
        if e!=.None {return nil,false}
        old=c.tree
    }
    c,e:=kai.commit_get(&k.s,head,a)
    if e!=.None {return nil,false}
    new=c.tree
    changes:=make([dynamic]kai.Diff,a)
    if kai.tree_diff(&k.s,old,new,&changes,a)!=.None {return nil,false}
    files:=make([]Web_Change,len(changes),a)
    budget:=4<<20
    lines_left:=30000
    for d,i in changes {
        f:=&files[i]
        f.path,f.old_size,f.new_size=d.path,d.before.size,d.after.size
        f.status=d.before.address=={}?"added":d.after.address=={}?"deleted":"modified"
        if d.before.address!={} {f.old_raw_url=web_raw_url(r,id_text(base),d.path)}
        if d.after.address!={} {f.new_raw_url=web_raw_url(r,id_text(head),d.path)}
        large:=f.old_size>WEB_TEXT_MAX || f.new_size>WEB_TEXT_MAX
        cost:=(f.old_size>WEB_TEXT_MAX?u64(8192):f.old_size)+(f.new_size>WEB_TEXT_MAX?u64(8192):f.new_size)
        if cost>u64(budget) {f.truncated=true;continue}
        budget-=int(cost)
        before,b1:=web_text(k,d.before.address,d.before.size)
        after,b2:=web_text(k,d.after.address,d.after.size)
        f.binary=b1 || b2
        if f.binary {continue}
        if large {f.truncated=true;continue}
        if strings.count(before,"\n")+strings.count(after,"\n")+2>lines_left {f.truncated=true;continue}
        lines:=make([dynamic]diff.Line,a)
        stats,de:=diff.lines(before,after,&lines,a)
        if de!=.None {return nil,false}
        lines_left-=len(lines)
        f.additions,f.deletions=stats.added,stats.removed
        rows:=make([dynamic]diff.Row,a)
        if diff.rows(lines[:],3,&rows)!=.None {return nil,false}
        f.hunks=make([dynamic]Web_Hunk,a)
        next:=true
        for row in rows {
            if row.line<0 {next=true;continue}
            if next {append(&f.hunks,Web_Hunk{make([dynamic]Web_Line,a)});next=false}
            l:=lines[row.line]
            text:=l.op==.Remove?before:after
            append(&f.hunks[len(f.hunks)-1].lines,Web_Line{l.op==.Remove?"delete":l.op==.Add?"add":"context",l.old,l.new,text[l.start:l.end]})
        }
    }
    return files,true
}

Web_Commit :: struct {
    id,short_id:string,parents:[]string,author_handle,author_name,device:string,timestamp_ms:i64,message:string,
    tips:[dynamic]string,files:Maybe([]Web_Change) `json:",omitempty"`,
}

@(private)
web_commits :: proc(r:^HTTP_Repo,sub:string) -> HTTP_Response {
    a:=context.temp_allocator
    ref:=r.query["ref"]
    if ref=="" {ref=kai.BRANCH_DEFAULT}
    k,_:=store_take(r.sv,r.team,r.doc.id)
    if k==nil {return http_error(503)}
    defer store_done(r.sv,k)
    rev,ok:=web_revision(r,k,sub!=""?sub:ref)
    if !ok || sub!="" && rev=={} {return http_error(404)}
    list:=make([dynamic]Web_Commit,a)
    limit:=50
    if s:=r.query["limit"];s!="" {
        limit=web_number(s)
        if limit<1 || limit>200 {return http_error(400)}
    }
    history:=make([dynamic]kai.Revision,a)
    if sub!="" {append(&history,rev)}
    else if rev!={} {
        sync.mutex_lock(&k.graph_lock)
        defer sync.mutex_unlock(&k.graph_lock)
        if k.graph.revisions.allocator.procedure==nil {kai.graph_init(&k.graph,r.sv.allocator)}
        if kai.graph_extend(&k.graph,&k.s,{rev})!=.None ||
            kai.graph_mark(&k.graph,{rev},make([]bool,len(k.graph.revisions),a),&history)!=.None {return http_error(500)}
        // Graph indices put every parent before its children, even across merges.
        slice.sort_by_with_data(history[:],proc(x,y:kai.Revision,data:rawptr) -> bool {
            g:=(^kai.Graph_Index)(data)
            return g.lookup[x]>g.lookup[y]
        },&k.graph)
    }
    before:=r.query["before"]
    files:[]Web_Change
    for id in history {
        if sub=="" && before!="" {if id_text(id)==before {before=""};continue}
        c,e:=kai.commit_get(&k.s,id,a)
        if e!=.None {return http_error(404)}
        text:=id_text(id)
        row:=Web_Commit{id=text,short_id=text[:8],message=c.description,timestamp_ms=c.written/WEB_MS,
            parents=make([]string,len(c.parents),a),tips=make([dynamic]string,a)}
        row.author_handle,row.author_name,row.device=web_author(r,c.author)
        for parent,i in c.parents {row.parents[i]=id_text(parent)}
        for b in r.refs.branches {if b.target==id {append(&row.tips,b.name)}}
        if sub!="" {
            parent:kai.Revision
            if len(c.parents)>0 {parent=c.parents[0]}
            if files,ok=web_diff(r,k,parent,id);!ok {return http_error(404)}
            row.files=files
            return http_json(row)
        }
        append(&list,row)
        if len(list)==limit {break}
    }
    if before!="" {return http_error(404)}
    return http_json(struct {ref:string,commits:[]Web_Commit}{ref,list[:]})
}
