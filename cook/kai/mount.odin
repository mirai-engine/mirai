package kai_assets

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:project"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What a project does with the repositories of its org it mounts (kai/mount.odin):
// a mount is a whole repository of the same org, at a pinned revision, at a
// path of the project. A commit closes the mounted repository's change first
// and the pin names it; a backup and a publish send each mounted repository
// before the project, and a publish moves the same bookmark of each mounted
// repository first, then the project's: two moves, in that order, and not
// one atomic step, so a publish cut between them leaves the mounted
// repository ahead, which the next publish finds there. A pull and a switch
// bring what the mounts of what they take pin, of each repository this
// device reads; one it does not read stays absent. A lock of a path inside a
// mount is the mounted repository's.
//
// A private part of a project (private) is a mount of a repository the
// project's own repository owns (owner_repo), listed for whom it names: the
// project's readers read the project and nothing of it.

// A mount of the working copy, as the CLI and the editor list it.
Mount_View :: struct {
    path:string,
    repo:string,   // as the org names it, else its id
    change:string, // the change it pins
    absent:bool,   // its files are not on disk: this device does not read the repository, or its files did not come
    file:bool,     // a file mount: one file stands at path
}

// The mounts of the working copy, in allocator.
mounts :: proc(p:^Project,t:^remote.Team,out:^[dynamic]Mount_View,allocator:=context.temp_allocator) -> vcs.Error {
    w:=&p.workspace
    vcs.workspace_snapshot(w) or_return
    list:=make([dynamic]vcs.Mount_At,context.temp_allocator)
    absent:=make([dynamic]bool,context.temp_allocator)
    vcs.workspace_mounts(w,&list,&absent) or_return
    for &m,k in list {
        name:=hex(m.pin.repo[:])
        if l,linked:=remote.team_link_of(t,w.repo.id);linked {
            o,_,e:=remote.team_org(t,l.org)
            if x,listed:=authority.org_repo(&o,m.pin.repo);e==.None && listed {name=x.name}
        }
        change:=hex(m.pin.revision[:6])
        if c,e:=vcs.change_get(w.repo.s,m.pin.revision,context.temp_allocator);e==.None {change=change_text(c.id)}
        append(out,Mount_View{
            path=strings.clone(m.path,allocator),repo=strings.clone(name,allocator),change=strings.clone(change,allocator),
            absent=absent[k],file=m.flags&vcs.MOUNT_FILE!=0,
        })
    }
    return .None
}

// Mounts the repository of the project's org that repo names at path, at
// what at names of it: a shared bookmark or person@device ("" is main). Its
// files come from the org's server and are written at path, which holds
// nothing yet. The pin is the working copy's until a commit closes it.
mount_add :: proc(p:^Project,t:^remote.Team,path,repo,at:string,cancel:^bool=nil) -> (revision:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    l:=project_of(p,t) or_return
    if !vcs.path_valid(path) || path==vcs.IGNORE_FILE {
        t.why=fmt.tprintf("%q is no path of the project to mount at: relative, with forward slashes",path)
        return {},.Invalid_Argument
    }
    if os.exists(project_path(w,path)) {
        entries,e:=os.read_all_directory_by_path(project_path(w,path),context.temp_allocator)
        if !os.is_dir(project_path(w,path)) || e!=nil || len(entries)>0 {
            t.why=fmt.tprintf("%s holds files already: a mount takes a path that holds nothing, so move them out of the way first",path)
            return {},.Invalid_Argument
        }
    }
    x:=repo_find(t,l.org,repo) or_return
    if x.id==l.repo {
        t.why="a repository does not mount itself"
        return {},.Invalid_Argument
    }
    ml:=mount_link(l.org,x.id)
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    refs_sync(t,&se,ml) or_return
    name:=at!=""?at:vcs.BOOKMARK_DEFAULT
    found:bool
    if revision,found=shared_find(t,ml,name);!found {
        t.why=fmt.tprintf("%q names nothing the org shares of %s: publish it first, or name another bookmark",name,x.name)
        return {},.Missing
    }
    files_bring(t,&se,w,ml,revision,nil) or_return
    if _,e:=vcs.workspace_mount_set(w,path,{x.id,revision});e!=.None {
        t.why=vcs.workspace_why(w,e)
        return {},e
    }
    return revision,.None
}

