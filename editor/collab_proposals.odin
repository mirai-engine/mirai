package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:editor/api"
import "mirai:editor/history"
import vcs "mirai:kai"
import "mirai:std/base"
import "mirai:std/diff"
import "mirai:std/serial"
import "mirai:store"
import "mirai:ui"

// Proposals: a guest that writes in the repository offers the host files of
// code or of an import (live_submit), whole and in one reliable message. The
// host keeps them until someone accepts or rejects each one (Session popup,
// collab.review); nothing is written before. Accepting checks again that the
// author is in the session with write access, every path, that no folder on
// the way is a link and that each file still holds what the author saw
// (before), then writes them all: code on disk, which the host builds when it
// chooses (never here); an import through the files of the assets, so the
// registry and the other guests take it as any change. The author is told the
// answer and recorded as a coauthor.

LIVE_CHANGES :: 64              // files in one proposal
LIVE_PATH_BYTES :: 256
LIVE_PROPOSAL_BYTES :: 64<<20   // the bytes of the files of one proposal
LIVE_PROPOSALS :: 16            // proposals the host holds waiting
LIVE_PROPOSALS_EACH :: 4        // of them, from one author
LIVE_HELD_BYTES :: 256<<20      // the bytes the host holds waiting
LIVE_SENT :: 16                 // a guest: its last proposals and their answers
LIVE_REASON_BYTES :: 200
LIVE_DIFF_BYTES :: 64<<10       // of the diff of one file in collab.proposals
LIVE_DIFF_TEXT :: 4<<20         // larger texts are not compared

Live_State :: enum u8 {Waiting,Accepted,Rejected}
Live_Answer :: enum u8 {Accept,Reject}

// A file of a proposal the host holds: views into its message.
@(private)
Live_File :: struct {
    path:string,
    before:store.Hash,
    data:[]u8,
}

@(private)
Live_Proposal :: struct {
    id:int,              // the host's, which the popup and collab.review name
    their:u32,           // the author's, which its answer carries
    kind:Live_Kind,
    key:vcs.Key,         // the author's device key, as the host admitted it
    client:u64,
    name:[COLLAB_NAME_BYTES]u8,
    name_length:int,
    files:[]Live_File,
    message:[]u8,        // owns the bytes of files
}

@(private)
Live_Sent :: struct {
    id:u32,
    kind:Live_Kind,
    files:int,
    state:Live_State,
    reason:[LIVE_REASON_BYTES]u8,
    reason_length:int,
}

// In Collab_State: the host's proposals waiting, a guest's last ones.
@(private)
Live_Proposals :: struct {
    pending:[dynamic]Live_Proposal,
    held:int,            // bytes of pending
    ids:int,
    sent:[LIVE_SENT]Live_Sent,
    sent_count:int,
    sent_ids:u32,
}

@(private)
live_proposals_free :: proc(l:^Live_Proposals) {
    for &p in l.pending {live_proposal_free(&p)}
    delete(l.pending)
    l^={}
}

@(private)
live_proposal_free :: proc(p:^Live_Proposal) {
    delete(p.files)
    delete(p.message)
    p^={}
}

// ---------------------------------------------------------------- paths

@(private)
live_has_suffix :: proc(path:string,suffixes:..string) -> bool {
    lower:=strings.to_lower(path,context.temp_allocator)
    for x in suffixes {if strings.has_suffix(lower,x) {return true}}
    return false
}

// The assets folder relative to the project's root, "" when outside it.
@(private)
live_assets_prefix :: proc(s:^Session) -> string {
    root,assets:=s.project_root,s.assets_root
    if root=="" || len(assets)<=len(root)+1 || !strings.has_prefix(assets,root) || assets[len(root)]!='/' {return ""}
    return assets[len(root)+1:]
}

