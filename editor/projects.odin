package editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import "mirai:cook/build"
import "mirai:cook/install"
import ka "mirai:cook/kai"
import "mirai:cook/textures"
import "mirai:core"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:ui"

// The projects of this machine (project.Recent_Projects) on a screen that
// covers the editor, to choose one or create one. A launcher (--launcher,
// what mirai edit opens without a project) is an editor of the empty
// template that shows only this screen. Opening a project builds its editor
// library in this process, as Build does, and starts the editor on it; an
// editor of a project ends as it starts it.
// Before the build, the plugins from git a new project was given are added
// and those of its project.mirai checked out (cook/install).

PROJECTS_TEMPLATES :: 8
PROJECTS_WINDOW :: [2]i32{880,560} // points of the launcher, which does not resize, and of the dialog over a project
PROJECTS_SIDEBAR :: 155
PROJECTS_INSET :: 22
PROJECTS_TILE :: 56
PROJECTS_FADED :: 0.4 // opacity of what cannot be used while a project opens
PROJECTS_REFRESH_COOLDOWN :: time.Second
@(private) DIALOG_PROJECT_FOLDER :: u32(0x4d50524f)
@(private) DIALOG_PROJECT_LOCATION :: u32(0x4d504c43)

PROJECTS_LINKS :: 8
PROJECTS_ALL_CAPACITY :: 128

// A plugin of the engine or of the template a new project can get: none of
// the automatic ones, which come with their dependencies.
Projects_Plugin :: struct {
    name:project.Name,
    on:bool,    // project.mirai of the new project names it
    index:int,    // discovery order, including the automatic plugins
    needs:[]bool, // its dependencies in discovery order
    icon_file:[project.RECENT_PATH]u8,
    icon:Plugin_Icon,
}

Projects_Row :: struct {
    path:[project.RECENT_PATH]u8,
    name:[64]u8,
    missing:bool,       // the folder or its project.mirai is gone
    kai:[64]u8,         // what its workspace is on: a branch or the working commit
    link:remote.Link,
    team_name:[vcs.NAME_MAX+1]u8,
    sync:ka.Workspace_Sync, // its Kai workspace against branch
    branch:[64]u8,      // of its team: the one it is on, main on none
    can_push:bool,   // this machine has write permission in its linked team, and it is on a branch
    main_here:bool,     // when behind: every object of that branch is in the store, so Pull can start
    conflicts:u32,      // files in conflict in its working copy: no Push until they are resolved
    detail:[128]u8,     // last opened and a short location for namesakes
    bytes:i64,          // project content bytes (excluding .mirai and .git)
    has_size:bool,      // bytes is ready (immediately for Kai projects, off-thread otherwise)
    size:[24]u8,        // formatted bytes, as base.bytes_text produces
    recent_index:int,   // index in p.recent.projects, or -1 when discovered on disk
    thumbnail:u64,      // the key of the image its tile shows in the atlas of previews; 0: its letter
    thumbnail_slot:int,
}

// Off-thread content-size scan for non-Kai local projects so switching to
// All projects with many folders never stalls the launcher UI thread.
Projects_Size_Task :: struct {
    paths:[PROJECTS_ALL_CAPACITY][project.RECENT_PATH]u8,
    bytes:[PROJECTS_ALL_CAPACITY]i64,
    done:[PROJECTS_ALL_CAPACITY]bool, // atomic: bytes[i] is ready for paths[i]
    count:int,
    stop:bool,                        // atomic: main thread asked the scan to stop
    finished:bool,                    // atomic: worker returned
    thread:^thread.Thread,
}

// What the screen shows beside its sidebar.
Projects_View :: enum u8 {
    Recent,      // the projects opened on this machine
    All,         // every project discovered on this machine, then the team repositories not pulled
    Team,        // the Team view in place of the list (kai_launcher.odin)
    Friends,
    Settings,
    Account,
    Explore,
    New_Project, // the form of a new project
}

ACCOUNT_VIEWS :: bit_set[Projects_View]{.Account,.Friends}
PLAY_ONLY_VIEWS :: bit_set[Projects_View]{.Explore,.Friends,.Settings,.Account}

// The confirmation Remove local copy asks.
Projects_Removal :: struct {
    folder:[project.RECENT_PATH]u8,
    kai:bool,         // it is a Kai workspace, snapshotted before the question
    unpushed:bool, // no team has all it holds
}

@(storage)
Projects :: struct {
    shown:bool,     // the screen covers the editor: always in a launcher
    launcher:bool,  // this editor only chooses a project
    play_only:bool, // Mirai Play: Explore, Friends, Account and Settings only
    view:Projects_View,
    explore_pending,installed_only:bool,
    back:Projects_View, // the list, Recent or All, that Team and New project go back to
    recent:project.Recent_Projects,
    rows:[PROJECTS_ALL_CAPACITY]Projects_Row, // shown list, read when the screen opens or switches view
    row_count:int,
    local_count:int, // includes discovered projects for matching team repositories
    all_count:int,  // the projects All projects lists, in either view: the count beside the tabs
    selected:int,   // the row chosen to open, from 1; 0: none
    engine_branch:[64]u8,           // checked out in the repository of the engine
    home:[project.RECENT_PATH]u8,   // of the user: the paths under it are shown from ~
    search:[64]u8,
    search_length:int,
    scroll:[2]f32,
    refreshed_at:time.Tick, // last click on Refresh, to disable it for PROJECTS_REFRESH_COOLDOWN
    name:[64]u8,
    name_length:int,
    location:[project.RECENT_PATH]u8,
    location_length:int,
    templates:[PROJECTS_TEMPLATES][32]u8,
    template_count:int,
    template:int,
    kai:bool,       // the new project is a Kai workspace of its own; off: no version control
    plugins_open,advanced:bool,
    plugins:[dynamic]Projects_Plugin, // all available choices, including the template's
    picked:[project.MAX_CATALOG]bool,   // plugins of the catalog the new project gets
    links:[PROJECTS_LINKS]project.Url,  // repositories of plugins added by their address
    links_on:[PROJECTS_LINKS]bool,
    link_count:int,
    plugins_scroll:[2]f32,
    add_scroll:f32,                     // of the catalog in the popup of Add plugin
    // The project being opened: built on a background thread, then started.
    opening:[project.RECENT_PATH]u8,
    install:^install.Job, // its plugins from git, before the build
    run:^Build_Run,       // the editor build, package refresh and shaders running off the UI thread
    size_task:^Projects_Size_Task, // off-thread folder size scan for non-Kai local projects
    cancelling:bool,      // user asked to cancel; projects_poll cleans up without blocking a frame
    // What the opening said when it failed (projects_error_clear empties all of it).
    error:[1024]u8,
    error_length:int,
    error_details:bool,
    error_copied:f64,   // ui.Context.time its banner last copied it (error_banner)
    failed_opening:[project.RECENT_PATH]u8, // the project whose opening failed, which the banner retries
    error_plugin:project.Name, // a plugin from git whose file the failure named, to update and retry
    menu:[project.RECENT_PATH]u8,     // the folder of the row whose right-click menu is open
    removing:Maybe(Projects_Removal),
    sharing:[project.RECENT_PATH]u8,
    next:bool,          // built: this editor starts it when it ends
    next_launcher:bool, // next starts the standalone launcher (--launcher) instead of a project
    started:subprocess.Process, // the editor started on it, which this process waits for once it closes
    starts:bool,
}

// Shows the screen, with the list as the file of the engine has it now.
projects_show :: proc(s:^Session) {
    p:=s.projects
    if p==nil {return}
    if p.play_only && p.view not_in PLAY_ONLY_VIEWS {p.view=.Explore}
    if !p.shown && p.view==.Explore {p.explore_pending=true}
    p.shown,p.scroll=true,0
    kai_team_open(s)
    if p.play_only {return}
    if p.view==.New_Project {p.view=p.back}
    if error:=project.recent_read(s.engine_root,&p.recent);error.code!=.None {notify(s,settings_file_error_text(project.recent_file(s.engine_root,context.temp_allocator),error))}
    home,_:=os.user_home_dir(context.temp_allocator)
    base.text_set(p.home[:],home)
    if p.location_length==0 {projects_location_default(p)}
    projects_rows_read(s)
    _,p.engine_branch=projects_branch(s.engine_root)
    p.template_count=0
    for template in build.templates_list(s.engine_root,context.temp_allocator) {
        if p.template_count==PROJECTS_TEMPLATES {break}
        base.text_set(p.templates[p.template_count][:],template.name)
        p.template_count+=1
    }
}

projects_hide :: proc(s:^Session) {
    p:=s.projects
    if p==nil || p.launcher || projects_opening(p) {return}
    p.shown=false
    if p.view==.New_Project {p.view=p.back}
}

// The list the screen reads: Recent or All, the one Team and New project go back to.
projects_list :: proc(p:^Projects) -> Projects_View {
    return p.view==.Recent || p.view==.All?p.view:p.back
}

// Shows view: the rows are read again when the list changes, and Team opens
// on its team cards.
projects_view_set :: proc(s:^Session,view:Projects_View) {
    p:=s.projects
    if p==nil || p.view==view {return}
    if p.play_only && view not_in PLAY_ONLY_VIEWS {return}
    list:=projects_list(p)
    if p.view==.Team || p.view==.Explore || view==.Team || view==.Explore {p.search_length=0}
    if p.view==.Recent || p.view==.All {p.back=p.view}
    p.view,p.scroll=view,0
    p.advanced=false
    p.explore_pending=view==.Explore
    if projects_list(p)!=list {projects_rows_read(s)}
    if view==.Team || view==.Explore || view==.Settings || view in ACCOUNT_VIEWS {
        kai_team_open(s)
        if view==.Team && s.kai!=nil && s.kai.team!=nil {s.kai.team.screen=Kai_Team_Cards{}}
    }
}

// Forgets what an opening that failed said, and which project it was.
projects_error_clear :: proc(p:^Projects) {
    p.error_length,p.failed_opening[0],p.error_plugin=0,0,{}
    p.error_details=false
}