// Takes the mount at path out of the working copy: its files leave the disk,
// and its repository keeps its history.
mount_remove :: proc(p:^Project,t:^remote.Team,path:string) -> vcs.Error {
    w:=&p.workspace
    vcs.workspace_snapshot(w) or_return
    entry,_:=vcs.tree_entry(w.repo.s,w.state.tree,path)
    if entry.kind!=.Mount {
        t.why=fmt.tprintf("nothing is mounted at %s: mirai kai mount list names the mounts",path)
        return .Missing
    }
    if _,e:=vcs.workspace_mount_set(w,path,{});e!=.None {
        t.why=vcs.workspace_why(w,e)
        return e
    }
    return .None
}

// The link a mount of repo in org goes through: a mounted repository has the
// org's id on every machine.
@(private)
mount_link :: proc(org:vcs.Org_Id,repo:vcs.Repo_Id) -> remote.Link {
    return {local=repo,org=org,repo=repo}
}

@(private)
project_path :: proc(w:^vcs.Workspace,path:string) -> string {
    return strings.concatenate({w.root,"/",path},context.temp_allocator)
}

// What the mounts of revisions pin, each once, in the temp allocator.
@(private)
pins_of :: proc(s:^store.Store,revisions:[]vcs.Revision) -> []vcs.Mount_At {
    out:=make([dynamic]vcs.Mount_At,context.temp_allocator)
    for revision in revisions {
        c,e:=vcs.change_get(s,revision,context.temp_allocator)
        if e!=.None {continue}
        list:=make([dynamic]vcs.Mount_At,context.temp_allocator)
        vcs.tree_mounts(s,c.tree,&list)
        for m in list {
            seen:=false
            for x in out {seen||=x.pin==m.pin}
            if !seen {append(&out,m)}
        }
    }
    return out[:]
}

// Brings the history and the files of what the mounts of revisions pin, of
// each repository this device reads in the org of l: what a checkout of them
// writes. One it does not read is not asked, and stays absent.
@(private)
mounts_bring :: proc(t:^remote.Team,se:^remote.Session,w:^vcs.Workspace,l:remote.Link,revisions:[]vcs.Revision) -> vcs.Error {
    for m in pins_of(w.repo.s,revisions) {
        if !vcs.only_holds(w.state.only[:],m.path) {continue}
        // The server says who reads it: what this machine last saw of the org may be older.
        ml:=mount_link(l.org,m.pin.repo)
        refs,e:=remote.team_refs_sync(t,se,l.org,m.pin.repo)
        if e==.Unauthorized || e==.Missing {
            t.why=""
            continue
        }
        if e!=.None {return e}
        if _,ce:=vcs.change_get(w.repo.s,m.pin.revision,context.temp_allocator);ce==.Missing {
            have:=make([dynamic]vcs.Revision,context.temp_allocator)
            for b in refs.bookmarks {append(&have,b.target)}
            if ge:=remote.pull_graph(se,w.repo.s,l.org,m.pin.repo,m.pin.revision,have[:]);ge!=.None {return remote.team_said(t,se,ge)}
        }
        files_bring(t,se,w,ml,m.pin.revision,nil) or_return
    }
    return .None
}

// Whether a mount of revision pins what this machine lacks of a repository
// this device reads in org.
@(private)
mounts_lacking :: proc(t:^remote.Team,s:^store.Store,org:vcs.Org_Id,revision:vcs.Revision,only:[]string) -> bool {
    for m in pins_of(s,{revision}) {
        if !vcs.only_holds(only,m.path) {continue}
        if role,_:=remote.team_role(t,org,m.pin.repo);role==.None {continue}
        lacking,e:=remote.files_lacking(s,m.pin.revision,nil,nil,remote.obliterated(s,org,m.pin.repo))
        if e!=.None || len(lacking)>0 {return true}
    }
    return false
}

