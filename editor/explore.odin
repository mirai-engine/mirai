package editor

import "core:encoding/json"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import "mirai:cook/textures"
import "mirai:cook/workspace"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

Explore_Game :: struct {
    title,author,install_tip,update_tip:string,
    platforms:bit_set[vcs.Release_Target],
    pixels:[dynamic]u8,
    cover:[]u8,
    thumbnail:u64,
    slot:int,
    params:Api_Account_Params,
    available,installed,has_copies:bool,
}

@(private)
explore_image :: proc(row:^Explore_Game,encoded:string) {
    if encoded=="" || len(encoded)>(vcs.COVER_LIMIT+2)/3*4 {return}
    a:=context.temp_allocator
    data,err:=base64.decode(encoded,allocator=a,options={.Strict})
    if err==nil {explore_cover(row,data)}
}

@(private)
explore_cover :: proc(row:^Explore_Game,data:[]u8) {
    if len(data)==0 || len(data)>vcs.COVER_LIMIT {return}
    a:=context.temp_allocator
    width,height,info:=textures.image_size(data)
    if info!=.None || width!=vcs.COVER_SIDE || height!=vcs.COVER_SIDE {return}
    picture,e:=textures.image_decode(data,a)
    if e!=.None {return}
    row.pixels=make([dynamic]u8,a)
    if textures.image_cover(picture,textures.THUMBNAIL_LARGE,&row.pixels) {
        row.cover=data
        row.thumbnail=thumbnail_key(data)
        row.slot=-1
    }
}

// The catalog and invitations provide a binary path rather than a separate title.
@(private)
launcher_game_title :: proc(entry:string) -> string {
    name:=build.release_entry_name(entry)
    if strings.contains(name,"_") {
        title,_:=strings.replace_all(name,"_"," ",context.temp_allocator)
        if trimmed:=strings.trim_space(title);trimmed!="" {return trimmed}
    }
    return name
}

@(private)
explore_read :: proc(q:^Account_Task,data:[]u8,root:string) -> string {
    bad :: "Invalid public catalog. Try Refresh."
    a:=context.temp_allocator
    server:=q.params.server
    catalog,why:=build.release_catalog_read(data,server,q.after)
    if why!="" {return why}
    rows,e:=make([dynamic]Explore_Game,len(catalog.games),a)
    if e!=nil {return "Not enough memory to open the catalog."}
    targets:=vcs.RELEASE_TARGETS
    n:=0
    games: for game in catalog.games {
        id:vcs.Game_Id
        release:vcs.Release_Id
        publisher:vcs.Principal_Id
        if !vcs.hex_parse(game.game_id,id[:]) || id=={} ||
           !vcs.hex_parse(game.release_id,release[:]) || release=={} ||
           !vcs.hex_parse(game.publisher,publisher[:]) || publisher=={} ||
           len(game.artifacts)==0 || len(game.artifacts)>len(targets) {continue}
        row:=&rows[n]
        row^={}
        row.params={server=server,game_id=game.game_id,release_id=game.release_id,
                    user_id=game.publisher}
        for item in game.artifacts {
            if item.entry=="" || item.size<=0 || item.size>vcs.RELEASE_BYTES_MAX {continue games}
            found:=false
            for name,target in targets {
                if name==item.target && target not_in row.platforms {
                    row.platforms+={target}
                    found=true
                    break
                }
            }
            if !found {continue games}
            if row.title=="" {row.title=item.entry}
            if item.target==targets[build.release_target()] {
                row.title=item.entry
                row.available=true
                mb:=f64(item.size)/1e6
                row.install_tip=fmt.tprintf("Install   ·   %.1f MB",mb)
                row.update_tip=fmt.tprintf("Update   ·   %.1f MB",mb)
            }
        }
        row.title=launcher_game_title(row.title)
        explore_installed(row,root)
        if handle,ok:=vcs.account_handle(game.handle);ok {row.author=fmt.tprintf("@%s",handle)}
        else {row.author="Unlinked publisher"}
        explore_image(row,game.thumbnail)
        if row.has_copies {explore_cached_cover(row,root)}
        n+=1
    }
    if n==0 && len(catalog.games)>0 && catalog.next=="" {return bad}
    resize(&rows,n)
    q.games,q.next,q.params.server=rows,catalog.next,server
    return ""
}