// Apply the same portable names and source roots as the project and the guest stage.
@(private)
live_path_check :: proc(s:^Session,kind:Live_Kind,path:string) -> string {
    if len(path)>LIVE_PATH_BYTES || !live_stage_path_valid(path) {return "invalid project path"}
    prefix:=live_assets_prefix(s)
    inside:=prefix!="" && len(path)>len(prefix)+1 && strings.has_prefix(path,prefix) && path[len(prefix)]=='/'
    code:=live_has_suffix(path,".odin",".slang")
    switch kind {
    case .Code:
        if inside || !live_stage_code_path(path) {return "only Odin sources in game/ or editor/ are accepted"}
    case .Import:
        if code || !inside {return "an import writes files inside the assets folder, and no code"}
    }
    return ""
}

// The folder a file of kind is relative to, and the file relative to it.
@(private)
live_place :: proc(s:^Session,kind:Live_Kind,path:string) -> (root,relative:string) {
    if kind==.Code {return s.project_root,path}
    return s.assets_root,path[len(live_assets_prefix(s))+1:]
}

// Whether the file at relative under root is there, and why it cannot be
// written: a folder on the way that is a link or a file, or a target that is
// no plain file. Links are never followed.
@(private)
live_target :: proc(root,relative:string) -> (here:bool,why:string) {
    for i in 1..<len(relative) {
        if relative[i]!='/' {continue}
        info,e:=os.lstat(fmt.tprintf("%s/%s",root,relative[:i]),context.temp_allocator)
        if e!=nil {return false,""}
        if info.type==.Symlink {return false,"a folder on its way is a link"}
        if info.type!=.Directory {return false,"a folder on its way is a file"}
    }
    info,e:=os.lstat(fmt.tprintf("%s/%s",root,relative),context.temp_allocator)
    if e!=nil {return false,""}
    if info.type!=.Regular {return true,"it is a link or a folder"}
    return true,""
}

// What a file of the project holds now, in the temporary allocator: an
// import as the registry holds it (a change of the session not written yet
// included), code on disk.
@(private)
live_current :: proc(s:^Session,kind:Live_Kind,path:string) -> (data:[]u8,here:bool,why:string) {
    root,relative:=live_place(s,kind,path)
    if here,why=live_target(root,relative);why!="" {return}
    if kind==.Import {
        r:=files_registry(s)
        if r==nil {return nil,false,"the editor has no assets"}
        present,read:bool
        data,present,read=history.file_contents(r,asset.registry_file_path(r,relative,context.temp_allocator),context.temp_allocator)
        if present && !read {return nil,true,"it could not be read"}
        return data,present,""
    }
    if !here {return}
    e:os.Error
    if data,e=os.read_entire_file(fmt.tprintf("%s/%s",root,relative),context.temp_allocator);e!=nil {return nil,true,"it could not be read"}
    return
}

// Why a file of a proposal would overwrite what its author did not see.
@(private)
live_stale :: proc(s:^Session,kind:Live_Kind,f:Live_File) -> string {
    data,here,why:=live_current(s,kind,f.path)
    if why!="" {return why}
    if f.before=={} {return here?"it was created since":""}
    if !here {return "it was removed since"}
    if store.address_of_bytes(data)!=f.before {return "it changed since"}
    return ""
}

// ---------------------------------------------------------------- the guest