// Read the list when it opens or switches between Recent and All projects.
// Only visible rows take an image slot.
@(private)
projects_rows_read :: proc(s:^Session) {
    p:=s.projects
    projects_sizes_stop(p)
    Cached_Size :: struct {path:string,bytes:i64}
    cached:=make([dynamic]Cached_Size,0,p.row_count,context.temp_allocator)
    for i in 0..<p.row_count {
        if p.rows[i].has_size {
            append(&cached,{strings.clone(base.text_get(p.rows[i].path[:]),context.temp_allocator),p.rows[i].bytes})
        }
    }
    p.selected=0
    p.row_count=0
    all:=projects_list(p)==.All
    if s.kai!=nil && s.kai.team==nil && s.store.root!="" {kai_team_open(s)}
    region,has_region:=timezone.region_load("local",context.temp_allocator)
    now:=time.now()
    tz:=region if has_region else nil
    kept:=0 // recent projects still on disk, the ones All projects lists
    for i in 0..<project.recent_count(&p.recent) {
        if p.row_count>=PROJECTS_ALL_CAPACITY {break}
        entry:=&p.recent.projects[i]
        folder:=base.text_get(entry.path[:])
        row:=projects_row_fill(s,folder,entry.opened,i,now,tz)
        if !row.missing {kept+=1}
        if all && row.missing {continue}
        p.rows[p.row_count]=row
        p.row_count+=1
    }
    found:=projects_discover(p,s.engine_root,PROJECTS_ALL_CAPACITY-kept)
    p.all_count=kept+len(found)
    p.local_count=p.row_count
    // Both tabs need the same local links to count team repositories without a workspace.
    if all || s.kai!=nil && s.kai.team!=nil && len(s.kai.team.view.repositories)>0 {
        for folder in found {
            if p.local_count==len(p.rows) {break}
            p.rows[p.local_count]=projects_row_fill(s,folder,0,-1,now,tz)
            p.local_count+=1
        }
        if all {p.row_count=p.local_count}
        if all && len(found)>1 {
            slice.sort_by(p.rows[kept:p.row_count],proc(a,b:Projects_Row) -> bool {
                a,b:=a,b
                return strings.to_lower(base.text_get(a.name[:]),context.temp_allocator)<strings.to_lower(base.text_get(b.name[:]),context.temp_allocator)
            })
        }
    }
    // Reuse sizes already measured in this session, and scan any remaining
    // non-Kai folders on a background thread so the launcher never stalls.
    pending:=0
    for i in 0..<p.row_count {
        row:=&p.rows[i]
        if row.missing {continue}
        folder:=base.text_get(row.path[:])
        for &other in p.rows[:p.row_count] {
            if &other==row || other.missing || row.name!=other.name {continue}
            // One folder name distinguishes copies without exposing the full path.
            short:=filepath.base(folder)
            if short==filepath.base(base.text_get(other.path[:])) {
                short=filepath.base(os.dir(folder))
            }
            when_opened:=base.text_get(row.detail[:])
            if when_opened!="" {short=fmt.tprintf("%s   ·   %s",when_opened,short)}
            base.text_set(row.detail[:],short)
            break
        }
        if row.has_size {continue}
        for c in cached {
            if project.path_same(c.path,folder) {
                row.bytes,row.has_size=c.bytes,true
                base.text_set(row.size[:],base.bytes_text(row.bytes))
                break
            }
        }
        if !row.has_size {pending+=1}
    }
    if pending>0 {projects_sizes_start(p)}
}

// Projects on this machine that are not recent, up to limit: those beside the recent ones, in
// ~/Mirai, in the engine and beside it in mirai-projects.
@(private="file")
projects_discover :: proc(p:^Projects,engine_root:string,limit:int) -> []string {
    roots:=make([dynamic]string,context.temp_allocator)
    add_root :: proc(roots:^[dynamic]string,dir:string) {
        if dir=="" || strings.contains(dir,"/.mirai/") || !os.is_dir(dir) {return}
        for existing in roots^ {if project.path_same(existing,dir) {return}}
        append(roots,dir)
    }
    recent_total:=project.recent_count(&p.recent)
    for i in 0..<recent_total {
        folder:=base.text_get(p.recent.projects[i].path[:])
        if slash:=strings.last_index_byte(folder,'/');slash>0 {add_root(&roots,folder[:slash])}
    }
    add_root(&roots,strings.trim_space(string(p.location[:p.location_length])))
    if home:=base.text_get(p.home[:]);home!="" {
        add_root(&roots,project.path(home,"Mirai",allocator=context.temp_allocator))
    }
    if engine_root!="" {
        add_root(&roots,engine_root)
        if slash:=strings.last_index_byte(engine_root,'/');slash>0 {
            add_root(&roots,project.path(engine_root[:slash],"mirai-projects",allocator=context.temp_allocator))
        }
    }
    found:=make([dynamic]string,context.temp_allocator)
    roots_loop: for dir in roots {
        entries,err:=os.read_all_directory_by_path(dir,context.temp_allocator)
        if err!=nil {continue}
        entries_loop: for e in entries {
            if len(found)>=limit {break roots_loop}
            if e.type!=.Directory || len(e.name)==0 || base.name_hidden(e.name) {continue}
            folder:=project.path_absolute(project.path(dir,e.name,allocator=context.temp_allocator),context.temp_allocator)
            if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {continue}
            for i in 0..<recent_total {
                if project.path_same(base.text_get(p.recent.projects[i].path[:]),folder) {continue entries_loop}
            }
            for existing in found {if project.path_same(existing,folder) {continue entries_loop}}
            append(&found,folder)
        }
    }
    return found[:]
}

