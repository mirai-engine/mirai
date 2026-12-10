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
// (vcs.ignore_parse): what a publish to a public repository refuses to add.
SECRET_PATTERNS :: ".env\n.env.*\nid_rsa\nid_ed25519\ncredentials.json\n.npmrc\n.netrc\n*.pem\n*.key\n*.p12\n*.pfx\n*.keystore\n"

// A path named like a secret, and the change that added it.
Secret :: struct {
    path:string,
    change:vcs.Revision,
}

// The paths named like secrets that the changes from held (zero: none) to
// revision add, in the temp allocator: each change of that history is asked,
// so one that a later change removed is found too, as its bytes go up with
// the history.
secret_paths :: proc(w:^vcs.Workspace,held,revision:vcs.Revision) -> (paths:[dynamic]Secret,error:vcs.Error) {
    r:=&w.repo
    secrets:=vcs.Ignore{rules=make([dynamic]vcs.Ignore_Rule,context.temp_allocator)}
    vcs.ignore_parse(&secrets,SECRET_PATTERNS)
    paths=make([dynamic]Secret,context.temp_allocator)
    heads:=[2]vcs.Revision{revision,held}
    vcs.graph_extend(&r.graph,r.s,heads[:held=={}?1:2]) or_return
    seen:=make(map[vcs.Revision]struct{},allocator=context.temp_allocator)
    stack:=make([dynamic]vcs.Revision,context.temp_allocator)
    append(&stack,revision)
    for len(stack)>0 {
        at:=pop(&stack)
        if at in seen || (held!={} && vcs.graph_is_ancestor(&r.graph,at,held)) {continue}
        seen[at]={}
        c:=vcs.change_get(r.s,at,context.temp_allocator) or_return
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        diff(w,at,&diffs) or_return
        for d in diffs {
            if d.before.address!={} || d.after.address=={} {continue}
            if _,_,secret:=vcs.ignore_path(&secrets,d.path);secret {append(&paths,Secret{d.path,at})}
        }
        append(&stack,..c.parents)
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