// Sends what the mounts of revision pin to their repositories before the
// repository of l takes revision: each as this device's head of it and, with
// a bookmark name, that bookmark of it moved there from where it was when it
// does not hold it yet (publish). A pin a repository holds already is left
// as it is; one it lacks in a repository this device only reads is refused.
@(private)
mounts_send :: proc(s:^store.Store,t:^remote.Team,se:^remote.Session,l:remote.Link,revision:vcs.Revision,name:string) -> vcs.Error {
    for m in pins_of(s,{revision}) {
        refs,e:=remote.team_refs_sync(t,se,l.org,m.pin.repo)
        if e==.Unauthorized || e==.Missing {continue}
        if e!=.None {return remote.team_said(t,se,e)}
        held:=make([dynamic]vcs.Revision,context.temp_allocator)
        for b in refs.bookmarks {append(&held,b.target)}
        if name=="" {
            for h in refs.heads {append(&held,h.target)}
        }
        if reaches(s,held[:],m.pin.revision) {continue}
        ml:=mount_link(l.org,m.pin.repo)
        if e:=push_to(s,t,se,ml,&refs,m.pin.revision);e!=.None {
            if e==.Unauthorized {t.why=fmt.tprintf("the mount at %s holds changes of a repository this device only reads: mirai kai restore takes its files back, or an admin of the org makes this device a writer of it",m.path)}
            return e
        }
        if name=="" {continue}
        at:=authority.refs_bookmark(&refs,name)
        g:vcs.Graph_Index
        vcs.graph_init(&g,context.temp_allocator)
        if at!={} && (vcs.graph_extend(&g,s,{at,m.pin.revision})!=.None || !vcs.graph_is_ancestor(&g,at,m.pin.revision)) {
            t.why=fmt.tprintf("%s of the repository mounted at %s moved past what the mount pins: mirai kai mount add takes it again, then publish",name,m.path)
            return .Stale
        }
        moved,me:=remote.bookmark_move(se,l.org,m.pin.repo,name,at,m.pin.revision)
        if me!=.None {return remote.team_said(t,se,me)}
        if moved.held!=m.pin.revision {
            t.why=fmt.tprintf("someone published the repository mounted at %s meanwhile: mirai kai pull, then publish again",m.path)
            return .Stale
        }
    }
    return .None
}

// The repository a path of the working copy is in, and the path in it: the
// mounted one for a path at or inside a mount, else the project's.
@(private)
path_route :: proc(p:^Project,t:^remote.Team,path:string) -> (l:remote.Link,inner:string,error:vcs.Error) {
    l=project_of(p,t) or_return
    list:=make([dynamic]vcs.Mount_At,context.temp_allocator)
    vcs.workspace_mounts(&p.workspace,&list) or_return
    for m in list {
        if !vcs.path_under(path,m.path) {continue}
        inner=m.path[strings.last_index_byte(m.path,'/')+1:]
        if path!=m.path {inner=path[len(m.path)+1:]}
        return mount_link(l.org,m.pin.repo),inner,.None
    }
    return l,path,.None
}

// What the working copy's mount of repo pins: where it stands in that
// repository, as lock_base reads it of a path inside the mount.
@(private)
mount_pinned :: proc(p:^Project,repo:vcs.Repo_Id) -> (revision:vcs.Revision,ok:bool) {
    list:=make([dynamic]vcs.Mount_At,context.temp_allocator)
    if vcs.workspace_mounts(&p.workspace,&list)!=.None {return}
    for m in list {
        if m.pin.repo==repo {return m.pin.revision,true}
    }
    return
}