@(private="file")
projects_row_fill :: proc(s:^Session,folder:string,opened:i64,recent_index:int,now:time.Time,
                          region:^datetime.TZ_Region) -> (row:Projects_Row) {
    base.text_set(row.path[:],folder)
    row.recent_index=recent_index
    name:=folder[strings.last_index_byte(folder,'/')+1:]
    manifest,error:=project.manifest_read(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    row.missing=error.code!=.None && !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    if error.code==.None {
        if declared:=base.text_get(manifest.name[:]);declared!="" {name=declared}
        if manifest.thumbnail[0]!=0 || manifest.start_scene[0]!=0 || manifest.icon[0]!=0 {
            row.thumbnail=thumbnail_key(transmute([]u8)fmt.tprintf("project %s",folder))
            row.thumbnail_slot=-1
        }
    }
    base.text_set(row.name[:],name)
    if !row.missing {
        machine:^remote.Machine
        if s.kai!=nil && s.kai.team!=nil && s.kai.team.status!=.Closed {machine=&s.kai.team.machine}
        state:=ka.project_sync_state(&s.store,machine,folder)
        row.link.repo,row.link.local=state.link.repo,state.link.local
        if machine!=nil && row.link.repo!={} {
            for &r in s.kai.team.view.repositories {
                if r.repo.id==row.link.repo {base.text_set(row.team_name[:],r.owner);break}
            }
        }
        if state.kai!="" && state.link.repo=={} {base.text_set(row.team_name[:],"Local Kai")}
        base.text_set(row.kai[:],state.kai)
        base.text_set(row.branch[:],state.branch)
        row.sync,row.can_push,row.main_here,row.conflicts=state.sync,state.can_push,state.main_here,state.conflicts
        if bytes,sized:=state.size.?;sized {
            row.bytes,row.has_size=bytes,true
            base.text_set(row.size[:],base.bytes_text(row.bytes))
        }
    }
    base.text_set(row.detail[:],projects_when(opened,now,region))
    return
}

// Starts a background scan for non-Kai local projects that still lack a size.
@(private="file")
projects_sizes_start :: proc(p:^Projects) {
    task,err:=new(Projects_Size_Task,runtime.heap_allocator())
    if err!=nil {return}
    for i in 0..<p.row_count {
        if p.rows[i].missing || p.rows[i].has_size || task.count>=PROJECTS_ALL_CAPACITY {continue}
        base.text_set(task.paths[task.count][:],base.text_get(p.rows[i].path[:]))
        task.count+=1
    }
    if task.count==0 {
        free(task,runtime.heap_allocator())
        return
    }
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    task.thread=thread.create_and_start_with_poly_data(task,proc(task:^Projects_Size_Task) {
        defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
        for i in 0..<task.count {
            if sync.atomic_load(&task.stop) {break}
            task.bytes[i]=projects_folder_bytes(base.text_get(task.paths[i][:]),&task.stop)
            if sync.atomic_load(&task.stop) {break}
            sync.atomic_store(&task.done[i],true)
        }
        sync.atomic_store(&task.finished,true)
    },c)
    if task.thread==nil {
        free(task,runtime.heap_allocator())
        return
    }
    p.size_task=task
}

// Copies completed off-thread folder sizes into the matching rows.
@(private="file")
projects_sizes_poll :: proc(p:^Projects) {
    task:=p.size_task
    if task==nil {return}
    for i in 0..<task.count {
        if !sync.atomic_load(&task.done[i]) {continue}
        path:=base.text_get(task.paths[i][:])
        for j in 0..<p.row_count {
            if p.rows[j].has_size {continue}
            if project.path_same(base.text_get(p.rows[j].path[:]),path) {
                p.rows[j].bytes,p.rows[j].has_size=task.bytes[i],true
                base.text_set(p.rows[j].size[:],base.bytes_text(task.bytes[i]))
                break
            }
        }
    }
    if sync.atomic_load(&task.finished) {projects_sizes_stop(p)}
}

// Stops any running off-thread size scan and frees its state.
@(private)
projects_sizes_stop :: proc(p:^Projects) {
    if p==nil || p.size_task==nil {return}
    task:=p.size_task
    sync.atomic_store(&task.stop,true)
    if task.thread!=nil {
        thread.join(task.thread)
        thread.destroy(task.thread)
    }
    free(task,runtime.heap_allocator())
    p.size_task=nil
}

// Content bytes of a local project without Kai, skipping generated/VCS folders,
// freeing scratch per directory so memory stays bounded.
@(private)
projects_folder_bytes :: proc(root:string,stop:^bool=nil) -> (total:i64) {
    STACK_CAP :: 64
    FILES_CAP :: 8192
    stack:[STACK_CAP][project.RECENT_PATH]u8
    depth:=1
    base.text_set(stack[0][:],root)
    seen:=0
    for depth>0 && seen<FILES_CAP {
        if stop!=nil && sync.atomic_load(stop) {return}
        depth-=1
        dir:=base.text_get(stack[depth][:])
        entries,err:=os.read_all_directory_by_path(dir,context.temp_allocator)
        if err==nil {
            for e in entries {
                if stop!=nil && sync.atomic_load(stop) {break}
                seen+=1
                if seen>=FILES_CAP {break}
                if e.name==".mirai" || e.name==vcs.STATE_FOLDER || e.name==".git" || e.name=="bin" || e.name=="node_modules" {continue}
                if e.type==.Directory {
                    if depth<STACK_CAP {
                        base.text_set(stack[depth][:],e.fullpath)
                        depth+=1
                    }
                } else if e.type==.Regular {
                    total+=e.size
                }
            }
        }
        free_all(context.temp_allocator)
    }
    return
}

// The branch checked out in the repository a folder is in, read from its
// .git without running git: the project or a folder above it, as the demo
// inside the engine.
@(private)
projects_branch :: proc(folder:string) -> (repository:bool,branch:[64]u8) {
    git,holder:="",folder
    for {
        candidate:=project.path(holder,".git",allocator=context.temp_allocator)
        if os.exists(candidate) {git=candidate;break}
        slash:=strings.last_index_byte(holder,'/')
        if slash<=0 {break}
        holder=holder[:slash]
    }
    if git=="" {return}
    head:=project.path(git,"HEAD",allocator=context.temp_allocator)
    // A worktree: .git is a file that names its folder in the repository.
    if os.is_file(git) {
        data,error:=os.read_entire_file(git,context.temp_allocator)
        if error!=nil {return}
        text:=strings.trim_space(string(data))
        if !strings.has_prefix(text,"gitdir:") {return}
        dir:=strings.trim_space(text[len("gitdir:"):])
        if !os.is_absolute_path(dir) {dir=project.path(holder,dir,allocator=context.temp_allocator)}
        head=project.path(dir,"HEAD",allocator=context.temp_allocator)
    } else if !os.is_dir(git) {return}
    repository=true
    data,error:=os.read_entire_file(head,context.temp_allocator)
    if error!=nil {return}
    text:=strings.trim_space(string(data))
    if strings.has_prefix(text,"ref: refs/heads/") {base.text_set(branch[:],text[len("ref: refs/heads/"):])}
    return
}

// Relative time today, then Yesterday, date and year for older projects.
@(private)
projects_when :: proc(opened:i64,now:time.Time,region:^datetime.TZ_Region) -> string {
    if opened<=0 {return ""}
    local :: proc(t:time.Time,region:^datetime.TZ_Region) -> datetime.DateTime {
        moment,_:=time.time_to_datetime(t)
        if region!=nil {
            if converted,ok:=timezone.datetime_to_tz(moment,region);ok {moment=converted}
        }
        return moment
    }
    then,today:=local(time.unix(0,opened),region),local(now,region)
    days_then,_:=datetime.date_to_ordinal(then.date)
    days_today,_:=datetime.date_to_ordinal(today.date)
    months:=[12]string{"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"}
    month:=months[clamp(int(then.month)-1,0,11)]
    switch {
    case days_today==days_then:
        minutes:=(time.to_unix_nanoseconds(now)-opened)/i64(time.Minute)
        if minutes<1 {return "Just now"}
        if minutes<60 {return fmt.tprintf("%d min ago",minutes)}
        if minutes<120 {return "1 hour ago"}
        return fmt.tprintf("%d hours ago",minutes/60)
    case days_today==days_then+1: return "Yesterday"
    case then.year==today.year:   return fmt.tprintf("%s %d",month,then.day)
    }
    return fmt.tprintf("%s %d, %d",month,then.day,then.year)
}

// A project the editor opened goes first in the list of the machine.
// Temporary session copies under .mirai/tmp/ are skipped.
projects_remember :: proc(s:^Session) {
    projects_remember_folder(s,s.project_root)
}

@(private)
projects_remember_folder :: proc(s:^Session,folder:string) {
    if folder=="" || projects_is_temporary(folder) || !machine_kept(s) {return}
    recent:project.Recent_Projects
    if project.recent_read(s.engine_root,&recent).code!=.None {return}
    project.recent_add(&recent,folder,time.to_unix_nanoseconds(time.now()))
    if error:=project.recent_write(s.engine_root,&recent);error.code!=.None {log.warnf("%s could not be written",project.recent_file(s.engine_root,context.temp_allocator))}
}

@(private)
projects_is_temporary :: proc(folder:string) -> bool {
    return strings.contains(folder,"/.mirai/tmp/") || strings.contains(folder,"\\.mirai\\tmp\\")
}

@(private)
projects_recent_save :: proc(s:^Session) {
    p:=s.projects
    if !machine_kept(s) {return}
    if error:=project.recent_write(s.engine_root,&p.recent);error.code!=.None {notify(s,fmt.tprintf("%s could not be written",project.recent_file(s.engine_root,context.temp_allocator)))}
}

// Builds the editor library of a project and starts the editor on it; first
// the steps given and the checkouts of its plugins from git, when it has some
// missing or at another commit.
projects_open :: proc(s:^Session,folder:string,steps:[]install.Step={}) -> string {
    p:=s.projects
    if p==nil {return "The editor has no projects screen"}
    if projects_opening(p) || p.next {return "A project is being opened"}
    if s.engine_root=="" {return "Mirai can't find its installation. Restart Mirai and try again."}
    absolute:=project.path_absolute(folder,context.temp_allocator)
    if !p.launcher && s.has_project && project.path_same(absolute,s.project_root) {
        projects_hide(s)
        return ""
    }
    if !os.is_file(project.path(absolute,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        return "Choose the project folder that contains project.mirai."
    }
    base.text_set(p.opening[:],absolute)
    projects_error_clear(p)
    p.cancelling=false
    if len(steps)>0 || install.sync_needed(absolute) {
        all:=make([dynamic]install.Step,context.temp_allocator)
        append(&all,..steps)
        append(&all,install.Step{kind=.Sync})
        p.install=install.job_start(absolute,s.engine_root,all[:])
        return ""
    }
    return projects_build_start(s)
}

// Adds text to the error of the opening on a line of its own: what its plugins
// from git said when they could not be installed stays when its build then fails.
@(private)
projects_error_add :: proc(p:^Projects,text:string) {
    if p.error_length>0 && p.error_length<len(p.error) {
        p.error[p.error_length]='\n'
        p.error_length+=1
    }
    p.error_length+=copy(p.error[p.error_length:],text)
}

// A project is being opened: its plugins installing or its build thread running.
projects_opening :: proc(p:^Projects) -> bool {return p.run!=nil || p.install!=nil}

// Starts the project's build, refresh and shaders on a background thread.
@(private)
projects_build_start :: proc(s:^Session) -> string {
    p:=s.projects
    absolute:=base.text_get(p.opening[:])
    r:=build_run_spawn(absolute,s.engine_root,engine_folder_here(s),s.store.root,"","",nil,.Build,.Editor,0)
    if r==nil {
        text:="Mirai couldn't start opening this project. Try again."
        projects_error_add(p,text)
        notify(s,text)
        return text
    }
    p.run=r
    log.infof("building %s to open it",absolute)
    return ""
}

@(private)
project_open_error_text :: proc(error:project.Error) -> string {
    #partial switch error.code {
    case .Text: return fmt.tprintf("its manifest has %s at line %d",error.detail,error.line)
    }
    return fmt.tprintf("%v",error.code)
}

// Follows the build of the project being opened; between frames.
projects_poll :: proc(s:^Session) {
    p:=s.projects
    if p==nil {return}
    projects_sizes_poll(p)
    // A plugin that could not be installed is said; the project opens without it.
    if p.install!=nil && install.job_poll(p.install) {
        ok,message:=p.install.ok,strings.clone(p.install.message,context.temp_allocator)
        install.job_destroy(p.install)
        p.install=nil
        if p.cancelling {
            p.cancelling=false
            return
        }
        if !ok {
            p.error_length=copy(p.error[:],message)
            log.errorf("the plugins of %s: %s",base.text_get(p.opening[:]),message)
            notify(s,"Some plugins could not be installed")
        } else if message!="" {
            log.info(message)
        }
        projects_build_start(s)
    }
    if p.run==nil || !build_run_poll(p.run) {return}
    r:=p.run
    p.run=nil
    defer build_run_destroy(r)
    if p.cancelling {
        p.cancelling=false
        return
    }
    if !r.opened {
        text:=r.open_error if r.open_error!="" else fmt.tprintf("%s could not be opened",base.text_get(p.opening[:]))
        projects_error_add(p,text)
        projects_open_failed(s)
        return
    }
    if r.job==nil {return}
    first_diag :: proc(diags:[]$T,fallback:string) -> string {
        for d in diags {if d.severity==.Error {return fmt.tprintf("%s(%d:%d) %s",d.file,d.line,d.column,d.message)}}
        return fallback
    }
    if result:=&r.job.result;result.status==.Failed {
        text:=first_diag(result.diagnostics,result.text)
        if text=="" {text=fmt.tprintf("The build failed: %v",result.failure)}
        projects_error_add(p,text); projects_open_failed(s)
        log.errorf("%s could not be built: %s",base.text_get(p.opening[:]),text)
        return
    }
    // An editor without its shaders draws nothing right: the project stays closed and says why.
    if r.shaders!=nil && r.shaders.result.status==.Failed {
        why:=first_diag(r.shaders.result.diagnostics,r.shaders.result.message)
        text:=fmt.tprintf("The shaders of the project could not be built: %s",why if why!="" else "the generation failed")
        projects_error_add(p,text); projects_open_failed(s)
        log.errorf("%s: %s",base.text_get(p.opening[:]),text)
        return
    }
    if p.launcher {
        if projects_start(s) {s.quit=true}
        return
    }
    // The editor of a project ends as the others do.
    p.next,p.shown=true,false
    quit_request(s)
}

// The project being opened failed to build, refresh its assets or build its
// shaders: the banner offers to retry it, after updating a git plugin the
// error named, or cleaning its build cache.
@(private)
projects_open_failed :: proc(s:^Session) {
    p:=s.projects
    folder:=base.text_get(p.opening[:])
    base.text_set(p.failed_opening[:],folder)
    p.error_plugin={}
    if name:=projects_error_plugin(folder,string(p.error[:p.error_length]));name!="" {base.text_set(p.error_plugin[:],name)}
}

// Starts the editor on the project built. False when it could not.
projects_start :: proc(s:^Session) -> bool {
    p:=s.projects
    exe:=s.program
    if exe=="" {
        notify(s,"The editor program could not be found")
        return false
    }
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,exe,"--project",base.text_get(p.opening[:]))
    if p.next_launcher {
        append(&command,"--launcher")
    } else if p.launcher {
        append(&command,"--from-launcher")
    }
    for arg in s.args {append(&command,arg)}
    turn:=gpu_turn_pass(s,&command)
    preferences_save(s)
    started,error:=subprocess.start({command=command[:],stdin=os.stdin,stdout=os.stdout,stderr=os.stderr},inherit=turn)
    if error!=nil {
        log.errorf("%s could not be started: %v",exe,error)
        notify(s,"The editor could not be started on the project")
        return false
    }
    p.started=started
    p.starts=true
    log.infof("opening %s",base.text_get(p.opening[:]))
    return true
}

// The launcher an editor came from (--from-launcher), which a Cancel of the
// shaders it starts with opens again before it ends (host.App_Desc.on_pipelines_cancel).
@(private)
Launcher_Return :: struct {
    program,template:string,
    args:[]string, // the options it passes on (options_passed)
}

@(private)
launcher_return :: proc(user:rawptr) {
    back:=(^Launcher_Return)(user)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,back.program,"--project",back.template,"--launcher")
    append(&command,..back.args)
    if _,error:=subprocess.detached({command=command[:],stdin=os.stdin,stdout=os.stdout,stderr=os.stderr});error!=nil {
        log.errorf("the launcher could not be started again with %s: %v",back.program,error)
    }
}

// Closes the open project (through the normal quit confirmation if needed) and
// opens the standalone launcher window.
projects_return_to_launcher :: proc(s:^Session) {
    p:=s.projects
    if p==nil || p.launcher || projects_opening(p) || s.engine_root=="" {return}
    template:=build.template_folder(s.engine_root,allocator=context.temp_allocator)
    if !os.is_dir(template) {
        notify(s,"The launcher template could not be found")
        return
    }
    base.text_set(p.opening[:],template)
    p.next,p.next_launcher,p.shown=true,true,false
    quit_request(s)
}

// As the editor ends after asking: the project built waits to be started.
// False when it could not be, and the editor goes on.
projects_next_start :: proc(s:^Session) -> bool {
    p:=s.projects
    if p==nil || !p.next {return true}
    p.next=false
    defer p.next_launcher=false
    return projects_start(s)
}

// A quit that was cancelled leaves the project built unopened.
projects_next_cancel :: proc(s:^Session) {
    if p:=s.projects;p!=nil {p.next,p.next_launcher=false,false}
}

// Asks the opening build to stop without blocking a frame.
@(private)
projects_cancel_request :: proc(s:^Session) {
    p:=s.projects
    if p==nil || !projects_opening(p) {return}
    p.cancelling=true
    build_run_cancel(p.run)
    if p.run!=nil && build_run_poll(p.run) {
        build_run_destroy(p.run)
        p.run=nil
        if p.install==nil {p.cancelling=false}
    }
}