// An invitation can install a game before Explore has ever opened.
@(private)
match_cover :: proc(p:Api_Account_Params) {
    root:=build.release_default_root()
    if root=="" {return}
    row:=Explore_Game{params=p}
    explore_cached_cover(&row,root)
    if row.thumbnail!=0 {return}
    a:=context.temp_allocator
    service,_:=os.lookup_env("MIRAI_CATALOG_SERVICE",a)
    url:=build.release_catalog_url(p.server,service)
    if url=="" {return}
    data:=build.release_catalog_fetch(fmt.tprintf("%s/%s",url,p.game_id),true)
    game:vcs.Public_Game_Detail
    _,key,ok:=vcs.server_parse(p.server)
    if !ok || len(data)==0 || json.unmarshal(data,&game,allocator=a)!=nil ||
       game.game_id!=p.game_id || game.key!=ka.hex(key[:]) {return}
    explore_image(&row,game.thumbnail)
    if row.thumbnail!=0 {explore_cached_cover(&row,root)}
}

@(private)
explore_worker :: proc(q:^Account_Task,l:^remote.Session) -> string {
    if q.method=="explore.list" || q.method=="explore.more" {
        root:=build.release_default_root()
        defer if q.next=="" && q.after=="" {explore_local_games(q,root)}
        service,_:=os.lookup_env("MIRAI_CATALOG_SERVICE",context.temp_allocator)
        url:=build.release_catalog_url(q.params.server,service)
        if url=="" {return "Check the server in Settings > Advanced."}
        if q.after!="" {url=fmt.tprintf("%s?after=%s",url,q.after)}
        data:=build.release_catalog_fetch(url)
        if len(data)==0 {return "Couldn't load games. Check your connection and refresh."}
        return explore_read(q,data,root)
    }
    p:=q.params
    id:vcs.Game_Id
    if !vcs.hex_parse(p.game_id,id[:]) {return "Invalid game ID"}
    if e:=remote.session_open_guest(l,p.server,&q.cancel);e!=.None {return vcs.error_text(e)}
    m,e:=remote.release_get(l,id)
    if e!=.None {return vcs.error_text(e)}
    if m.visibility!=.Public || ka.hex(m.release_id[:])!=p.release_id ||
       ka.hex(m.publisher[:])!=p.user_id {return "Game changed. Refresh to see the latest release."}
    _,why:=build.release_install(l,&m,"",&q.transfer,current=true,launch=q.method=="explore.play")
    if why!="" {return why}
    if len(q.cover)>0 {
        row:=Explore_Game{params=p,cover=q.cover}
        explore_cached_cover(&row,build.release_default_root())
    }
    return ""
}

// Only entering Explore or pressing Refresh arms a request. Errors consume it too.
explore_take_request :: proc(p:^Projects,busy:bool) -> bool {
    if !p.explore_pending || busy {return false}
    p.explore_pending=false
    return true
}