// Offers files to the host of the session this editor joined: "" when the
// message is on its way, else why not. The bytes and paths of changes are
// read before it returns. before: zero for a new file, else
// store.address_of_bytes of the bytes it replaces.
live_submit :: proc(s:^Session,kind:Live_Kind,changes:[]Live_Change) -> string {
    st:=collab_state(s)
    if st==nil || st.role!=.Guest || st.phase!=.Joined {return "this editor is no guest of a session"}
    if st.role_in_repo<.Writer {return "you only read this repository: the host takes no files from you"}
    if kind!=.Code && kind!=.Import {return "the kind of the files is unknown"}
    if len(changes)==0 || len(changes)>LIVE_CHANGES {return fmt.tprintf("a proposal holds 1 to %d files",LIVE_CHANGES)}
    total:=0
    for c,i in changes {
        if why:=live_path_check(s,kind,c.path);why!="" {return fmt.tprintf("%s: %s",c.path,why)}
        for o in changes[:i] {if strings.equal_fold(o.path,c.path) {return fmt.tprintf("%s is twice in the proposal",c.path)}}
        if len(c.data)>LIVE_PROPOSAL_BYTES-total {return fmt.tprintf("a proposal holds up to %d MiB",LIVE_PROPOSAL_BYTES>>20)}
        total+=len(c.data)
    }
    if st.live.sent_count==LIVE_SENT {
        copy(st.live.sent[:],st.live.sent[1:])
        st.live.sent_count-=1
    }
    st.live.sent_ids+=1
    capacity:=16
    for c in changes {capacity+=20+len(c.path)+len(c.before)+len(c.data)}
    bytes,e:=make([]u8,capacity)
    if e!=nil {return "there is no memory for the proposal"}
    w:serial.Writer
    serial.writer_init_fixed(&w,bytes)
    serial.write_scalar(&w,u8(Collab_Message.Proposal))
    serial.write_scalar(&w,st.live.sent_ids)
    serial.write_scalar(&w,u8(kind))
    serial.write_scalar(&w,u16(len(changes)))
    for c in changes {
        before:=c.before
        serial.write_string(&w,c.path)
        serial.write_bytes(&w,before[:])
        serial.write_varint(&w,u64(len(c.data)))
        serial.write_bytes(&w,c.data)
    }
    if w.overflow>0 {
        delete(bytes)
        return "the proposal could not be written"
    }
    append(&st.peers[0].out,bytes[:w.count])
    st.live.sent[st.live.sent_count]={id=st.live.sent_ids,kind=kind,files=len(changes)}
    st.live.sent_count+=1
    return ""
}

// ---------------------------------------------------------------- the messages

@(private)
live_receive :: proc(s:^Session,st:^Collab_State,from:int,kind:Collab_Message,data:[]u8,r:^serial.Reader) {
    if st.phase!=.Joined {return}
    if kind==.Proposal_Answer {
        if st.role!=.Guest {return}
        id:=serial.read_u32(r)
        state:=Live_State(serial.read_u8(r))
        reason:=serial.read_string(r)
        if r.failed || state!=.Accepted && state!=.Rejected {return}
        for &x in st.live.sent[:st.live.sent_count] {
            if x.id!=id || x.state!=.Waiting {continue}
            x.state=state
            x.reason_length=copy(x.reason[:],reason)
            word:=x.kind==.Code?"code":"import"
            if state==.Accepted {notify(s,fmt.tprintf("The host accepted your %s",word))} else {notify(s,fmt.tprintf("The host rejected your %s: %s",word,reason))}
        }
        return
    }
    if st.role!=.Host || from<=0 {return}
    peer:=&st.peers[from]
    if !peer.joined {return}
    their:=serial.read_u32(r)
    if r.failed {return}
    if !collab_writes(peer) {
        live_answer_send(st,from,their,.Rejected,"you only read this repository")
        return
    }
    p,why:=live_parse(s,data)
    if why!="" {
        live_answer_send(st,from,their,.Rejected,why)
        return
    }
    each:=0
    for &x in st.live.pending {
        if x.client!=peer.client {continue}
        each+=1
        if x.their==their {why="it is waiting already"}
    }
    switch {
    case why!="":
    case len(st.live.pending)>=LIVE_PROPOSALS: why="the host has too many proposals waiting"
    case each>=LIVE_PROPOSALS_EACH:            why=fmt.tprintf("you have %d proposals waiting already",each)
    case len(p.message)>LIVE_HELD_BYTES-st.live.held: why="the host holds too many bytes of proposals"
    }
    if why!="" {
        live_proposal_free(&p)
        live_answer_send(st,from,their,.Rejected,why)
        return
    }
    st.live.ids+=1
    p.id,p.key,p.client=st.live.ids,peer.key,peer.client
    p.name,p.name_length=peer.name,peer.name_length
    append(&st.live.pending,p)
    st.live.held+=len(p.message)
    notify(s,fmt.tprintf("%s proposes %d %s files: review them in Session",string(peer.name[:peer.name_length]),len(p.files),p.kind==.Code?"code":"imported"))
}