// Stops the build of a project being opened and waits for its threads: when the editor ends.
projects_cancel :: proc(s:^Session) {
    p:=s.projects
    if p==nil {return}
    projects_sizes_stop(p)
    build_run_destroy(p.run)
    // Waits for the git it runs: a clone ends on its own.
    install.job_destroy(p.install)
    p.run,p.install,p.cancelling=nil,nil,false
}

// Creates a project from the dialog and opens it.
@(private)
projects_create :: proc(s:^Session) -> string {
    p:=s.projects
    folder,message:=projects_make(s)
    if message!="" {return message}
    p.view=p.back
    steps:=make([dynamic]install.Step,context.temp_allocator)
    if catalog:=s.plugins_git.catalog;catalog!=nil {
        for i in 0..<project.catalog_count(catalog) {
            if !p.picked[i] || projects_plugin_find(p,catalog.plugins[i].name)>=0 {continue}
            append(&steps,install.Step{kind=.Install,text=base.text_get(catalog.plugins[i].name[:])})
        }
    }
    for i in 0..<p.link_count {
        if p.links_on[i] {append(&steps,install.Step{kind=.Add,text=base.text_get(p.links[i][:])})}
    }
    return projects_open(s,folder,steps[:])
}

// Makes the folder of the project the dialog describes, from its template, and
// its Kai workspace when Version control is checked: the folder, or why not.
@(private)
projects_make :: proc(s:^Session) -> (folder,message:string) {
    p:=s.projects
    name:=strings.trim_space(string(p.name[:p.name_length]))
    location:=strings.trim_space(string(p.location[:p.location_length]))
    if name=="" {return "","Give the project a name"}
    if strings.contains_any(name,"/\\:*?\"<>|") {
        return "","Remove these characters from the project name  / \\ : * ? \" < > |"
    }
    if location=="" {return "","Choose a project location"}
    if p.template<0 || p.template>=p.template_count {return "","Choose a template"}
    if p.kai && s.store.root=="" {
        return "","Version control is unavailable. Turn it off to create a local project."
    }
    folder=project.path(location,name,allocator=context.temp_allocator)
    if p.kai {
        if above:=ka.workspace_over(project.path_absolute(folder,context.temp_allocator));above!="" {
            return "",fmt.tprintf("That location is inside the Kai workspace at %s. Choose another location.",above)
        }
    }
    template:=build.template_folder(s.engine_root,base.text_get(p.templates[p.template][:]),context.temp_allocator)
    selected:^[project.MAX_PLUGINS]project.Name
    opened:project.Project
    if len(p.plugins)>0 {
        error:project.Error
        opened,error=project.open(template,s.engine_root,context.temp_allocator)
        if error.code!=.None {return "",project.error_text(template,error,context.temp_allocator)}
        opened.manifest.plugins,message=projects_plugins_named(p,opened.manifest.plugins[:])
        if message!="" {return "",message}
        if message=project_plugins_check(&opened,&opened.manifest);message!="" {return "",message}
        selected=&opened.manifest.plugins
    }
    switch build.project_create(template,folder,name,selected) {
    case .None:
    case .Template_Missing: return "","This template is incomplete. Choose another template."
    case .Folder_Not_Empty: return "","That folder is in use. Choose another name or location."
    case .Copy_Failed:      return "","Can't write to this folder. Choose a different location."
    case .Manifest_Failed:  return "","Couldn't save project settings. Check the name and location."
    }
    if p.kai {
        // Its files are the first commit of a Kai workspace of its own.
        k:=new(ka.Project,context.temp_allocator)
        if k==nil {return "","No memory for the Kai workspace of the project"}
        if e:=ka.project_create(k,project.path_absolute(folder,context.temp_allocator),&s.store);e!=.None {
            return "",fmt.tprintf("The project was made in %s, but its Kai workspace was not: %s",folder,ka.error_said(e))
        }
        ka.project_close(k)
    }
    return folder,""
}

// Start with the default template and its plugins.
@(private)
projects_new_start :: proc(s:^Session) {
    p:=s.projects
    projects_view_set(s,.New_Project)
    p.name_length=copy(p.name[:],"Untitled")
    p.template=0
    p.kai,p.plugins_open=true,false
    p.picked,p.link_count,p.plugins_scroll={},0,0
    for i in 0..<p.template_count {
        if base.text_get(p.templates[i][:])==build.TEMPLATE_DEFAULT {p.template=i}
    }
    projects_new_template(s,p.template)
    projects_location_default(p)
}

// Where a new or pulled project goes: next to the last project, or in a folder Mirai of the
// home of the user.
@(private)
projects_location_default :: proc(p:^Projects) {
    location:=""
    if project.recent_count(&p.recent)>0 {
        last:=base.text_get(p.recent.projects[0].path[:])
        if slash:=strings.last_index_byte(last,'/');slash>0 {location=last[:slash]}
    } else if home,error:=os.user_home_dir(context.temp_allocator);error==nil {
        location=project.path(home,"Mirai",allocator=context.temp_allocator)
    }
    p.location_length=copy(p.location[:],location)
}

// Answers of the folder dialogs of the screen.
@(private)
projects_dialogs_answer :: proc(s:^Session) {
    p:=s.projects
    if p==nil || s.app==nil || s.app.platform==nil {return}
    answer:=platform.dialog_result(s.app.platform)
    if answer.state!=.Accepted {return}
    switch answer.tag {
    case DIALOG_PROJECT_FOLDER:
        if message:=projects_open(s,answer.path);message!="" {notify(s,message)}
    case DIALOG_PROJECT_LOCATION:
        p.location_length=copy(p.location[:],answer.path)
    }
}


// The launcher and the editor's project picker share the same navigation and pages.
projects_build :: proc(s:^Session) {
    p:=s.projects
    g:=s.gui
    ctx:=g.ctx
    projects_dialogs_answer(s)
    if ui.box(ctx,{id=shell_id(g,"projects_screen"),width=ui.fixed(ctx.size.x),height=ui.fixed(ctx.size.y),fill=LAUNCHER_PANEL,float={to=.Surface},block=true}) {
        projects_body(s,false)
    }
    if !s.headless && platform.WINDOW_CONTROLS==.Right {
        if ui.box(ctx,{width=ui.FIT,height=ui.fixed(ui.metric(ctx,"bar_height")),float={to=.Surface,anchor=.Top_Right,pivot=.Top_Right,layer=ui.LAYER_BAR}}) {window_controls(s)}
    }
    if projects_opening(p) && (p.view!=.Recent && p.view!=.All || projects_opening_row(p)<0) {
        projects_loading_build(s)
    }
    projects_remove_build(s)
    projects_share_build(s)
    explore_uninstall_build(s)
    modal_build(s)
    toast_build(s)
    window_outline(s)
}

// The same screen over an open project: a dialog that Escape, its cross or a press outside closes.
projects_popup_build :: proc(s:^Session) {
    p:=s.projects
    g:=s.gui
    ctx:=g.ctx
    projects_dialogs_answer(s)
    if projects_opening(p) {
        projects_loading_build(s)
        return
    }
    closed:=false
    defer if closed {projects_hide(s)}
    if ui.modal(ctx,shell_id(g,"projects"),{width=f32(PROJECTS_WINDOW.x),padding=-1,close=&closed,own_cross=true,fill=LAUNCHER_PANEL}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(min(f32(PROJECTS_WINDOW.y),ctx.size.y-2*ui.metric(ctx,"margin")))}) {
            projects_body(s,true)
        }
    }
    projects_remove_build(s)
    projects_share_build(s)
    explore_uninstall_build(s)
}

@(private) projects_compact :: proc(ctx:^ui.Context) -> bool {return ctx.size.x<760}
@(private) projects_sidebar :: proc(ctx:^ui.Context) -> f32 {return projects_compact(ctx)?64:PROJECTS_SIDEBAR}

@(private)
projects_nav :: proc(s:^Session,view:Projects_View,id,label:string,icon:ui.Icon) {
    p,ctx:=s.projects,s.gui.ctx
    active:=p.view==view || view==.Recent && (p.view==.All || p.view==.New_Project)
    compact:=projects_compact(ctx)
    chosen :: ui.Color{0xe8,0xe3,0xff,255}
    key:=ui.id(ctx,id)
    disabled:=projects_opening(p) || p.next
    states:=ui.widget_states(ctx,key,active,disabled)
    look:=ui.Node_Style{radius=ui.padding_all(7)}
    if active {look.fill=ui.tone(ctx,"accent_soft")}
    if .Hovered in states {look.fill=LAUNCHER_FIELD}
    if .Focused in states {look.stroke,look.stroke_width=ui.tone(ctx,"focus"),1}
    tone:=active?chosen:LAUNCHER_DIM
    if disabled {tone=ui.color_faded(tone)}
    layout:=ui.Layout{width=ui.GROW,height=ui.fixed(37),align_y=.Center,gap=11}
    if compact {layout.align_x=.Center} else {layout.padding={11,0,11,0}}
    it:=ui.button_begin(ctx,key,{tip=compact?label:"",look=&look,layout=&layout,
        holds=true,disabled=disabled})
    if icon==.Grid {
        if ui.box(ctx,{width=ui.fixed(18),height=ui.fixed(18),direction=.Grid,
           columns=2,padding=ui.padding_all(2),gap=3}) {
            for _ in 0..<4 {
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(5.5),stroke=tone,stroke_width=1.25,radius=1}) {}
            }
        }
    } else {ui.icon(ctx,icon,tone,18)}
    if !compact {
        color:=active?chosen:LAUNCHER_BODY
        ui.label(ctx,label,14,disabled?ui.color_faded(color):color,
                 font=active?ui.FONT_MEDIUM:ui.FONT_REGULAR)
    }
    if view==.Friends && s.kai!=nil && s.kai.team!=nil && account_signed_in(s.kai.team) {
        if count:=s.kai.team.account.view.labels.notices.friends;count>0 {
            if !compact {ui.spacer(ctx)}
            badge:=ui.id(ctx,"pending",int(view))
            if ai_pointer_on(ctx,badge) {ui.tooltip(ctx,"Friend requests and match invitations")}
            corner:=ui.Float{to=.Parent,anchor=.Top_Right,pivot=.Top_Right,offset={5,-5}} if compact else {}
            if ui.box(ctx,{id=badge,track=true,width=ui.FIT,height=ui.fixed(17),float=corner,padding={5,0,5,0},align_y=.Center,fill=ui.tone(ctx,"accent"),radius=9}) {
                ui.label(ctx,count>99?"99+":launcher_count_text(count),11,ui.tone(ctx,"on_accent"),font=ui.FONT_SEMIBOLD)
            }
        }
    }
    ui.button_end(ctx)
    if it.clicked {projects_view_set(s,view==.Recent?projects_list(p):view)}
}

