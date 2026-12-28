package editor

import "core:fmt"
import "mirai:core"
import "mirai:kai/authority"
import "mirai:online"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:ui"

@(storage)
Release_View :: struct {
    process:subprocess.Process,
    ticket:u64,
    person,overflow:bool,
    verb:string,
    output,diagnostics:[16384]u8,
    used,errors:int,
    checked,loaded,can_play,changed,public,published_public,optimized,published_optimized,built:bool,
    excluded,published:[3]bool,
    download_bytes:[4]i64,
    server:[320]u8,
    server_length:int,
    current:[33]u8,
    choices:[online.RELEASES_MAX][33]u8,
    count,index:int,
    last_panel_frame:u64,
}

release_view :: proc(s:^Session) -> ^Release_View {
    if s.editor_world==nil {return nil}
    return core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Release_View)
}

release_view_update :: proc(v:^Release_View,r:Api_Release_Result) {
    switch v.verb {
    case "build","play": return // A pinned install never selects the publishing channel.
    case "list":
        v.count,v.index=0,0
        for i:=len(r.releases)-1;i>=0;i-=1 {
            id:=r.releases[i]
            if id!=r.release_id && v.count<len(v.choices) {
                base.text_set(v.choices[v.count][:],id)
                v.count+=1
            }
        }
        return
    }
    v.can_play,v.changed=r.can_play,r.update_needed
    v.download_bytes,v.published=r.download_bytes,r.published
    if !v.loaded || v.verb!="status" || v.published_public==v.public {
        v.public=r.visibility=="public"
    }
    v.published_public=r.visibility=="public"
    mode_release:=r.mode=="release"
    if !v.loaded || v.verb!="status" || v.published_optimized==v.optimized {
        v.optimized=mode_release
    }
    v.published_optimized=mode_release
    if !v.loaded || v.verb!="status" {v.server_length=copy(v.server[:],r.server)}
    v.loaded,v.checked=true,true
    base.text_set(v.current[:],r.release_id)
    v.count=0
}

@(step="input",stage="begin")
release_poll :: proc(s:^Session,v:^Release_View) {
    if v.person && v.process.pid!=0 {release_finish(s,v,nil)}
}

@(private)
release_selection :: proc(v:^Release_View) -> string {
    if v.excluded=={} {return "all"}
    result:=""
    for name,target in online.RELEASE_TARGETS {
        if v.excluded[target] {continue}
        result=name if result=="" else fmt.tprintf("%s,%s",result,name)
    }
    return result
}

@(private)
release_download :: proc(v:^Release_View) -> (bytes:i64,missing:bool) {
    bytes=v.download_bytes[0]
    for excluded,i in v.excluded {
        if excluded {continue}
        if !v.published[i] {missing=true}
        if bytes<0 || v.download_bytes[i+1]<0 {bytes=-1}
        else {bytes+=v.download_bytes[i+1]}
    }
    return
}