// A Proposal whole and checked, its files views into its own copy of data.
@(private)
live_parse :: proc(s:^Session,data:[]u8) -> (p:Live_Proposal,why:string) {
    if len(data)>LIVE_PROPOSAL_BYTES+LIVE_CHANGES*(LIVE_PATH_BYTES+64)+64 {return {},"the proposal is too large"}
    p.message=slice_clone(data)
    r:=serial.reader_init(p.message)
    serial.read_u8(&r)
    p.their=serial.read_u32(&r)
    kind:=serial.read_u8(&r)
    count:=int(serial.read_u16(&r))
    p.kind=Live_Kind(kind)
    switch {
    case r.failed:                             why="the proposal is cut"
    case kind>u8(max(Live_Kind)):              why="the kind of the files is unknown"
    case count==0 || count>LIVE_CHANGES:       why=fmt.tprintf("a proposal holds 1 to %d files",LIVE_CHANGES)
    }
    if why!="" {
        live_proposal_free(&p)
        return
    }
    p.files=make([]Live_File,count)
    total:=0
    for &f,i in p.files {
        f.path=serial.read_string(&r)
        copy(f.before[:],serial.read_bytes(&r,len(f.before)))
        size:=serial.read_count(&r,1)
        f.data=serial.read_bytes(&r,size)
        total+=size
        if r.failed {why="the proposal is cut";break}
        if total>LIVE_PROPOSAL_BYTES {why="the proposal is too large";break}
        if why=live_path_check(s,p.kind,f.path);why!="" {why=fmt.tprintf("%s: %s",f.path,why);break}
        for o in p.files[:i] {if strings.equal_fold(o.path,f.path) {why=fmt.tprintf("%s is twice in the proposal",f.path)}}
        if why!="" {break}
    }
    if why=="" && serial.reader_remaining(&r)>0 {why="the proposal has bytes past its files"}
    if why!="" {live_proposal_free(&p)}
    return
}

@(private)
live_answer_send :: proc(st:^Collab_State,to:int,their:u32,state:Live_State,reason:string) {
    if to<=0 || to>=COLLAB_PEERS || !st.peers[to].used {return}
    w:serial.Writer
    collab_begin(&w,.Proposal_Answer,64+len(reason))
    serial.write_scalar(&w,their)
    serial.write_scalar(&w,u8(state))
    serial.write_string(&w,reason[:min(len(reason),LIVE_REASON_BYTES)])
    collab_queue(&st.peers[to],serial.writer_bytes(&w))
}

// The peer the author of a proposal is now, while it writes in the
// repository: -1 when it left or lost write access.
@(private)
live_author :: proc(st:^Collab_State,p:^Live_Proposal) -> int {
    for &peer,i in st.peers {
        if i>0 && peer.used && peer.client==p.client && peer.key==p.key && collab_writes(&peer) {return i}
    }
    return -1
}

@(private)
live_find :: proc(st:^Collab_State,id:int) -> int {
    if st==nil {return -1}
    for &p,i in st.live.pending {if p.id==id {return i}}
    return -1
}

// ---------------------------------------------------------------- review

