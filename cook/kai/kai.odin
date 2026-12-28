// What the client of Kai (kai/client) knows of Mirai projects: the structural
// merge of assets, row by id and field by field (asset.scene_merge), the
// folders of a project a workspace leaves out (Checkouts), its manifest and
// the pins a push asks for (host), and what builds share with a team
// (shared.odin). The rest is the client's, named here for who works on
// projects (client.odin).
package kai_assets

import "base:runtime"
import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:cook/install"
import vcs "mirai:kai"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:std/base"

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

// The folders a workspace over a project leaves out besides what no workspace
// versions (vcs.Ignore): the engine's, which each machine makes, and the
// checkouts of the plugins from git its manifest names (`sources`), which git
// versions and each machine makes (install.sync). It must not move while a
// workspace reads it.
Checkouts :: struct {
    folders:[1+project.MAX_SOURCES]string, // from the root: ENGINE_FOLDER, then into text; "" where the manifest names none
    text:[project.MAX_SOURCES][len("plugins/")+size_of(project.Name)]u8,
}

ENGINE_FOLDER :: ".mirai" // what the engine makes of a project on each machine

// Reads the plugins from git the manifest of the project at root names; none
// when it has no manifest yet.
checkouts_read :: proc(c:^Checkouts,root:string) {
    c^={}
    c.folders[0]=ENGINE_FOLDER
    m,error:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
    if error.code!=.None {return}
    names:=project.FOLDER_NAMES
    for &source,i in m.sources {
        if name:=base.text_get(source.name[:]);name!="" {c.folders[1+i]=fmt.bprintf(c.text[i][:],"%s/%s",names[.Plugins],name)}
    }
}

// What a workspace over a Mirai project reads while it is open.
@(private)
State :: struct {
    types:asset.Types, // the engine's, when the host gave none
    owns_types:bool,
    driver:Asset_Driver,
    drivers:[1]vcs.Driver,
    checkouts:Checkouts,
    allocator:runtime.Allocator,
}

PROGRAM :: "mirai kai" // what runs the commands of Kai here

// The editor offers in its Kai tab what the messages of Kai name a command for.
@(private)
HINTS :: client.Hints{
    init=" (Enable Kai in the Kai tab)",pull=" (Pull in the Kai tab)",resolve=" or in the Kai tab",
    sandbox_begin="mirai session start --sandbox",sandbox_end="mirai session stop",
}

// A message of Kai as Mirai says it: its commands are those of `mirai kai`.
said :: proc(text:string) -> string {return vcs.named(PROGRAM,text)}

// Why a call that failed with e did, as Mirai says it: what the machine heard, or the error.
machine_said :: proc(t:^remote.Machine,e:vcs.Error) -> string {return said(t.why!=""?t.why:vcs.error_text(e))}
error_said :: proc(e:vcs.Error) -> string {return said(vcs.error_text(e))}

// What the client of Kai needs of Mirai for its projects. types: those the
// documents merge with, which outlive the projects opened; nil: the engine's.
host :: proc(types:^asset.Types=nil) -> client.Host {
    return {
        program=PROGRAM,hints=HINTS,
        data=types,manifest=project.PROJECT_FILE,ignore="/"+ENGINE_FOLDER+"/\n",
        open=host_open,refresh=host_refresh,close=host_close,title=host_title,push=install.pin_unpushed,
        fields=asset_fields,fields_resolve=asset_fields_resolve,detail=asset_detail,
    }
}

@(private)
host_open :: proc(h:^client.Host,root:string,allocator:runtime.Allocator) -> (state:rawptr,options:vcs.Workspace_Options,error:vcs.Error) {
    x,e:=new(State,allocator)
    if e!=nil {return nil,{},.Out_Of_Memory}
    x.allocator=allocator
    if h.data==nil {
        asset.types_init(&x.types)
        x.owns_types=true
        h.data=&x.types
    }
    x.driver.types=(^asset.Types)(h.data)
    x.drivers[0]=driver(&x.driver)
    checkouts_read(&x.checkouts,root)
    return x,{checkouts=x.checkouts.folders[:],drivers=x.drivers[:]},.None
}

@(private)
host_refresh :: proc(state:rawptr,root:string) {checkouts_read(&(^State)(state).checkouts,root)}

@(private)
host_close :: proc(state:rawptr) {
    x:=(^State)(state)
    if x.owns_types {asset.types_destroy(&x.types)}
    free(x,x.allocator)
}

@(private)
host_title :: proc(data:rawptr,root:string) -> string {
    m,e:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
    if e.code!=.None {return ""}
    return strings.clone(base.text_get(m.name[:]),context.temp_allocator)
}

@(private)
asset_merge :: proc(data:rawptr,input:^vcs.Driver_Input,out:^[dynamic]u8) -> vcs.Driver_Result {
    d:=(^Asset_Driver)(data)
    ours,origin,theirs:asset.Document
    if asset.document_read(&ours,input.ours)!=.None {return .Unsupported}
    defer asset.document_destroy(&ours)
    if out==nil {return .Resolved}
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
    if !asset.scene_kind(a.blob.header.kind) {return true}
    scene:asset.Scene
    if asset.scene_read(&scene,types,bytes)!=.None {return false}
    asset.scene_destroy(&scene)
    return true
}
