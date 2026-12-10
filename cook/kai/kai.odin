// What Kai knows of Mirai projects: the structural merge of assets, row by
// id and field by field (asset.scene_merge), which folders of a project a
// workspace leaves out (Checkouts), and the names of secrets a public publish
// refuses.
package kai_assets

import "core:fmt"
import "core:os"
import "core:slice"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"

// What the asset driver reads documents with. It must outlive the drivers
// made from it.
Asset_Driver :: struct {
    types:^asset.Types,
}

// The driver that merges the assets of Mirai: a document merges row by id and
// field by field, a scene keeps its hierarchy valid, and what both sides
// changed apart is a conflict whose partial result keeps ours there. A file
// that is not an asset is left to the next driver.
driver :: proc(d:^Asset_Driver) -> vcs.Driver {
    return {data=d,merge=asset_merge}
}

// The checkouts of the plugins from git the manifest of a project names
// (`sources`), which git versions and each machine makes (install.sync): the
// folders a workspace over the project leaves out besides what no workspace
// versions (vcs.Ignore). It must not move while a workspace reads it.
Checkouts :: struct {
    folders:[project.MAX_SOURCES]string, // from the root, into text; "" where the manifest names none
    text:[project.MAX_SOURCES][len("plugins/")+size_of(project.Name)]u8,
}

// Reads the plugins from git the manifest of the project at root names; none
// when it has no manifest yet.
checkouts_read :: proc(c:^Checkouts,root:string) {
    c^={}
    m,error:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
    if error.code!=.None {return}
    names:=project.FOLDER_NAMES
    for &source,i in m.sources {
        if name:=base.text_get(source.name[:]);name!="" {c.folders[i]=fmt.bprintf(c.text[i][:],"%s/%s",names[.Plugins],name)}
    }
}

// The options of a workspace over a project: the checkouts it leaves out and the asset driver.
workspace_options :: proc(c:^Checkouts,drivers:[]vcs.Driver) -> vcs.Workspace_Options {
    return {checkouts=c.folders[:],drivers=drivers}
}

// Names like those of keys and credentials, as a list of patterns
// (vcs.ignore_parse): what a public repository refuses to take. The list a
// new project starts with (vcs.IGNORE_DEFAULT) leaves every one of them out.
SECRET_PATTERNS :: ".env\n.env.*\n*.pem\n*.key\n*.p12\n*.pfx\n*.jks\n*.keystore\nid_rsa\nid_dsa\nid_ecdsa\nid_ed25519\ncredentials.json\n.npmrc\n.netrc\n"

// A path named like a secret, and the change that added it.
Secret :: struct {
    path:string,
    change:vcs.Revision,
}