// The host accepts or rejects a proposal waiting: "" when done, else why not.
// Accepting writes every file or, when one fails a check, none; the proposal
// then stays waiting. reason: what a rejection tells its author.
live_review :: proc(s:^Session,id:int,answer:Live_Answer,reason:="") -> string {
    st:=collab_state(s)
    if st==nil || st.role!=.Host || st.phase==.Ended {return "this editor hosts no session"}
    at:=live_find(st,id)
    if at<0 {return fmt.tprintf("no proposal %d waits",id)}
    p:=&st.live.pending[at]
    author:=live_author(st,p)
    if answer==.Reject {
        live_answer_send(st,author,p.their,.Rejected,reason!=""?reason:"the host rejected it")
        live_drop(st,at)
        return ""
    }
    if author<0 {return "its author is no longer in the session with write access: reject it"}
    if p.kind==.Import {
        if why:=import_busy(s);why!="" {return why}
    }
    for f in p.files {
        if why:=live_path_check(s,p.kind,f.path);why!="" {return fmt.tprintf("%s: %s",f.path,why)}
        if why:=live_stale(s,p.kind,f);why!="" {return fmt.tprintf("%s: %s, which its author did not see: reject it",f.path,why)}
    }
    written:=0
    failed:=""
    for f in p.files {
        root,relative:=live_place(s,p.kind,f.path)
        if p.kind==.Import {
            r:=files_registry(s)
            if r==nil || !file_set(s,asset.registry_file_path(r,relative,context.temp_allocator),f.data) {failed=f.path;break}
        } else {
            target:=fmt.tprintf("%s/%s",root,relative)
            if slash:=strings.last_index_byte(target,'/');slash>0 {
                folder:=target[:slash]
                if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {failed=f.path;break}
            }
            // A folder made just now on the way is checked again: links are never followed.
            if _,why:=live_target(root,relative);why!="" || serial.file_write_atomic(target,f.data)!=.None {failed=f.path;break}
        }
        written+=1
    }
    name:=string(p.name[:p.name_length])
    if written>0 {kai_coauthor(s,p.key)}
    if written>0 && p.kind==.Code {st.build_pending=true}
    if failed!="" {
        why:=fmt.tprintf("%s could not be written; %d of %d files were",failed,written,len(p.files))
        live_answer_send(st,author,p.their,.Rejected,why)
        live_drop(st,at)
        return why
    }
    live_answer_send(st,author,p.their,.Accepted,"")
    if p.kind==.Code {
        notify(s,fmt.tprintf("Accepted %d code files from %s: Build compiles them",written,name))
    } else {
        notify(s,fmt.tprintf("Accepted %d imported files from %s",written,name))
    }
    live_drop(st,at)
    return ""
}

@(private)
live_drop :: proc(st:^Collab_State,at:int) {
    p:=&st.live.pending[at]
    st.live.held-=len(p.message)
    live_proposal_free(p)
    ordered_remove(&st.live.pending,at)
}

// The lines a file of a proposal changes, with 3 of context; up to
// LIVE_DIFF_BYTES.
@(private)
live_diff :: proc(old,new:[]u8,allocator:runtime.Allocator) -> string {
    if slice.contains(old,0) || slice.contains(new,0) {return strings.clone("(binary)",allocator)}
    if len(old)>LIVE_DIFF_TEXT || len(new)>LIVE_DIFF_TEXT {return strings.clone("(too large to compare)",allocator)}
    lines:=make([dynamic]diff.Line,context.temp_allocator)
    rows:=make([dynamic]diff.Row,context.temp_allocator)
    if _,e:=diff.lines(string(old),string(new),&lines,context.temp_allocator);e!=.None || diff.rows(lines[:],3,&rows)!=.None {return strings.clone("(could not be compared)",allocator)}
    b:=strings.builder_make(allocator)
    for row in rows {
        if strings.builder_len(b)>=LIVE_DIFF_BYTES {
            strings.write_string(&b,"... (cut)\n")
            break
        }
        if row.line<0 {
            fmt.sbprintf(&b,"@@ %d lines @@\n",row.skipped)
            continue
        }
        l:=lines[row.line]
        text:=l.op==.Remove?string(old):string(new)
        strings.write_byte(&b,l.op==.Add?'+':l.op==.Remove?'-':' ')
        strings.write_string(&b,text[l.start:l.end])
        strings.write_byte(&b,'\n')
    }
    return strings.to_string(b)
}