@(private)
projects_body :: proc(s:^Session,popup:bool) {
    p:=s.projects
    ctx:=s.gui.ctx
    top:=f32(21)
    if !popup && platform.WINDOW_CONTROLS==.Right {top=ui.metric(ctx,"bar_height")}
    compact:=projects_compact(ctx)
    corners:=[4]f32{ui.metric(ctx,"radius_panel"),0,0,ui.metric(ctx,"radius_panel")} if popup else {}
    if ui.box(ctx,{width=ui.fixed(projects_sidebar(ctx)),height=ui.GROW,direction=.Column,
       padding={10,38,10,15},gap=3,fill=LAUNCHER_WELL,corners=corners}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(40),gap=10,padding={compact?8:7,0,0,0},align_y=.Center}) {
            ui.icon(ctx,ui.icon_user(u8(User_Icon.Mirai)),MARK_ARM,28)
            if !compact {
                ui.canvas(ctx,ui.id(ctx,"projects_wordmark"),ui.fixed(77),
                          ui.fixed(14),{name=u64(User_Icon.Wordmark)})
            }
        }
        ui.spacer(ctx,0,14)
        if !p.play_only {
            projects_nav(s,.Recent,"projects_home","Projects",.Grid)
            projects_nav(s,.Team,"projects_team","Teams",ui.icon_user(u8(User_Icon.Teams)))
        }
        projects_nav(s,.Explore,"projects_explore","Explore",ui.icon_user(u8(User_Icon.Compass)))
        projects_nav(s,.Friends,"projects_friends","Friends",ui.icon_user(u8(User_Icon.Users)))
        ui.spacer(ctx)
        if popup && !p.launcher {
            if ui.button(ctx,ui.id(ctx,"projects_return_launcher"),{
               label=compact?"":"Launcher",tip="Return to launcher",
               icon=ui.icon_user(u8(User_Icon.Back)),variant="ghost",width=-1,height=32,
               disabled=projects_opening(p) || p.next || s.engine_root==""}).clicked {
                projects_return_to_launcher(s)
            }
        }
        projects_nav(s,.Settings,"projects_settings","Settings",ui.icon_user(u8(User_Icon.Gear)))
        projects_nav(s,.Account,"projects_account","Account",ui.icon_user(u8(User_Icon.Account)))
    }
    if ui.box(ctx,{width=ui.fixed(1),height=ui.GROW,fill=LAUNCHER_LINE}) {}
    if s.kai!=nil && s.kai.team!=nil {
        if s.kai.team.recovery.length>0 {account_recovery_build(s,s.kai.team)}
    }
    // Buttons can start above the bottom of the native drag region.
    page:=ui.id(ctx,"launcher_page")
    if !popup {named_add(s.gui,page)}
    if ui.box(ctx,{width=ui.GROW,height=ui.GROW,
       padding={PROJECTS_INSET,top,PROJECTS_INSET,16}}) {
        ui.box_begin(ctx,{id=page,track=true,width=ui.GROW,height=ui.GROW,direction=.Column,gap=12})
        defer ui.box_end(ctx,{})
        if p.view==.New_Project {projects_new_build(s)} else {projects_content(s,popup)}
    }
}

@(private)
projects_settings :: proc(s:^Session) {
    ctx,p:=s.gui.ctx,s.projects
    if ui.scroll_area(ctx,ui.id(ctx,"projects_preferences"),&p.scroll,
       {width=ui.GROW,height=ui.GROW,direction=.Column,gap=12}) {
        if !p.play_only {
            launcher_section_head(ctx,"Projects")
            if launcher_checkbox_row(ctx,ui.id(ctx,"projects_open_last"),&p.recent.open_last,
                                     "Open the last project at startup") {projects_recent_save(s)}
        }
        if s.kai!=nil && s.kai.team!=nil {
            if !p.play_only {projects_location_build(s)}
            if account_signed_in(s.kai.team) {
                a:=&s.kai.team.account
                presence:=a.view.me.presence_opt_in
                launcher_section_head(ctx,"Friends")
                if launcher_checkbox_row(ctx,ui.id(ctx,"presence"),&presence,"Show when I'm online",
                                         disabled=a.task!=nil) {
                    kai_ask(s,"account.profile",`{{"presence":%s}}`,kai_quote(presence?"on":"off"))
                }
            }
        }
        if !p.play_only || s.kai!=nil && s.kai.team!=nil && account_signed_in(s.kai.team) {
            launcher_divider(ctx)
        }
        if ui.button(ctx,ui.id(ctx,"projects_advanced"),{label="Advanced",
           icon=p.advanced?.Chevron_Down:.Chevron_Right,icon_size=13,
           height=34,padding=1,variant="ghost"}).clicked {p.advanced=!p.advanced}
        if !p.advanced {return}
        if s.kai!=nil && s.kai.team!=nil {
            if launcher_form(ctx,LAUNCHER_FIELD_PATH) {
                t:=s.kai.team
                f:=&t.fields
                launcher_field(ctx,"account_server",f.server[:],&f.server_length,"Kai server",
                               hint="host:port#key",width=LAUNCHER_FIELD_PATH)
                if t.view.default_server!="" && account_server(t)!=t.view.default_server &&
                   kai_action(ctx,"default_server","Use default server","field","") {
                    f.server_length=copy(f.server[:],t.view.default_server)
                    f.operator,f.operator_length={},0
                }
            }
        }
        if !p.play_only {
            if branch:=base.text_get(p.engine_branch[:]);branch!="" {
                kai_line(ctx,fmt.tprintf("Engine branch  %s",branch))
            }
        }
    }
}

@(private)
projects_refresh_cooling :: proc(p:^Projects) -> bool {
    return p.refreshed_at!={} && time.tick_since(p.refreshed_at)<PROJECTS_REFRESH_COOLDOWN
}

@(private)
projects_find :: proc(p:^Projects,folder:string) -> int {
    for &row,i in p.rows[:p.row_count] {
        if project.path_same(base.text_get(row.path[:]),folder) {return i}
    }
    return -1
}

@(private)
projects_title :: proc(p:^Projects,folder:string) -> string {
    if i:=projects_find(p,folder);i>=0 {return base.text_get(p.rows[i].name[:])}
    return filepath.base(folder)
}

@(private)
projects_matches :: proc(row:^Projects_Row,needle:string) -> bool {
    return needle=="" || base.contains_fold(base.text_get(row.name[:]),needle) ||
           base.contains_fold(base.text_get(row.team_name[:]),needle) ||
           base.contains_fold(base.text_get(row.path[:]),needle)
}

// A filtered-out row still needs the progress dialog and its Cancel button.
@(private)
projects_opening_row :: proc(p:^Projects) -> int {
    if !projects_opening(p) {return -1}
    i:=projects_find(p,base.text_get(p.opening[:]))
    needle:=strings.trim_space(string(p.search[:p.search_length]))
    return i>=0 && projects_matches(&p.rows[i],needle)?i:-1
}

// What the opening of a project is doing, as its row says it.
@(private)
projects_doing :: proc(p:^Projects) -> string {
    if p.cancelling {return "Cancelling"}
    if p.install!=nil {return "Installing plugins"}
    if p.run!=nil {
        switch build_run_stage(p.run) {
        case .Preparing: return "Preparing project"
        case .Building:  return "Preparing editor"
        case .Shaders:   return "Preparing graphics"
        }
    }
    return "Opening project"
}

// A folder under the home of the user, from ~.
@(private)
projects_path_shown :: proc(p:^Projects,folder:string) -> string {
    home:=base.text_get(p.home[:])
    if home!="" && strings.has_prefix(folder,home) && (len(folder)==len(home) || folder[len(home)]=='/') {
        return fmt.tprintf("~%s",folder[len(home):])
    }
    return folder
}