// Closes the change of each mounted repository the working copy's mounts
// pin, before the working change closes (vcs.workspace_mounts_close).
@(private)
mounts_closed :: proc(w:^vcs.Workspace,t:^remote.Team) -> vcs.Error {
    if e:=vcs.workspace_mounts_close(w);e!=.None {
        t.why=vcs.workspace_why(w,e)
        return e
    }
    return .None
}

// Takes the file or folder at path of the project into a repository of its
// own, listed for the org's members of least role and up and for members
// (as writers, with whoever runs it), whose owner is the project's: a mount
// at path stands in its place, and the next commit or publish sends it. A
// path a rule of .kaiignore leaves out is taken from disk, and a line that
// names that path alone (from the root) leaves the list. A file stays where
// it is.
private :: proc(p:^Project,t:^remote.Team,path:string,least:vcs.Role,members:[]vcs.Key) -> (repo:authority.Repo,error:vcs.Error) {
    w:=&p.workspace
    l:=project_of(p,t) or_return
    if !vcs.path_valid(path) || path==vcs.IGNORE_FILE || path==project.PROJECT_FILE {
        t.why=fmt.tprintf("%q is no path of the project that can be private: relative, with forward slashes, and not %s or %s",path,vcs.IGNORE_FILE,project.PROJECT_FILE)
        return {},.Invalid_Argument
    }
    if !said(w,t,ignore_line_drop(w.root,path)) {return {},.Io}
    if _,e:=vcs.workspace_snapshot(w);e!=.None {return {},said_error(w,t,e)}
    s:=w.repo.s
    entry,ee:=vcs.tree_entry(s,w.state.tree,path)
    if ee!=.None {return {},said_error(w,t,ee)}
    found:=entry.address!={}
    tree:store.Hash
    flags:u8
    name:=path[strings.last_index_byte(path,'/')+1:]
    switch {
    case found && entry.kind==.Folder: tree=entry.address
    case found && (entry.kind==.File || entry.kind==.Executable):
        tree,error=vcs.tree_build(s,{{path=name,kind=entry.kind,address=entry.address,size=entry.size}})
        flags=vcs.MOUNT_FILE
    case found:
        t.why=fmt.tprintf("%s is %s: settle it first",path,entry.kind==.Mount?"a mount already":"in conflict")
        return {},.Invalid_Argument
    case os.is_file(project_path(w,path)):
        // Left out by .kaiignore: its bytes come from the disk.
        f:=vcs.File{path=name,kind=.File}
        f.address,f.size,error=vcs.file_put(s,project_path(w,path))
        if error==.None {tree,error=vcs.tree_build(s,{f})}
        flags=vcs.MOUNT_FILE
    case:
        t.why=fmt.tprintf("%s holds no file of the project: a folder a rule of %s leaves out is taken out of the list first",path,vcs.IGNORE_FILE)
        return {},.Missing
    }
    if error!=.None {return {},said_error(w,t,error)}

    o,_:=remote.team_org(t,l.org) or_return
    owner,_:=authority.org_repo(&o,l.repo)
    repo={id=vcs.random_id(vcs.Repo_Id),access=.Listed,min_role=least,owner_repo=l.repo}
    repo.roles=make([dynamic]authority.Repo_Role,context.temp_allocator)
    for key in members {append(&repo.roles,authority.Repo_Role{key,.Writer})}
    if own,_:=authority.org_role(&o,t.identity.key);own<.Admin && !slice.contains(members,t.identity.key) {append(&repo.roles,authority.Repo_Role{t.identity.key,own})}
    slice.sort_by(repo.roles[:],proc(a,b:authority.Repo_Role) -> bool {
        x,y:=a.key,b.key
        return mem.compare(x[:],y[:])<0
    })
    flat,_:=strings.replace_all(path,"/","-",context.temp_allocator)
    repo.name=strings.trim_right(fmt.tprintf("%s-%s",owner.name,flat),". ")
    for x in o.repos {
        if !vcs.repo_name_valid(repo.name) || strings.equal_fold(x.name,repo.name) {
            repo.name=fmt.tprintf("%s-private-%s",owner.name,hex(repo.id[:4]))
            break
        }
    }
    remote.team_repo_set(t,l.org,repo) or_return
    if _,e:=vcs.workspace_mount_new(w,path,repo.id,tree,flags);e!=.None {return {},said_error(w,t,e)}
    return repo,.None
}