// ---------------------------------------------------------------- API

Api_Live_File :: struct {
    path:string `mirai:"label=Relative to the project's root"`,
    size:int,
    new:bool `mirai:"label=The file is not there yet"`,
    stale:string `mirai:"label=Why accepting would overwrite what its author did not see; empty: it still holds what they saw"`,
    diff:string `mirai:"label=With id: its lines with + and -, 3 of context, or (binary)"`,
}

Api_Live_Proposal :: struct {
    id:int `mirai:"label=What collab.review takes"`,
    kind:Live_Kind `mirai:"label=Code: game and editor Odin sources, which the host builds when it chooses; Import: files of the assets"`,
    author:[COLLAB_NAME_BYTES]u8 `mirai:"text"`,
    key:[64]u8 `mirai:"text,label=The author's device key in hex"`,
    author_here:bool `mirai:"label=The author is in the session with write access: it can be accepted"`,
    bytes:int,
    files:[]Api_Live_File,
}

Api_Live_Sent :: struct {
    kind:Live_Kind,
    files:int,
    state:Live_State,
    reason:string `mirai:"label=Why it was rejected"`,
}

Api_Collab_Proposals_Params :: struct {
    id:int `mirai:"optional,min=0,label=A proposal of pending whose files come with their diff; 0: none"`,
}

Api_Collab_Proposals :: struct {
    pending:[]Api_Live_Proposal `mirai:"label=The host: proposals of its guests waiting for an answer, oldest first"`,
    sent:[]Api_Live_Sent `mirai:"label=A guest: its last proposals and their answers, oldest first"`,
}

Api_Collab_Review_Params :: struct {
    id:int `mirai:"min=1,label=A proposal of pending of collab.proposals"`,
    answer:Live_Answer `mirai:"label=Accept: write its files, if each still holds what its author saw; Reject: drop it and tell its author"`,
    reason:[LIVE_REASON_BYTES]u8 `mirai:"text,optional,label=What a rejection tells the author"`,
}

@(private)
live_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="collab.proposals",summary="Files of code or of an import the guests of the session this editor hosts propose, waiting for review, each with whether it still holds what its author saw; with id, the diff of each file. A guest sees its own and their answers.",params=type_info_of(Api_Collab_Proposals_Params),result=type_info_of(Api_Collab_Proposals),flags={.Read_Only},run=api_collab_proposals})
    api_register(s,st,{name="collab.review",summary="Accepts or rejects a proposal of collab.proposals. Accepting writes every file only if its author is still in the session with write access and each file holds what they saw; accepted code is not built: the host builds when it chooses.",params=type_info_of(Api_Collab_Review_Params),result=type_info_of(Api_Collab_Proposals),flags={.Destructive},run=api_collab_review})
}

@(private)
api_collab_proposals_result :: proc(s:^Session,call:^api.Call,diff_of:int) {
    r:=api.call_result(call,Api_Collab_Proposals)
    st:=collab_state(s)
    if st==nil {return}
    a:=call.allocator
    r.pending=make([]Api_Live_Proposal,len(st.live.pending),a)
    for &p,i in st.live.pending {
        o:=&r.pending[i]
        o.id,o.kind,o.bytes=p.id,p.kind,len(p.message)
        base.text_set(o.author[:],string(p.name[:p.name_length]))
        key:=p.key
        vcs.hex_text(key[:],o.key[:])
        o.author_here=live_author(st,&p)>=0
        o.files=make([]Api_Live_File,len(p.files),a)
        for f,j in p.files {
            x:=&o.files[j]
            x.path,x.size,x.new=strings.clone(f.path,a),len(f.data),f.before=={}
            x.stale=strings.clone(live_stale(s,p.kind,f),a)
            if p.id==diff_of {
                old,_,_:=live_current(s,p.kind,f.path)
                x.diff=live_diff(old,f.data,a)
            }
        }
    }
    r.sent=make([]Api_Live_Sent,st.live.sent_count,a)
    for &x,i in st.live.sent[:st.live.sent_count] {
        r.sent[i]={kind=x.kind,files=x.files,state=x.state,reason=strings.clone(string(x.reason[:x.reason_length]),a)}
    }
}