release_panel :: proc(s:^Session) {
    v:=release_view(s)
    if v==nil || !s.has_project || !collab_can_open(s) || watching(s) {return}
    ctx:=s.gui.ctx
    busy:=v.process.pid!=0
    if ctx.stats.frame>v.last_panel_frame+1 {v.checked=false}
    v.last_panel_frame=ctx.stats.frame
    if !busy && !v.checked && command_call(s,"release.status","{}") {
        v.checked,busy=true,true
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,align_y=.Center,gap=6}) {
        ui.label(ctx,"Game Release",ui.metric(ctx,"font"),ui.tone(ctx,"text"))
        ui.spacer(ctx)
        if busy {
            state:="Working..."
            if v.verb=="build" {state="Building..."}
            if v.verb=="publish" {state="Publishing..."}
            ui.label(ctx,state,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
        } else if ui.button(ctx,ui.id(ctx,"release_refresh"),{label="Refresh",variant="ghost"}).clicked {
            command_call(s,"release.status","{}")
        }
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=5,align_y=.Center}) {
        for name,i in ([3]string{"Linux","Windows","macOS"}) {
            selected:=!v.excluded[i]
            if ui.checkbox(ctx,ui.id(ctx,name),&selected,busy) {v.excluded[i]=!selected}
            ui.label(ctx,name,ui.metric(ctx,"font_small"),ui.tone(ctx,"text"))
        }
    }
    none:=v.excluded==[3]bool{true,true,true}
    disabled:=busy || none || !v.loaded
    bytes,missing:=release_download(v)
    if none || bytes!=0 {
        note:="Choose a platform"
        if !none {
            note="Build or publish may download tools"
            if bytes>0 {note=fmt.tprintf("Build or publish downloads %d MB",(bytes+999999)/1000000)}
        }
        ui.label(ctx,note,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4,align_y=.Center}) {
        if ui.button(ctx,ui.id(ctx,"release_build"),{label=v.excluded=={}?"Build All":"Build",
            variant="field",tip="Build locally without publishing",disabled=disabled}).clicked {
            command_call(s,"release.build",fmt.tprintf(`{{"target":"%s","mode":"%s"}}`,
                release_selection(v),v.optimized?"release":"dev"))
        }
        if v.built && ui.button(ctx,ui.id(ctx,"release_folder"),{label="Open Folder",
            variant="ghost",disabled=busy}).clicked {command_call(s,"release.open_folder","{}")}
    }
    if !v.loaded {return}
    if !v.can_play {
        ui.text_field(ctx,ui.id(ctx,"release_server"),v.server[:],&v.server_length,
            {placeholder="Server host:port#key",live=true})
    }
    publish:=!v.can_play || missing || v.changed || v.public!=v.published_public || v.optimized!=v.published_optimized
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4,align_y=.Center}) {
        if ui.button(ctx,ui.id(ctx,"release_visibility"),{label=v.public?"Public":"Private",
            variant="field",disabled=busy,tip="Change visibility for the next game release"}).clicked {
            v.public=!v.public
        }
        if ui.button(ctx,ui.id(ctx,"release_mode"),{label=v.optimized?"Release":"Dev",
            variant="field",disabled=busy,tip="Build mode: Dev (fast) or Release (optimized)"}).clicked {
            v.optimized=!v.optimized
        }
        if publish && ui.button(ctx,ui.id(ctx,"release_publish"),{
            label=v.can_play?"Update Game":"Publish Game",variant="accent",disabled=disabled}).clicked {
            server:=kai_typed(v.server[:],v.server_length)
            kai_ask(s,"release.publish",`{{"visibility":"%s","mode":"%s","server":%s,"target":"%s"}}`,
                v.public?"public":"private",v.optimized?"release":"dev",kai_quote(server),release_selection(v))
        }
        if v.can_play && !publish {release_play_button(s,busy,"accent")}
    }
    if !v.can_play {return}
    if publish {release_play_button(s,busy,"field")}
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4,align_y=.Center}) {
        ui.label(ctx,string(v.current[:8]),ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"))
        ui.spacer(ctx)
        if v.count==0 {
            if ui.button(ctx,ui.id(ctx,"release_history"),{label="Versions",variant="ghost",
                disabled=busy}).clicked {command_call(s,"release.list","{}")}
        } else {
            id:=base.text_get(v.choices[v.index][:])
            if ui.button(ctx,ui.id(ctx,"release_choose"),{label=id[:8],tip=id,variant="field",
                disabled=busy || v.count==1}).clicked {v.index=(v.index+1)%v.count}
            if ui.button(ctx,ui.id(ctx,"release_back"),{label="Rollback",variant="field",
                disabled=busy}).clicked {
                command_call(s,"release.rollback",fmt.tprintf(`{{"release":"%s"}}`,id))
            }
        }
    }
}

@(private)
release_play_button :: proc(s:^Session,busy:bool,variant:string) {
    ctx:=s.gui.ctx
    if ui.button(ctx,ui.id(ctx,"release_play"),{label="Play Build",variant=variant,
        disabled=busy,width=-1,center=true}).clicked {command_call(s,"release.play","{}")}
}