// Takes the private part at path back into the project: its files are the
// project's own again, read by whoever reads the project. Its repository
// stays in the org, as older changes of the project pin it. Refused while a
// line of .kaiignore leaves the path out, which would leave it unversioned.
public :: proc(p:^Project,t:^remote.Team,path:string) -> vcs.Error {
    w:=&p.workspace
    l:=project_of(p,t) or_return
    vcs.workspace_snapshot(w) or_return
    entry,_:=vcs.tree_entry(w.repo.s,w.state.tree,path)
    if entry.kind!=.Mount {
        t.why=fmt.tprintf("%s is no private part of the project: mirai kai mount list names the mounts",path)
        return .Missing
    }
    pin,_:=vcs.mount_get(w.repo.s,entry.address) or_return
    o,_:=remote.team_org(t,l.org) or_return
    if x,listed:=authority.org_repo(&o,pin.repo);!listed || x.owner_repo!=l.repo {
        t.why=fmt.tprintf("%s mounts a repository of its own, not a private part of the project: mirai kai mount remove takes it out",path)
        return .Invalid_Argument
    }
    ig:vcs.Ignore
    if _,line,why:=vcs.ignore_read(&ig,w.root);why=="" {
        if rule,at,hit:=vcs.ignore_path(&ig,path,os.is_dir(project_path(w,path)));hit {
            t.why=fmt.tprintf("line %d of %s (%s) leaves %s out, so it would be versioned nowhere: take that line out first",at,vcs.IGNORE_FILE,rule,path)
            return .Invalid_Argument
        }
    } else {
        t.why=vcs.ignore_said(line,why)
        return .Ignore
    }
    if _,e:=vcs.workspace_mount_inline(w,path);e!=.None {
        t.why=e==.Missing?fmt.tprintf("the files of %s are not on this device: a pull brings them to who reads it",path):vcs.workspace_why(w,e)
        return e
    }
    return .None
}

// Drops the lines of the project's .kaiignore that name path alone, from the
// root (/path, a/b): a line that names it by its name at any depth stays, as
// it leaves out others. False when the list does not write.
@(private)
ignore_line_drop :: proc(root,path:string) -> bool {
    full:=strings.concatenate({root,"/",vcs.IGNORE_FILE},context.temp_allocator)
    bytes,e:=os.read_entire_file(full,context.temp_allocator)
    if e!=nil {return true}
    kept:=strings.builder_make(context.temp_allocator)
    dropped:=false
    text:=string(bytes)
    for line in strings.split_lines_iterator(&text) {
        x:=strings.trim_space(line)
        x=strings.trim_right(x,"/")
        rooted:=strings.has_prefix(x,"/") || strings.index_byte(x,'/')>=0
        if rooted && strings.trim_left(x,"/")==path {
            dropped=true
            continue
        }
        strings.write_string(&kept,line)
        strings.write_byte(&kept,'\n')
    }
    if !dropped {return true}
    return os.write_entire_file(full,kept.buf[:])==nil
}

@(private)
said :: proc(w:^vcs.Workspace,t:^remote.Team,ok:bool) -> bool {
    if !ok {t.why=fmt.tprintf("%s does not write",vcs.IGNORE_FILE)}
    return ok
}

@(private)
said_error :: proc(w:^vcs.Workspace,t:^remote.Team,e:vcs.Error) -> vcs.Error {
    if t.why=="" {t.why=vcs.workspace_why(w,e)}
    return e
}