projects_explore :: proc(s:^Session,width:f32) {
    ctx:=s.gui.ctx
    if s.kai==nil || s.kai.team==nil {
        kai_line(ctx,"Explore is unavailable. Try again later.","danger")
        return
    }
    t:=s.kai.team
    a:=&t.account
    if explore_take_request(s.projects,a.task!=nil) {
        a.catalog_problem=account_start(t,"explore.list",{server=account_server(t)},0)
    }
    if ui.scroll_area(ctx,ui.id(ctx,"explore"),&s.projects.scroll,
       {width=ui.GROW,height=ui.GROW,direction=.Column,gap=12}) {
        busy:=a.task!=nil
        if busy && a.task.method=="explore.uninstall" {kai_line(ctx,"Uninstalling game...")}
        if s.projects.explore_pending || busy && a.task.method=="explore.list" {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(120),gap=10,
               align_x=.Center,align_y=.Center}) {
                pulse_dot(ctx,MARK_ARM,true)
                ui.label(ctx,"Loading games...",ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"))
            }
            return
        }
        q:=a.catalog
        if a.catalog_problem!="" {kai_line(ctx,a.catalog_problem,"danger");return}
        if q==nil {return}
        if q.why!="" {kai_line(ctx,q.why,"danger")}
        else if len(q.games)==0 {
            projects_empty(ctx,ui.icon_user(u8(User_Icon.Gamepad)),"No games yet")
        }
        columns:=explore_columns(width)
        for first:=0;first<len(q.games);first+=columns {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=10}) {
                for col in 0..<columns {
                    i:=first+col
                    if i>=len(q.games) {ui.spacer(ctx);continue}
                    row:=&q.games[i]
                    if explore_card(s,row,busy) {
                        if why:=account_start(t,explore_action(row),row.params,0);why!="" {notify(s,why)}
                    }
                }
            }
        }
        if q.more_problem!="" {kai_line(ctx,q.more_problem,"danger")}
        if q.next!="" {
            loading:=busy && a.task.method=="explore.more"
            if ui.button(ctx,ui.id(ctx,"explore_more"),{label=loading?"Loading...":"Load more",
               variant="field",width=-1,height=32,center=true,disabled=busy}).clicked {
                q.more_problem=account_start(t,"explore.more",{server=q.params.server},0)
            }
        }
    }
}

@(private)
explore_append_page :: proc(catalog,page:^Account_Task) -> bool {
    if catalog==nil {return false}
    if page.why!="" || page.after!=catalog.next || page.params.server!=catalog.params.server {
        catalog.more_problem="Cannot load more games. Try again."
        return false
    }
    if reserve(&catalog.games,len(catalog.games)+len(page.games))!=nil {
        catalog.more_problem="Not enough memory for more games."
        return false
    }
    rows: for &row in page.games {
        for &known in catalog.games {
            if known.params.game_id==row.params.game_id {continue rows}
        }
        append(&catalog.games,row)
    }
    page.pages,catalog.pages=catalog.pages,page
    catalog.next,catalog.more_problem=page.next,""
    return true
}

@(private)
explore_columns :: proc(width:f32) -> int {
    return clamp(int((width+10)/270),1,3)
}

@(private)
explore_tip :: proc(row:^Explore_Game) -> string {
    if !row.available {return "Unavailable on this device"}
    if row.installed {return "Play"}
    return row.has_copies?row.update_tip:row.install_tip
}

@(private)
explore_action :: proc(row:^Explore_Game) -> string {
    return row.installed?"explore.play":"explore.install"
}

@(private)
explore_label :: proc(row:^Explore_Game) -> string {
    if !row.available {return "Unavailable"}
    if row.installed {return "Play"}
    return row.has_copies?"Update":"Install"
}

@(private)
explore_card :: proc(s:^Session,row:^Explore_Game,busy:bool) -> bool {
    ctx:=s.gui.ctx
    card:=ui.id(ctx,row.params.game_id)
    action:=ui.id(ctx,row.params.game_id,4)
    if ui.box(ctx,{id=card,track=true,width=ui.GROW,height=ui.fixed(128),align_y=.Center,
       gap=14,padding=ui.padding_all(14),fill=ui.tone(ctx,"card"),radius=12}) {
        image:ui.Quad
        if row.thumbnail!=0 && launcher_tile_visible(ctx,card) {
            image=thumbnail_image_quad(s,row.slot,row.thumbnail)
            if image.kind==.Solid {
                row.slot=thumbnail_image_put(s,row.thumbnail,.Large,row.pixels[:])
                image=thumbnail_image_quad(s,row.slot,row.thumbnail)
            }
        }
        projects_tile(ctx,row.title,100,false,image)
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,direction=.Column,padding={0,3,0,3}}) {
            ui.label(ctx,row.title,ui.metric(ctx,"font_title"),ui.tone(ctx,"text"),
                     0,fade=true,font=ui.FONT_SEMIBOLD)
            ui.spacer(ctx,0,3)
            ui.label(ctx,row.author,ui.metric(ctx,"font"),ui.tone(ctx,"text_muted"),0,fade=true)
            ui.spacer(ctx)
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(32),gap=4,align_y=.Center}) {
                play:=false
                if row.params.release_id!="" && !row.available {
                    ui.label(ctx,explore_label(row),ui.metric(ctx,"font_small"),
                             ui.tone(ctx,"text_muted"))
                } else if row.params.release_id!="" {
                    tip:=explore_tip(row)
                    if ctx.hot==action {
                        names:=[vcs.Release_Target]string{
                            .Linux_X86_64="Linux",.Windows_X86_64="Windows",.Darwin_Arm64="macOS",
                        }
                        for target in row.platforms {tip=fmt.tprintf("%s   ·   %s",tip,names[target])}
                    }
                    icon:ui.Icon=row.installed?.Play:.Import
                    play=ui.button(ctx,action,{label=explore_label(row),icon=icon,icon_size=14,
                        height=32,variant=row.installed?"accent":"field",tip=tip,
                        disabled=busy}).clicked
                }
                if row.has_copies {
                    remove:=ui.id(ctx,row.params.game_id,5)
                    if ui.icon_button(ctx,remove,ui.icon_user(u8(User_Icon.Trash)),28,"ghost",
                       "Uninstall game",color=ui.tone(ctx,ctx.hot==remove?"danger":"text_muted"),
                       disabled=busy).clicked {s.kai.team.account.catalog.removing=row}
                }
                return play
            }
        }
    }
    return false
}