// The current page and its actions beside the navigation rail.
@(private)
projects_content :: proc(s:^Session,popup:bool) {
    p,g:=s.projects,s.gui
    ctx:=g.ctx
    busy:=projects_opening(p) || p.next
    typing:=ctx.edit.id!=0
    open:=false
    if p.view==.Account && s.kai!=nil && s.kai.team!=nil && !account_signed_in(s.kai.team) {
        game_transfer_build(s,s.kai.team.account.task)
        if popup {
            if ui.box(ctx,{width=ui.FIT,height=ui.FIT,
               float={to=.Parent,anchor=.Top_Right,pivot=.Top_Right}}) {
                if launcher_icon_button(ctx,ui.id(ctx,"projects_close"),.Cross,
                   "Close",size=28).clicked {projects_hide(s)}
            }
        }
        account_page(s)
        return
    }
    list:=p.view==.Recent || p.view==.All
    titles:=[Projects_View]string{.Recent="Projects",.All="Projects",.Team="Teams",
        .Explore="Explore",.Friends="Friends",.Settings="Settings",
        .Account="Account",.New_Project="New project"}
    detail:=false
    if p.view==.Team && s.kai!=nil && s.kai.team!=nil {
        _,detail=s.kai.team.screen.(Kai_Team_Entry)
    }
    if detail {
        projects_team_build(s,projects_content_width(s,popup))
        projects_error_build(s)
        return
    }
    if launcher_header(ctx,titles[p.view]) {
        if list {
            if launcher_button(ctx,ui.id(ctx,"projects_folder"),{label="Open folder",icon=ui.icon_user(u8(User_Icon.Folder_Outline)),variant="field",height=34,disabled=busy}).clicked {
                if !platform.dialog_show(s.app.platform,{kind=.Open_Folder,tag=DIALOG_PROJECT_FOLDER}) {notify(s,"A file dialog is already open")}
            }
            if launcher_button(ctx,ui.id(ctx,"projects_new"),{label="New project",icon=.Plus,variant="accent",height=34,disabled=busy || p.template_count==0}).clicked {
                projects_new_start(s)
                return
            }
        } else if p.view==.Team && s.kai!=nil && s.kai.team!=nil && len(s.kai.team.view.teams)>0 {
            kai_team_launcher_actions(s)
        } else if p.view==.Explore {
            result:=launcher_search(ctx,ui.id(ctx,"explore_search"),p.search[:],
                                     &p.search_length,"Search games")
            if result.changed {p.scroll=0}
            if result.cancelled {p.search_length,p.scroll=0,0}
            loading:=p.explore_pending || s.kai!=nil && s.kai.team!=nil && s.kai.team.account.task!=nil
            if launcher_icon_button(ctx,ui.id(ctx,"explore_refresh"),.Refresh,"Refresh public games",disabled=busy || loading).clicked {p.explore_pending=true}
        } else if p.view in ACCOUNT_VIEWS && s.kai!=nil && s.kai.team!=nil && s.kai.team.status==.Open {
            a:=&s.kai.team.account
            if p.view==.Friends {
                match_paste(s,s.kai.team)
                if account_signed_in(s.kai.team) && launcher_button(ctx,ui.id(ctx,"add_friend"),{label="Add friend",icon=.Plus,variant="accent",height=34}).clicked {
                    a.add_friend,p.scroll=!a.add_friend,{}
                }
            }
            if account_signed_in(s.kai.team) && launcher_icon_button(ctx,ui.id(ctx,"account_refresh"),.Refresh,"Refresh account and invitations",disabled=a.task!=nil).clicked {a.refresh=true}
        }
        if popup && launcher_icon_button(ctx,ui.id(ctx,"projects_close"),.Cross,"Close",size=28).clicked {projects_hide(s)}
    }
    if s.kai!=nil && s.kai.team!=nil {game_transfer_build(s,s.kai.team.account.task)}
    if p.view==.Settings {projects_settings(s);return}
    if p.view in ACCOUNT_VIEWS {account_page(s);return}
    if p.view==.All {kai_team_open(s)}
    teams:=p.view==.Team && s.kai!=nil && s.kai.team!=nil && len(s.kai.team.view.teams)>0
    if list || teams {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(list?38:32),gap=8,
           padding={0,0,0,list?2:0},align_y=.Center}) {
            search:=ui.id(ctx,"projects_search")
            named_add(g,search)
            compact:=list && projects_content_width(s,popup)<570
            input:=&ctx.input
            // Seed the query on the frame typing opens search, keeping the caret at the end.
            type_in:=!busy && !typing && ctx.edit_request==0 && ctx.popup.count==0 && !ctx.modal_open && g.modal==.None && input.pressed=={} && input.modifiers&{.Alt,.Primary}=={} && input.text_count>0
            if type_in {
                p.search_length=copy(p.search[:],input.text[:input.text_count])
                p.selected,p.scroll=0,{}
                ui.edit_request(ctx,search)
            } else if !busy && !typing && ctx.popup.count==0 && !ctx.modal_open && g.modal==.None && .Primary in input.modifiers && s.app!=nil && s.app.platform!=nil && .F in platform.input_frame(s.app.platform).keys_pressed {
                ui.edit_request(ctx,search)
            }
            expanded:=ctx.edit.id==search || ctx.edit_request==search || p.search_length>0
            if list {
                if ui.box(ctx,{width=ui.FIT,height=ui.GROW,gap=21,align_y=.Center}) {
                    if launcher_tab(ctx,ui.id(ctx,"projects_tab_recent"),"Recent",p.view==.Recent,
                       disabled=busy) {projects_view_set(s,.Recent)}
                    if launcher_tab(ctx,ui.id(ctx,"projects_tab_all"),compact?"All":"All projects",
                       p.view==.All,p.all_count+projects_unpulled_count(s),busy) {
                        projects_view_set(s,.All)
                    }
                }
                ui.spacer(ctx)
            }
            if compact && !expanded {
                if launcher_icon_button(ctx,search,ui.icon_user(u8(User_Icon.Search)),"Search projects",disabled=busy).clicked {ui.edit_request(ctx,search)}
            } else {
                result:=launcher_search(ctx,search,p.search[:],&p.search_length,
                    teams?"Search teams":compact?"Search":"Search projects",type_in,
                    compact?LAUNCHER_SEARCH_COMPACT:LAUNCHER_SEARCH_WIDTH)
                if result.changed {p.selected,p.scroll=0,{}}
                if result.cancelled {p.search_length,p.scroll=0,{}}
            }
            if expanded && (compact || p.search_length>0) && launcher_icon_button(ctx,ui.id(ctx,"clear_search"),.Cross,"Clear search",size=30).clicked {
                p.search_length,p.scroll=0,{}
                if ctx.edit.id==search {ctx.edit={}}
            }
            if teams {ui.spacer(ctx)}
            if launcher_icon_button(ctx,ui.id(ctx,"projects_refresh"),.Refresh,"Refresh projects and sync",disabled=busy || projects_refresh_cooling(p)).clicked {
                p.refreshed_at=time.tick_now()
                kai_team_refresh(s)
            }
        }
    }
    if p.view==.Explore {projects_explore(s,projects_content_width(s,popup));return}
    if p.view==.Team {
        projects_team_build(s,projects_content_width(s,popup))
        projects_error_build(s)
        return
    }
    count:=p.row_count
    if ui.scroll_area(ctx,ui.id(ctx,"projects_list"),&p.scroll,{width=ui.GROW,height=ui.GROW,
       padding=ui.padding_all(2),bar={knob={0x42,0x43,0x49,255}}}) {
        needle:=strings.trim_space(string(p.search[:p.search_length]))
        opening:=projects_opening_row(p)
        removed:=-1
        shown,any_result:=false,false
        width:=projects_content_width(s,popup)
        columns:=clamp(int((width+16)/214),1,4)
        ui.box_begin(ctx,{width=ui.GROW,height=ui.FIT,direction=.Grid,columns=u16(columns),gap=16})
        for i in 0..<count {
            row:=&p.rows[i]
            folder:=base.text_get(row.path[:])
            if !projects_matches(row,needle) {continue}
            any_result=true
            remove,clicked:=projects_row(s,i,row,folder,busy,opening==i)
            if remove && row.recent_index>=0 {removed=row.recent_index}
            if clicked {open=true}
            shown|=p.selected==i+1
        }
        if p.view==.All {any_result|=projects_team_rows(s,needle)}
        ui.box_end(ctx,{})
        if !shown {p.selected=0}
        if removed>=0 {
            project.recent_remove(&p.recent,removed)
            projects_recent_save(s)
            projects_rows_read(s)
        }
        if !any_result {
            icon:=ui.icon_user(u8(User_Icon.Folder_Outline))
            empty:=p.view==.All?"No projects yet":"No recent projects"
            if needle!="" {empty,icon="No matching projects",ui.icon_user(u8(User_Icon.Search))}
            launcher_empty(ctx,icon,empty)
        }
    }
    if !typing && ctx.popup.count==0 && .Enter in ctx.input.keys_pressed {open=true}
    if chosen:=projects_chosen(p);open && !busy && chosen>=0 {
        if message:=projects_open(s,base.text_get(p.rows[chosen].path[:]));message!="" {notify(s,message)}
    }
    projects_error_build(s)
    projects_row_menu(s)
}

// Keep full diagnostics and recovery actions available after a failed open.
@(private)
projects_error_build :: proc(s:^Session) {
    p,ctx:=s.projects,s.gui.ctx
    if p.error_length<=0 || projects_opening(p) {return}
    failed,busy:=base.text_get(p.failed_opening[:]),p.next
    if failed!="" {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(46),gap=8,align_y=.Center,padding={14,0,8,0},fill=ui.tone(ctx,"danger_surface"),radius=8}) {
            ui.label(ctx,fmt.tprintf("Couldn't open %s",projects_title(p,failed)),ui.metric(ctx,"font"),ui.tone(ctx,"danger_soft"),0,fade=true)
            if ui.button(ctx,ui.id(ctx,"projects_error_details"),{label=p.error_details?"Hide details":"Details",variant="ghost",height=30}).clicked {p.error_details=!p.error_details}
            if ui.button(ctx,ui.id(ctx,"projects_error_retry"),{label="Retry",variant="field",height=30,disabled=busy}).clicked {projects_retry(s,strings.clone(failed,context.temp_allocator)); return}
            if launcher_icon_button(ctx,ui.id(ctx,"projects_error_close"),.Cross,"Dismiss",size=28).clicked {projects_error_clear(p); return}
        }
        if !p.error_details {return}
    }
    if error_banner(ctx,ui.id(ctx,"projects_error"),p.error[:],&p.error_length,&p.error_copied,dismiss=failed=="") {projects_error_clear(p); return}
    if failed=="" || !os.is_file(project.path(failed,project.PROJECT_FILE,allocator=context.temp_allocator)) {return}
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=8,align_y=.Center}) {
        if plugin:=base.text_get(p.error_plugin[:]);plugin!="" {
            if ui.button(ctx,ui.id(ctx,"projects_error_plugin"),{label=fmt.tprintf("Update %s & retry",plugin),icon=ui.icon_user(u8(User_Icon.Down)),variant="field",height=26,size=ui.metric(ctx,"font_small"),disabled=busy,tip="Install the latest plugin version and try again"}).clicked {projects_retry_plugin(s)}
        }
        if ui.button(ctx,ui.id(ctx,"projects_error_clean"),{label="Clean cache & retry",icon=.Refresh,variant="field",height=26,size=ui.metric(ctx,"font_small"),disabled=busy,tip="Rebuild generated files without changing your project"}).clicked {projects_retry_clean(s)}
    }
}

ERROR_COPIED_SHOWN :: 1.5 // seconds the Copy of an error banner shows that it copied

// An error read whole, selected and copied: its text wraps in a read-only
// field, whose height follows the text at the width it had the frame before,
// and Copy puts all of it on the clipboard. copied: ui.Context.time of the
// last copy. dismissed: its Dismiss, shown when dismiss, was clicked.
@(private)
error_banner :: proc(ctx:^ui.Context,id:ui.Id,text:[]u8,length:^int,copied:^f64,dismiss:=false) -> (dismissed:bool) {
    message:=string(text[:length^])
    size:=ui.metric(ctx,"font_small")
    width:=f32(360)
    if rect,found:=ui.widget_rect(ctx,id);found {width=rect.w}
    style:=ui.Text_Style{size=size,color=ui.tone(ctx,"text_body"),wrap=.Words}
    // The read-only field scrolls. Leave room for recovery actions on long diagnostics.
    height:=min(ui.text_height(ctx,message,style,max(width-16,1),fit=false)+10,
                max(64,min(ctx.size.y,f32(PROJECTS_WINDOW.y))*0.26))
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=2,align_y=.Start,padding={2,3,4,3},fill=ui.tone(ctx,"danger_surface"),stroke=ui.tone(ctx,"danger_stroke"),stroke_width=1,radius=6}) {
        ui.text_field(ctx,id,text,length,{read_only=true,multiline=true,bare=true,height=height,text=style})
        shown:=copied^>0 && ctx.time-copied^<ERROR_COPIED_SHOWN
        if shown {ui.redraw_at(ctx,copied^+ERROR_COPIED_SHOWN)}
        if ui.icon_button(ctx,ui.id_derive(ctx,id,"copy"),shown?.Check:.Copy,22,"ghost",shown?"Copied":"Copy error").clicked && ctx.clipboard_set!=nil {
            ctx.clipboard_set(ctx.clipboard_user,message)
            copied^=ctx.time
        }
        dismissed=dismiss && ui.icon_button(ctx,ui.id_derive(ctx,id,"dismiss"),.Cross,22,"ghost","Dismiss error").clicked
    }
    return
}

// The width of the side of the list: the window's, or the dialog's over a project, past the
// side of the mark and the padding.
@(private)
projects_content_width :: proc(s:^Session,popup:bool) -> f32 {
    ctx:=s.gui.ctx
    width:=popup?min(f32(PROJECTS_WINDOW.x),ctx.size.x-2*ui.metric(ctx,"margin")):ctx.size.x
    return width-projects_sidebar(ctx)-1-2*PROJECTS_INSET
}

// The row selected when its project can be opened; -1 for none.
@(private)
projects_chosen :: proc(p:^Projects) -> int {
    i:=p.selected-1
    if i<0 || i>=p.row_count || p.rows[i].missing {return -1}
    return i
}