@(private)
api_collab_proposals :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Proposals_Params)
    if params.id>0 && live_find(collab_state(s),params.id)<0 {
        api.call_fail(call,api.INVALID_PARAMS,fmt.tprintf("no proposal %d waits",params.id))
        return
    }
    api_collab_proposals_result(s,call,params.id)
}

@(private)
api_collab_review :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Review_Params)
    if why:=live_review(s,params.id,params.answer,base.text_get(params.reason[:]));why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    api_collab_proposals_result(s,call,0)
}

// ---------------------------------------------------------------- the Session popup

// The host: each proposal waiting with its files and Accept and Reject. A
// guest: its last proposals and their answers.
@(private)
share_proposals_build :: proc(s:^Session,st:^Collab_State) {
    if st.phase!=.Joined {return}
    g:=s.gui
    ctx:=g.ctx
    muted:=ui.tone(ctx,"text_muted")
    label:=ui.metric(ctx,"font_label")
    if st.role==.Guest {
        if st.live.sent_count==0 {return}
        share_caption(ctx,"YOUR PROPOSALS")
        for &x in st.live.sent[:st.live.sent_count] {
            word:=x.kind==.Code?"Code":"Import"
            text:=fmt.tprintf("%s, %d files: waiting",word,x.files)
            switch x.state {
            case .Waiting:
            case .Accepted: text=fmt.tprintf("%s, %d files: accepted",word,x.files)
            case .Rejected: text=fmt.tprintf("%s, %d files: rejected, %s",word,x.files,string(x.reason[:x.reason_length]))
            }
            ui.text(ctx,text,ui.prose(ctx,label,x.state==.Rejected?ui.tone(ctx,"danger_soft"):muted))
        }
        return
    }
    if len(st.live.pending)==0 {return}
    share_caption(ctx,"PROPOSALS")
    for &p in st.live.pending {
        ui.id_push(ctx,ui.id(ctx,"share_proposal",p.id))
        word:=p.kind==.Code?"code":"an import"
        ui.text(ctx,fmt.tprintf("%s proposes %s (%d %s)",string(p.name[:p.name_length]),word,len(p.files),len(p.files)==1?"file":"files"),ui.prose(ctx,11,ui.tone(ctx,"text")))
        for f,j in p.files {
            if j==4 {
                ui.label(ctx,fmt.tprintf("and %d more",len(p.files)-4),label,muted,0)
                break
            }
            ui.text(ctx,fmt.tprintf("%s (%s)",f.path,f.before=={}?"new":"changed"),ui.prose(ctx,label,muted))
        }
        answer:Maybe(Live_Answer)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(26),gap=6,align_y=.Center}) {
            height:=ui.metric(ctx,"control")
            if ui.button(ctx,ui.id(ctx,"accept"),{label="Accept",variant="accent",width=-1,height=height,size=11,center=true,disabled=live_author(st,&p)<0}).clicked {answer=.Accept}
            if ui.button(ctx,ui.id(ctx,"reject"),{label="Reject",variant="field",width=-1,height=height,size=11,center=true}).clicked {answer=.Reject}
        }
        ui.id_pop(ctx)
        if a,ok:=answer.?;ok {
            if why:=live_review(s,p.id,a);why!="" {notify(s,why)}
            break
        }
    }
    ui.spacer(ctx,-1,2)
}