@(private)
game_transfer_active :: proc(q:^Account_Task) -> bool {
    return q!=nil && (q.method=="explore.play" || q.method=="explore.install" ||
                  q.method=="match.play")
}

// Keep cancellation in reach when switching tabs or scrolling the catalog.
@(private)
game_transfer_build :: proc(s:^Session,q:^Account_Task) {
    if !game_transfer_active(q) {return}
    ctx:=s.gui.ctx
    stage:=sync.atomic_load(&q.transfer.phase)
    total:=sync.atomic_load(&q.transfer.size)
    received:=sync.atomic_load(&q.transfer.progress.bytes)
    ratio:=clamp(f32(received)/f32(max(total,1)),0,1)
    status:="Checking game..."
    if stage==.Cancelled {status="Cancelling..."}
    else if stage==.Finishing {
        status=q.method=="explore.install"?"Installing game...":"Opening game..."
    }
    else if total>0 && received==total {status="Verifying download..."}
    else if total>0 {
        status=fmt.tprintf("Downloading   %d%%    %.1f / %.1f MB",int(ratio*100),
                           f64(received)/1e6,f64(total)/1e6)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=12,align_y=.Center}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=4}) {
            ui.label(ctx,status,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_label"),0)
            ui.progress(ctx,{width=ui.GROW,height=ui.fixed(4),value=ratio,radius=2,
                fill=ui.tone(ctx,"accent"),track=ui.tone(ctx,"divider")})
        }
        if ui.icon_button(ctx,ui.id(ctx,"cancel_game_download"),.Cross,30,"field",
           "Cancel download",disabled=stage!=.Active).clicked {
            build.release_cancel(&q.transfer,&q.cancel)
        }
    }
}

// A delisted game or an offline catalog still needs an uninstall action.
@(private)
explore_local_games :: proc(q:^Account_Task,root:string) {
    if root=="" {return}
    a:=context.temp_allocator
    entries,e:=os.read_all_directory_by_path(root,a)
    if e!=nil {return}
    if q.games.allocator.procedure==nil {q.games=make([dynamic]Explore_Game,a)}
    local: for entry in entries {
        if entry.type!=.Directory {continue}
        for row in q.games {if row.params.game_id==entry.name {continue local}}
        copies,ok:=build.release_copies(root,entry.name)
        if !ok || len(copies)==0 {continue}
        title:="Installed game"
        for dir in copies {
            manifest,err:=project.manifest_read(project.path(dir,project.PROJECT_FILE,allocator=a))
            if err.code!=.None {continue}
            title=strings.clone(base.text_get(manifest.name[:]),a)
            break
        }
        row:=Explore_Game{title=title,author="Installed locally",has_copies=true,
                          platforms={build.release_target()},params={game_id=entry.name}}
        explore_cached_cover(&row,root,copies)
        if _,err:=append(&q.games,row);err!=nil {return}
    }
}