// The shared atlas also serves Explore and the content browser. A row must
// reclaim its cell after scrolling or switching pages evicts it.
@(private)
projects_thumbnail :: proc(s:^Session,id:ui.Id,row:^Projects_Row,folder:string) -> ui.Quad {
    p:=s.thumbnails
    if row.thumbnail==0 || p==nil || s.app==nil || s.app.renderer==nil {return {}}
    if !launcher_tile_visible(s.gui.ctx,id) {return {}}
    if image:=thumbnail_image_quad(s,row.thumbnail_slot,row.thumbnail);image.kind!=.Solid {
        return image
    }
    if p.loaded!=s.frame {p.loaded,p.loads=s.frame,0}
    if p.loads>=THUMBNAIL_LOADS {editor_ui_wake(s);return {}}
    p.loads+=1
    m,err:=project.manifest_read(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    level:=Thumbnail_Level.Large
    sides:=THUMBNAIL_SIDES
    if err.code!=.None || !textures.project_thumbnail(folder,&m,sides[level],&p.file,&p.image) {
        row.thumbnail=0
        return {}
    }
    row.thumbnail_slot=thumbnail_image_put(s,row.thumbnail,level,p.image[:])
    return thumbnail_image_quad(s,row.thumbnail_slot,row.thumbnail)
}

@(private)
projects_card_title :: proc(ctx:^ui.Context,name:string) {
    ui.text(ctx,name,{size=16,font=ui.FONT_SEMIBOLD,letter_spacing=-0.22/16,
        color=ui.tone(ctx,"text"),ellipsis=true,align_y=.Center},ui.GROW,ui.fixed(20))
}

@(private)
projects_row :: proc(s:^Session,index:int,row:^Projects_Row,folder:string,
                     busy,opening:bool) -> (remove,open:bool) {
    ctx,p:=s.gui.ctx,s.projects
    id:=ui.id(ctx,"project_row",index)
    usable:=!busy && !row.missing
    it:=ui.interact(ctx,id,ui.Widget_Flags{.Focusable} if !busy else {.Passive})
    if (it.clicked || it.double) && usable {p.selected=index+1}
    if it.right && !busy {projects_menu_open(s,folder)}
    open=it.double && usable
    name:=base.text_get(row.name[:])
    detail:=row.missing?"Folder not found":base.text_get(row.detail[:])
    if detail=="" && row.has_size {detail=base.text_get(row.size[:])}
    if ui.box(ctx,{id=id,width=ui.GROW,height=ui.FIT,direction=.Column,padding={0,0,0,5},
       layer={enabled=busy && !opening,opacity=PROJECTS_FADED}}) {
        active:=opening || p.selected==index+1 || usable && (it.hot || ctx.focus==id)
        launcher_cover(ctx,1.7,1,projects_thumbnail(s,id,row,folder),.Cube,active=active,fluid=true)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(29),align_y=.Center,padding={0,9,0,0},gap=2}) {
            projects_card_title(ctx,name)
            if row.missing {
                remove=launcher_icon_button(ctx,ui.id(ctx,"project_remove",index),.Cross,
                    "Remove from list",size=28,danger=true,disabled=busy).clicked
            } else if launcher_icon_button(ctx,ui.id(ctx,"project_options",index),
                       ui.icon_user(u8(User_Icon.More)),"Project options",size=28,disabled=busy).clicked {
                projects_menu_open(s,folder)
            }
        }
        transferring:=kai_job_on_folder(s,folder)
        ui.box_begin(ctx,{width=ui.GROW,height=ui.fixed(opening||transferring?30:23),
                     align_y=.Center,gap=7})
        if opening {
            pulse_dot(ctx,MARK_ARM,true)
            ui.label(ctx,projects_doing(p),12,LAUNCHER_DIM,0,fade=true)
            if launcher_button(ctx,ui.id(ctx,"project_cancel"),{label="Cancel",variant="field",
               height=30,disabled=p.cancelling}).clicked {projects_cancel_request(s)}
        } else if transferring {
            kai_progress_build(ctx,&s.kai.team.job,ui.grow(0,210))
            if launcher_button(ctx,ui.id(ctx,"project_job_cancel"),{label="Cancel",variant="field",
               height=30,tip="Keep the progress so far"}).clicked {kai_ask(s,"kai.cancel","{{}}")}
        } else {
            tracked:=row.kai[0]!=0 && !row.missing
            if tracked {projects_sync(s,row,folder,index,busy)}
            projects_card_detail(ctx,detail,tracked)
        }
        ui.box_end(ctx,{})
    }
    return
}

@(private)
projects_team_label :: proc(ctx:^ui.Context,team:string,tone:ui.Color) {
    ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),tone,14)
    if team!="" {
        ui.text(ctx,team,{size=12,color=tone,font=ui.FONT_MEDIUM,ellipsis=true,align_y=.Center},
                ui.fit(max=96),ui.fixed(18))
    }
}

@(private)
projects_card_detail :: proc(ctx:^ui.Context,detail:string,tracked:bool) {
    if detail=="" {return}
    if tracked {
        dot :: ui.Color{0x6e,0x6f,0x79,255}
        if ui.box(ctx,{width=ui.fixed(3),height=ui.fixed(3),radius=1.5,fill=dot}) {}
    }
    ui.label(ctx,detail,12,LAUNCHER_DIM,0,fade=true)
}

@(private)
projects_sync :: proc(s:^Session,row:^Projects_Row,folder:string,index:int,busy:bool) {
    ctx:=s.gui.ctx
    tone:=LAUNCHER_BODY
    id:=ui.id(ctx,"project_sync",index)
    action:string
    arrow:=ui.Icon.None
    switch row.sync {
    case .Unlinked: action="Push to Kai…"
    case .Synced: action="Synced"
    case .Behind,.Diverged:
        id=ui.id(ctx,"project_pull",index)
        action=row.sync==.Diverged?"Pull and merge":"Pull changes"
        arrow,tone=ui.icon_user(u8(User_Icon.Down)),ui.tone(ctx,"focus")
    case .Unpushed,.Ahead:
        if row.conflicts>0 {
            action,tone="Open the project and resolve conflicts before pushing",ui.tone(ctx,"danger")
        } else if row.can_push {
            id=ui.id(ctx,"project_push",index)
            action="Push changes"
            arrow,tone=ui.icon_user(u8(User_Icon.Up)),ui.tone(ctx,"focus")
        } else {
            action,tone=base.text_get(row.kai[:])==base.text_get(row.branch[:])?"You need write access to push changes":"On no branch: open the project and make one to push it",ui.tone(ctx,"focus")
        }
    }
    team:=base.text_get(row.team_name[:])
    if ctx.hot==id && team!="" {action=fmt.tprintf("%s · %s",team,action)}
    layout:=ui.Layout{width=ui.FIT,height=ui.fixed(22),padding={3,0,3,0},gap=4,align_y=.Center}
    look:=ui.Node_Style{radius=ui.padding_all(7)}
    if ctx.hot==id {look.fill=ui.tone(ctx,"field_hover")}
    transferring:=s.kai!=nil && s.kai.team!=nil && kai_job_busy(&s.kai.team.job)
    it:=ui.button_begin(ctx,id,{holds=true,look=&look,layout=&layout,tip=action,
        disabled=busy || transferring})
    projects_team_label(ctx,team,tone)
    if row.sync==.Synced {ui.icon(ctx,.Check,ui.tone(ctx,"success"),13)}
    if row.sync==.Diverged {ui.icon(ctx,ui.icon_user(u8(User_Icon.Up)),tone,13)}
    if arrow!=.None {ui.icon(ctx,arrow,tone,14)}
    ui.button_end(ctx)
    if it.clicked {
        if row.sync==.Unlinked {base.text_set(s.projects.sharing[:],folder)}
        else if arrow==.None {projects_menu_open(s,folder)}
        else if row.sync==.Behind || row.sync==.Diverged {projects_pull(s,folder)}
        else {kai_launcher_push(s,folder)}
    }
}

// A project opened outside the list keeps the same status and cancel action.
@(private)
projects_loading_build :: proc(s:^Session) {
    p,g:=s.projects,s.gui
    ctx:=g.ctx
    name:=projects_title(p,base.text_get(p.opening[:]))
    if ui.modal(ctx,shell_id(g,"projects_loading"),{width=420}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=12,align_y=.Center}) {
            launcher_tile(ctx,name,PROJECTS_TILE)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=4}) {
                ui.label(ctx,name,ui.metric(ctx,"font_heading"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
                if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
                    pulse_dot(ctx,MARK_ARM,true)
                    ui.label(ctx,projects_doing(p),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"),0,fade=true)
                }
            }
            if ui.button(ctx,shell_id(g,"projects_loading_cancel"),{label="Cancel",
               variant="field",height=32,disabled=p.cancelling}).clicked {projects_cancel_request(s)}
        }
    }
}

@(private)
projects_new_build :: proc(s:^Session) {
    p,ctx:=s.projects,s.gui.ctx
    busy:=projects_opening(p) || p.next
    if launcher_header(ctx,p.plugins_open?"Plugins":"New project",back=&p.plugins_open if p.plugins_open else nil,back_id=ui.id(ctx,"new_project_back"),back_tip="Back to new project") {}
    if p.plugins_open {
        projects_new_plugins(s)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(34),align_x=.End}) {
            if launcher_button(ctx,ui.id(ctx,"new_project_plugins_done"),{label="Done",variant="accent",width=90,height=34,center=true}).clicked {p.plugins_open=false}
        }
        return
    }
    if ui.scroll_area(ctx,ui.id(ctx,"new_project_form"),&p.scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,gap=16}) {
        size:=ui.metric(ctx,"font")
        launcher_field(ctx,"new_project_name",p.name[:],&p.name_length,"Project name")
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=8}) {
            ui.label(ctx,"Template",size,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Wrap,gap=8}) {
                for i in 0..<p.template_count {
                    name:=base.text_get(p.templates[i][:])
                    title:=strings.to_upper_camel_case(name,context.temp_allocator)
                    if launcher_button(ctx,ui.id(ctx,"project_template",i),{label=title,variant=p.template==i?"accent":"field",height=34,padding=14,disabled=busy}).clicked && p.template!=i {
                        projects_new_template(s,i)
                    }
                }
            }
        }
        if launcher_form(ctx,LAUNCHER_FIELD_PATH) {
            ui.label(ctx,"Location",size,ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(34),align_y=.Center,gap=6}) {
                id,folder:=ui.id(ctx,"new_project_location"),string(p.location[:p.location_length])
                if ctx.edit.id==id || ctx.edit_request==id || folder=="" {
                    ui.text_field(ctx,id,p.location[:],&p.location_length,{live=true,height=34,text={size=size}})
                } else if launcher_button(ctx,id,{label=projects_path_shown(p,folder),tip=folder,variant="field",width=-1,height=34}).clicked {ui.edit_request(ctx,id)}
                if launcher_icon_button(ctx,ui.id(ctx,"new_project_browse"),ui.icon_user(u8(User_Icon.Folder_Outline)),"Choose project folder",variant="field",size=34).clicked {
                    if !platform.dialog_show(s.app.platform,{kind=.Open_Folder,tag=DIALOG_PROJECT_LOCATION,location=os.is_dir(folder)?folder:""}) {notify(s,"A file dialog is already open")}
                }
            }
        }
        if ui.box(ctx,{width=ui.grow(0,LAUNCHER_FIELD_PATH),height=ui.fixed(34),gap=8,align_y=.Center}) {
            ui.checkbox(ctx,ui.id(ctx,"new_project_kai"),&p.kai)
            ui.label(ctx,"Version control",size,ui.tone(ctx,"text_muted"),0,fade=true)
            if launcher_button(ctx,ui.id(ctx,"new_project_plugins_open"),{label="Plugins",variant="field",height=32,disabled=busy}).clicked {p.plugins_open=true}
        }
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(32),gap=8,align_x=.End,align_y=.Center}) {
        if launcher_button(ctx,ui.id(ctx,"new_project_cancel"),{label="Cancel",variant="ghost",height=32,center=true}).clicked {projects_view_set(s,p.back)}
        if launcher_button(ctx,ui.id(ctx,"new_project_create"),{label="Create project",variant="accent",height=32,center=true,disabled=busy}).clicked {
            if message:=projects_create(s);message!="" {notify(s,message)}
        }
    }
}

