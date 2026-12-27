package kai

import "core:slice"
import "core:strings"
import "mirai:store"

// Names like those of keys and credentials, as a list of patterns
// (ignore_parse): what a public repository refuses to take. The list a
// new project starts with (IGNORE_DEFAULT) leaves every one of them out.
SECRET_PATTERNS :: ".env\n.env.*\n*.pem\n*.key\n*.p12\n*.pfx\n*.jks\n*.keystore\nid_rsa\nid_dsa\nid_ecdsa\nid_ed25519\ncredentials.json\n.npmrc\n.netrc\n"

// Only the final filename can be a template. A matching parent still blocks it.
@(private)
secret_path :: proc(secrets:^Ignore,path:string) -> bool {
    rule,_,hit:=ignore_path(secrets,path,lines_alone=true)
    if !hit || rule!=".env.*" {return hit}
    slash:=strings.last_index_byte(path,'/')
    name:=path[slash+1:]
    for template in ([]string{".env.example",".env.sample",".env.template",".env.dist"}) {
        if !glob(template,name) {continue}
        if slash<0 {return false}
        _,_,blocked:=ignore_path(secrets,path[:slash],folder=true,lines_alone=true)
        return blocked
    }
    return true
}

// A path named like a secret, and the commit that added it.
Secret :: struct {
    path:string,
    commit:Revision,
}

// The paths named like secrets that the commits of revision's history add
// which none of held reaches, in the temp allocator: each of those commits
// is asked, so a path a later commit removed is found too, as its bytes go
// up with the history. The names alone decide: no rule of a workspace is
// asked. gone, sorted: files removed for good, which have no bytes to give. It
// reads the store alone; g indexes what it walks.
secret_paths :: proc(s:^store.Store,g:^Graph_Index,held:[]Revision,revision:Revision,gone:[]store.Hash=nil) -> (paths:[dynamic]Secret,error:Error) {
    secrets:=Ignore{rules=make([dynamic]Ignore_Rule,context.temp_allocator)}
    if _,why:=ignore_parse(&secrets,SECRET_PATTERNS);why!="" {return nil,.Invalid_Argument}
    paths=make([dynamic]Secret,context.temp_allocator)
    graph_extend(g,s,{revision}) or_return
    // Of held, those whose history this store holds: the rest stop no walk.
    known:=make([dynamic]Revision,context.temp_allocator)
    for h in held {
        if h!={} && graph_extend(g,s,{h})==.None {append(&known,h)}
    }
    empty:=tree_empty(s) or_return
    seen:=make(map[Revision]struct{},allocator=context.temp_allocator)
    stack:=make([dynamic]Revision,context.temp_allocator)
    append(&stack,revision)
    walk: for len(stack)>0 {
        at:=pop(&stack)
        if at in seen {continue}
        seen[at]={}
        for k in known {
            if graph_is_ancestor(g,at,k) {continue walk}
        }
        index:=g.lookup[at]
        parents:=graph_parents(g,index)
        // What a commit adds is in none of its parents; one with no parent adds all it holds.
        sides:=max(len(parents),1)
        added:=make(map[string]int,allocator=context.temp_allocator)
        for side in 0..<sides {
            diffs:=make([dynamic]Diff,context.temp_allocator)
            tree_diff(s,len(parents)==0?empty:g.trees[parents[side]],g.trees[index],&diffs,context.temp_allocator) or_return
            for d in diffs {
                if d.before.address!={} || d.after.address=={} || hash_listed(gone,d.after.address) {continue}
                if secret_path(&secrets,d.path) {added[d.path]+=1}
            }
        }
        for path,count in added {
            if count==sides {append(&paths,Secret{path,at})}
        }
        for parent in parents {append(&stack,g.revisions[parent])}
    }
    slice.sort_by(paths[:],proc(a,b:Secret) -> bool {return a.path<b.path})
    return
}