// Keep catalog artwork as metadata. Read the signed package's cover for
// installations that have never received an image from the catalog.
@(private)
explore_cached_cover :: proc(row:^Explore_Game,root:string,installed:[]string=nil) {
    if root=="" {return}
    a:=context.temp_allocator
    path:=project.path(root,row.params.game_id,"thumbnail.png",allocator=a)
    if len(row.cover)>0 {
        serial.file_write_changed(path,row.cover)
        return
    }
    read :: proc(row:^Explore_Game,path:string) {
        a:=context.temp_allocator
        info,e:=os.lstat(path,a)
        if e!=nil || info.type!=.Regular || info.size<=0 || info.size>vcs.COVER_LIMIT {return}
        if data,err:=os.read_entire_file(path,a);err==nil {explore_cover(row,data)}
    }
    read(row,path)
    if row.thumbnail!=0 {return}
    copies:=installed
    if copies==nil {copies,_=build.release_copies(root,row.params.game_id)}
    for dir in copies {
        if row.installed && os.base(dir)!=row.params.release_id {continue}
        read(row,project.path(dir,vcs.RELEASE_COVER,allocator=a))
        if row.thumbnail!=0 {return}
    }
}

@(private)
explore_installed :: proc(row:^Explore_Game,root:string) {
    row.installed,row.has_copies=game_installed(root,row.params.game_id,row.params.release_id)
}

// A launch can fail after installation, and a match can install a different release.
@(private)
explore_refresh_game :: proc(catalog:^Account_Task,root,game:string) {
    if catalog==nil {return}
    for &row,i in catalog.games {
        if row.params.game_id!=game {continue}
        explore_installed(&row,root)
        if !row.has_copies && row.params.release_id=="" {ordered_remove(&catalog.games,i)}
        return
    }
}

game_installed :: proc(root,game,release:string) -> (installed,has_copies:bool) {
    copies,_:=build.release_copies(root,game)
    for dir in copies {if os.base(dir)==release {return true,true}}
    return false,len(copies)>0
}

@(private)
explore_uninstall :: proc(root,game:string) -> string {
    copies,ok:=build.release_copies(root,game)
    if !ok {return "Cannot read the installed versions."}
    lock,why:=build.release_game_lock(root,game)
    if why!="" {return why}
    defer workspace.lock_release(&lock)
    for dir in copies {
        if !platform.trash(dir) {return "Cannot move all versions to the Trash. Close the game and retry."}
    }
    if len(copies)>0 {os.remove(project.path(root,game,"thumbnail.png",allocator=context.temp_allocator))}
    return ""
}

@(private)
explore_uninstall_build :: proc(s:^Session) {
    if s.kai==nil || s.kai.team==nil {return}
    team:=s.kai.team
    catalog:=team.account.catalog
    if catalog==nil || catalog.removing==nil {return}
    ctx:=s.gui.ctx
    row:=catalog.removing
    closed:=false
    defer if closed {catalog.removing=nil}
    if ui.modal(ctx,ui.id(ctx,"game_uninstall"),{width=390,padding=16,gap=12,close=&closed}) {
        ui.label(ctx,fmt.tprintf("Uninstall %s?",row.title),ui.metric(ctx,"font_heading"),
                 ui.tone(ctx,"text"),0,fade=true,font=ui.FONT_SEMIBOLD)
        ui.text(ctx,"All installed versions on this device will move to the Trash. "+
            "Your saved games will stay on this device.",
            ui.prose(ctx,ui.metric(ctx,"font"),ui.tone(ctx,"text_label")))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_x=.End}) {
            if ui.button(ctx,ui.id(ctx,"game_keep"),{label="Cancel",variant="field"}).clicked {
                closed=true
            }
            if ui.button(ctx,ui.id(ctx,"game_remove"),{label="Uninstall",variant="danger",
               disabled=team.account.task!=nil}).clicked {
                if why:=account_start(team,"explore.uninstall",row.params,0);why!="" {notify(s,why)}
                closed=true
            }
        }
    }
}