// The paths named like secrets that the changes of revision's history add
// which none of held reaches, in the temp allocator: each of those changes
// is asked, so a path a later change removed is found too, as its bytes go
// up with the history. The names alone decide: no rule of a workspace is
// asked, and a mount sends no bytes of its own. It reads the store alone; g
// indexes what it walks.
secret_paths :: proc(s:^store.Store,g:^vcs.Graph_Index,held:[]vcs.Revision,revision:vcs.Revision) -> (paths:[dynamic]Secret,error:vcs.Error) {
    secrets:=vcs.Ignore{rules=make([dynamic]vcs.Ignore_Rule,context.temp_allocator)}
    if _,why:=vcs.ignore_parse(&secrets,SECRET_PATTERNS);why!="" {return nil,.Invalid_Argument}
    paths=make([dynamic]Secret,context.temp_allocator)
    vcs.graph_extend(g,s,{revision}) or_return
    // Of held, those whose history this store holds: the rest stop no walk.
    known:=make([dynamic]vcs.Revision,context.temp_allocator)
    for h in held {
        if h!={} && vcs.graph_extend(g,s,{h})==.None {append(&known,h)}
    }
    empty:=vcs.tree_empty(s) or_return
    seen:=make(map[vcs.Revision]struct{},allocator=context.temp_allocator)
    stack:=make([dynamic]vcs.Revision,context.temp_allocator)
    append(&stack,revision)
    walk: for len(stack)>0 {
        at:=pop(&stack)
        if at in seen {continue}
        seen[at]={}
        for k in known {
            if vcs.graph_is_ancestor(g,at,k) {continue walk}
        }
        index:=g.lookup[at]
        parents:=vcs.graph_parents(g,index)
        // What a change adds is in none of its parents; one with no parent adds all it holds.
        sides:=max(len(parents),1)
        added:=make(map[string]int,allocator=context.temp_allocator)
        for side in 0..<sides {
            diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
            vcs.tree_diff(s,len(parents)==0?empty:g.trees[parents[side]],g.trees[index],&diffs,context.temp_allocator) or_return
            for d in diffs {
                if d.before.address!={} || d.after.address=={} || d.after.kind==.Mount {continue}
                if _,_,secret:=vcs.ignore_path(&secrets,d.path,lines_alone=true);secret {added[d.path]+=1}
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

// Writes the list a new project starts with (vcs.IGNORE_DEFAULT) at root,
// unless it has one.
ignore_default :: proc(root:string) -> vcs.Error {
    file:=project.path(root,vcs.IGNORE_FILE,allocator=context.temp_allocator)
    if os.exists(file) {return .None}
    return os.write_entire_file(file,transmute([]u8)string(vcs.IGNORE_DEFAULT))==nil?.None:.Io
}

@(private)
asset_merge :: proc(data:rawptr,input:^vcs.Driver_Input,out:^[dynamic]u8) -> vcs.Driver_Result {
    d:=(^Asset_Driver)(data)
    ours,origin,theirs:asset.Document
    if asset.document_read(&ours,input.ours)!=.None {return .Unsupported}
    defer asset.document_destroy(&ours)
    if asset.document_read(&theirs,input.theirs)!=.None {return .Unsupported}
    defer asset.document_destroy(&theirs)
    base_doc:^asset.Document
    if input.has_base {
        if asset.document_read(&origin,input.base)!=.None {return .Unsupported}
        base_doc=&origin
    }
    defer if base_doc!=nil {asset.document_destroy(&origin)}
    if ours.kind!=theirs.kind || (base_doc!=nil && origin.kind!=ours.kind) {return .Unsupported}
    m:asset.Merge
    defer asset.merge_destroy(&m)
    if asset.scene_merge(&m,d.types,&ours,base_doc,&theirs)!=.None {return .Error}
    bytes,e:=asset.document_bytes(&ours,context.temp_allocator)
    if e!=.None {return .Error}
    if merge_refused(d.types,bytes,input.ours) {
        if _,f:=append(out,..input.ours);f!=nil {return .Error}
        return .Conflicted
    }
    if _,f:=append(out,..bytes);f!=nil {return .Error}
    return len(m.conflicts)==0 ? .Resolved : .Conflicted
}

// Rows of one table may name rows of another by what they hold, which a merge
// of rows does not follow: a merged asset that breaks the rules of its kind
// where ours kept them is no result, and the file conflicts whole, as ours.
@(private)
merge_refused :: proc(types:^asset.Types,merged,ours:[]u8) -> bool {
    return !kind_valid(types,merged) && kind_valid(types,ours)
}

// Whether bytes are an asset its kind allows (asset.verify) and, of a scene,
// one that reads.
@(private)
kind_valid :: proc(types:^asset.Types,bytes:[]u8) -> bool {
    a:asset.Asset
    if asset.asset_open(&a,bytes)!=.None {return false}
    defer asset.asset_close(&a)
    if asset.verify(&a,types,"")!="" {return false}
    if a.blob.header.kind!=asset.KIND_SCENE {return true}
    scene:asset.Scene
    if asset.scene_read(&scene,types,bytes)!=.None {return false}
    asset.scene_destroy(&scene)
    return true
}