// Chooses the template of the new project: the plugins it offers are read
// again, on as it names them; those of the catalog and the repositories
// added stay.
@(private)
projects_new_template :: proc(s:^Session,template:int) {
    p:=s.projects
    p.template=template
    if template<0 || template>=p.template_count || s.engine_root=="" {
        core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
        return
    }
    folder:=build.template_folder(s.engine_root,base.text_get(p.templates[template][:]),context.temp_allocator)
    if problem:=projects_plugins_read(p,folder,s.engine_root);problem!="" {notify(s,problem)}
}

// A template can offer more plugins than a manifest can name.
@(private)
projects_plugins_read :: proc(p:^Projects,template,engine_root:string) -> (problem:string) {
    core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
    opened,error:=project.open(template,engine_root,context.temp_allocator)
    if error.code!=.None {return project.error_text(template,error,context.temp_allocator)}
    defer if problem!="" {core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))}
    for &plugin,i in opened.plugins {
        if plugin.manifest.automatic {continue}
        row:=Projects_Plugin{name=plugin.manifest.name,index=i}
        base.text_set(row.icon_file[:],plugin_icon_file(plugin.folder,base.text_get(plugin.manifest.icon[:])))
        row.on=slice.contains(opened.manifest.plugins[:],row.name)
        if _,err:=append(&p.plugins,row);err!=nil {return "Out of memory loading plugins"}
        needs,err:=make([]bool,len(opened.plugins))
        if err!=nil {return "Out of memory loading plugins"}
        project.plugin_mark(opened.plugins,i,needs)
        p.plugins[len(p.plugins)-1].needs=needs
    }
    return ""
}

// The row of the plugin named name; -1: none.
@(private)
projects_plugin_find :: proc(p:^Projects,name:project.Name) -> int {
    for i in 0..<len(p.plugins) {
        if p.plugins[i].name==name {return i}
    }
    return -1
}

// Dependencies follow the current selection, including unsaved changes in the launcher.
@(private)
projects_plugin_row :: proc(p:^Projects,i:int) -> (visible:bool,needed:int) {
    for k in 0..<len(p.plugins) {
        if k!=i && p.plugins[k].on && p.plugins[k].needs[p.plugins[i].index] {return p.plugins[i].on,k}
    }
    return true,-1
}

// The plugins project.mirai of the new project names: those the template
// names that are still on, in its order, then the others turned on.
@(private)
projects_plugins_named :: proc(p:^Projects,template:[]project.Name) -> (names:[project.MAX_PLUGINS]project.Name,problem:string) {
    count:=0
    for name in template {
        if name=={} || count==len(names) {continue}
        if i:=projects_plugin_find(p,name);i<0 || p.plugins[i].on {
            names[count]=name
            count+=1
        }
    }
    for i in 0..<len(p.plugins) {
        if !p.plugins[i].on || slice.contains(template,p.plugins[i].name) {continue}
        if count==len(names) {return {},fmt.tprintf("A project names at most %d plugins",project.MAX_PLUGINS)}
        names[count]=p.plugins[i].name
        count+=1
    }
    return
}

// What can be cloned as the repository of a plugin: an address of git, not
// a search of the catalog.
@(private)
projects_git_link :: proc(text:string) -> bool {
    if text=="" || strings.contains_any(text," \t") {return false}
    for prefix in ([]string{"https://","http://","ssh://","git://","file://","git@"}) {
        if strings.has_prefix(text,prefix) {return true}
    }
    return strings.has_suffix(text,".git")
}

// The plugins a new project starts with, each with its check: those of the
// engine and of the template, those of the catalog and the repositories
// added. Add plugin searches the catalog or takes the address of one.
@(private)
projects_new_plugins :: proc(s:^Session) {
    p,ctx:=s.projects,s.gui.ctx
    catalog:=plugins_git_catalog(s)
    count:=catalog==nil?0:project.catalog_count(catalog)
    popup:=ui.id(ctx,"new_project_add_popup")
    row_box:=ui.Box{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")+4),gap=8,padding={6,0,6,0},align_y=.Center}
    if ui.box(ctx,{width=ui.GROW,height=ui.GROW,direction=.Column,fill=ui.tone(ctx,"well"),stroke=ui.tone(ctx,"divider"),stroke_width=1,radius=ui.metric(ctx,"radius_panel")}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,padding={14,8,8,8},align_y=.Center}) {
            ui.label(ctx,"Available plugins",ui.metric(ctx,"font"),ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD)
            ui.spacer(ctx)
            add:=ui.id(ctx,"new_project_add_plugin")
            if ui.button(ctx,add,{label="Add plugin",icon=.Plus,variant="field",height=ui.metric(ctx,"control"),size=ui.metric(ctx,"font_small"),active=ui.popup_is_open(ctx,popup)}).clicked {
                anchor,_:=ui.widget_rect(ctx,add)
                p.add_scroll=0
                ui.popup_open(ctx,popup,anchor)
            }
        }
        launcher_divider(ctx)
        if ui.scroll_area(ctx,ui.id(ctx,"new_project_plugins"),&p.plugins_scroll,{width=ui.GROW,height=ui.GROW,direction=.Column,padding={8,4,8,6},fade=ui.tone(ctx,"well")}) {
            for i in 0..<len(p.plugins) {
                visible,needed:=projects_plugin_row(p,i)
                if !visible {continue}
                row:=&p.plugins[i]
                if ui.box(ctx,row_box) {
                    ui.checkbox(ctx,ui.id(ctx,"new_project_plugin",i),&row.on,disabled=needed>=0)
                    plugin_icon_draw(s,&row.icon,base.text_get(row.icon_file[:]))
                    ui.label(ctx,base.text_get(row.name[:]),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_label"))
                    if needed>=0 {ui.label(ctx,fmt.tprintf("needed by %s",base.text_get(p.plugins[needed].name[:])),ui.metric(ctx,"font_label"),ui.tone(ctx,"text_faint"),0,fade=true)}
                }
            }
            for i in 0..<count {
                entry:=&catalog.plugins[i]
                if projects_plugin_find(p,entry.name)>=0 {continue}
                name:=base.text_get(entry.name[:])
                if ui.box(ctx,row_box) {
                    ui.checkbox(ctx,ui.id(ctx,"new_project_catalog",i),&p.picked[i])
                    plugin_icon_draw(s,&s.plugins_git.catalog_icons[i],plugin_icon_catalog(s,name))
                    ui.label(ctx,name,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_label"))
                    ui.label(ctx,base.text_get(entry.description[:]),ui.metric(ctx,"font_label"),ui.tone(ctx,"text_faint"),0,fade=true)
                }
            }
            for i in 0..<p.link_count {
                if ui.box(ctx,row_box) {
                    ui.checkbox(ctx,ui.id(ctx,"new_project_link",i),&p.links_on[i])
                    ui.icon(ctx,ui.icon_user(u8(User_Icon.Branch)),ui.tone(ctx,"text_muted"),PLUGIN_ICON_SIZE)
                    ui.label(ctx,base.text_get(p.links[i][:]),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_label"),0,fade=true)
                }
            }
            if count==0 {
                if text:=plugins_git_busy(s)?"Fetching the catalog":base.text_get(s.plugins_git.catalog_message[:]);text!="" {
                    if ui.box(ctx,row_box) {ui.label(ctx,text,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"),0,fade=true)}
                }
            }
        }
    }
    projects_add_plugin_popup(s,popup)
}

// The popup of Add plugin: the plugins of the catalog its search finds, and
// the address of a repository when the search is one. Taking one checks it.
@(private)
projects_add_plugin_popup :: proc(s:^Session,popup:ui.Id) {
    p:=s.projects
    ctx:=s.gui.ctx
    if !ui.popup_is_open(ctx,popup) {return}
    catalog:=s.plugins_git.catalog
    needle,_:=ui.popup_search(ctx,popup)
    needle=strings.trim_space(needle)
    link:=projects_git_link(needle)
    found:=make([dynamic]int,context.temp_allocator)
    for i in 0..<(catalog==nil?0:project.catalog_count(catalog)) {
        entry:=&catalog.plugins[i]
        if projects_plugin_find(p,entry.name)>=0 {continue}
        if needle=="" || base.contains_fold(base.text_get(entry.name[:]),needle) || base.contains_fold(base.text_get(entry.description[:]),needle) {append(&found,i)}
    }
    row_height:=ASSET_LIST_ROW
    chosen,taken:=-1,false
    if ui.popup(ctx,popup,{width=340,align_right=true,search="Search the catalog or paste a Git link"}) {
        ui.id_push(ctx,popup)
        defer ui.id_pop(ctx)
        if _,changed:=ui.popup_search(ctx,popup);changed {p.add_scroll=0}
        if link && ui.row(ctx,ui.id(ctx,"link"),{label="Add from Git",detail=needle,icon=ui.icon_user(u8(User_Icon.Branch)),icon_color=ui.tone(ctx,"text_muted"),height=row_height}).clicked {taken=true}
        if len(found)>0 {
            rows:=ui.id(ctx,"rows")
            shown:=f32(min(len(found),8))*row_height
            first,last:=ui.list_begin(ctx,rows,&p.add_scroll,len(found),row_height,shown)
            for index in first..<last {
                i:=found[index]
                entry:=&catalog.plugins[i]
                name:=base.text_get(entry.name[:])
                r:=ui.Row{label=name,detail=base.text_get(entry.description[:]),height=row_height,checked=p.picked[i],check_room=true}
                if quad:=plugin_icon_quad(s,&s.plugins_git.catalog_icons[i],plugin_icon_catalog(s,name));quad.kind!=.Solid {r.quad=quad} else {r.icon,r.icon_color=ui.icon_user(u8(User_Icon.Plugin)),ui.tone(ctx,"text_muted")}
                if ui.row(ctx,ui.id(ctx,"row",i+1),r).clicked {chosen=i}
            }
            ui.list_end(ctx,rows,len(found),last,row_height)
        } else if !link {
            text:="No plugin of the catalog matches"
            if plugins_git_busy(s) {text="Fetching the catalog"} else if message:=base.text_get(s.plugins_git.catalog_message[:]);message!="" {text=message}
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(row_height),padding={8,0,8,0},align_y=.Center}) {ui.label(ctx,text,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"),0,fade=true)}
        }
    }
    if chosen>=0 {p.picked[chosen]=true}
    if taken {projects_link_add(p,needle)}
    if chosen>=0 || taken {ui.popup_close(ctx,popup)}
}

// Adds the repository of a plugin to the new project, on; one added before
// is turned on again.
@(private)
projects_link_add :: proc(p:^Projects,url:string) {
    for i in 0..<p.link_count {
        if base.text_get(p.links[i][:])==url {
            p.links_on[i]=true
            return
        }
    }
    if p.link_count==PROJECTS_LINKS {return}
    base.text_set(p.links[p.link_count][:],url)
    p.links_on[p.link_count]=true
    p.link_count+=1
}
