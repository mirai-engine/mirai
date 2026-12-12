package editor

import "core:strings"
import "mirai:asset"
import vcs "mirai:kai"
import wire "mirai:net"
import "mirai:std/serial"
import "mirai:store"

// The asset files edited in a session travel with it: a material an agent
// changed, a texture painted, a file undone. Each end puts what changed of its
// own in its store and sends its address; the others fetch the chunks their
// stores lack from it (collab_chunks.odin), and then put it in the memory of
// their registries: the host passes it on once it has it, and writes it; a
// guest holds it while it is in. A file of an edit still open (a stroke being
// painted) up to COLLAB_INLINE_MAX goes with its bytes instead, which nothing
// stores. After the scene a new guest gets every path changed since the
// shared revision, even when the host has already written it.

COLLAB_INLINE_MAX :: 256<<10

// A file another end changed whose chunks are being fetched.
@(private)
Collab_Fetch :: struct {
    path:string,         // in the registry
    address:store.Hash,
    origin:int,          // who changed it
    from:int,            // the peer its chunks are asked of
    connection:wire.Connection, // a new occupant of the slot cannot finish the fetch
    size:u64,
    id:u32,              // of the Get it waits for
    asking,lacked:bool,
    message:[]u8,        // the File message, which the host passes on once it has the file
}

COLLAB_HOST_FILES :: "Only the host can add, move, rename or delete project files. Ask the host or propose an import."
COLLAB_HOST_SCENE :: "Only the host can switch scenes. Ask the host or leave the session first."
COLLAB_HOST_SETTINGS :: "Only the host can change project settings and plugins."

@(private)
collab_files_free :: proc(st:^Collab_State) {
    for path in st.files_out {delete(path)}
    delete(st.files_out)
    for path in st.changed_files {delete(path)}
    delete(st.changed_files)
    st.files_out,st.changed_files=nil,nil
}

// File messages address only the project's asset folder, never a mount or link.
@(private)
collab_file_path :: proc(r:^asset.Registry,path:string,existing:=false) -> bool {
    if r==nil || r.root=="" || !live_stage_path_valid(path) || content_mounted(r,path) {return false}
    here,why:=live_target(r.root,path)
    if why!="" {return false}
    if existing {
        if held,found:=asset.registry_memory_find(r,path);found {return !held.removed}
        return here
    }
    return true
}

// Writers edit existing assets. Imports and changes to the project's files
// have their own approval flow. The shared scene travels through the journal.
@(private)
collab_file_editable :: proc(s:^Session,r:^asset.Registry,path:string) -> bool {
    file,ok:=asset.registry_find_path(r,path)
    return ok && file.state==.Asset && file.id!={} && (s.document==nil || file.id!=s.document.id)
}

@(private)
collab_file_local :: proc(s:^Session,path:string,remove:bool) -> bool {
    if collab_can_open(s) {return true}
    st:=collab_state(s)
    if st!=nil && st.applying_file {return true}
    if st==nil || st.phase!=.Joined || st.role_in_repo<.Writer {
        notify(s,"Only writers can edit assets in this session")
        return false
    }
    r:=files_registry(s)
    relative,inside:=asset.registry_relative(r,path)
    if remove || !inside || !collab_file_path(r,relative,existing=true) || !collab_file_editable(s,r,relative) {
        notify(s,COLLAB_HOST_FILES)
        return false
    }
    return true
}

// The next send takes the newest state of each path. Explicit removals
// distinguish a case-only rename even on a case-insensitive file system.
@(private)
collab_file_changed :: proc(s:^Session,relative:string,removed:=false) {
    st:=collab_state(s)
    if st==nil || relative=="" || relative[0]=='.' {return}
    if st.phase!=.Joined && !(st.role==.Host && st.phase==.Updating) {return}
    if st.role==.Host {
        if st.changed_files==nil {st.changed_files=make(map[string]bool)}
        if relative in st.changed_files {st.changed_files[relative]=removed}
        else {st.changed_files[strings.clone(relative)]=removed}
    }
    if st.applying_file || st.role==.Guest && st.role_in_repo<.Writer {return}
    collab_fetch_cancel(st,relative)
    for known in st.files_out {if known==relative {return}}
    append(&st.files_out,strings.clone(relative))
}

// What a file holds now, for the others: who sent it, its path, whether it is
// there, and its size and either its bytes (File_Inline, of an edit still
// open) or the address it has in the store, which this end serves. Not ok
// when it cannot be read or put.
@(private)
collab_file_payload :: proc(s:^Session,st:^Collab_State,relative:string) -> (payload:[]u8,present,ok:bool) {
    r:=files_registry(s)
    if s.store.root=="" || !collab_file_path(r,relative) {return}
    data,read:[]u8
    defer delete(read)
    present=!st.changed_files[relative]
    if held,found:=asset.registry_memory_find(r,relative);found {
        data,present=held.data,!held.removed
    } else if present {
        // The history's undo size limit does not apply to a flushed file.
        e:serial.File_Error
        read,e=serial.file_read(asset.registry_file_path(r,relative,context.temp_allocator))
        if e!=.None && e!=.Not_Found {return}
        data,present=read,e==.None
    }
    if st.role==.Guest && (!present || !collab_file_editable(s,r,relative)) {return}
    inline:=present && s.edits!=nil && s.edits.open && len(data)<=COLLAB_INLINE_MAX
    address:store.Hash
    if present && !inline {
        e:store.Error
        if address,e=store.put(&s.store,data);e!=.None || store.commit(&s.store)!=.None {return}
        collab_serve(s,st,address)
    }
    w:serial.Writer
    collab_begin(&w,inline?.File_Inline:.File,len(relative)+64+(inline?len(data):0))
    serial.write_scalar(&w,st.self)
    serial.write_string(&w,relative)
    serial.write_scalar(&w,u8(present))
    serial.write_scalar(&w,u64(len(data)))
    if inline {serial.write_bytes(&w,data)} else {serial.write_bytes(&w,address[:])}
    return serial.writer_bytes(&w),present,w.overflow==0
}

@(private)
collab_files_send :: proc(s:^Session,st:^Collab_State) {
    for relative in st.files_out {
        if payload,_,ok:=collab_file_payload(s,st,relative);ok {
            if st.role==.Guest {
                collab_queue(&st.peers[0],payload)
            } else {
                for &peer,i in st.peers {
                    if i!=0 && collab_editor_peer(&peer) {collab_queue(&peer,payload)}
                }
            }
        }
        delete(relative)
    }
    clear(&st.files_out)
}

// A move removes the old id before installing that id at the new path.
@(private)
collab_files_join :: proc(s:^Session,st:^Collab_State,peer:^Collab_Peer) {
    r:=files_registry(s)
    if r==nil {return}
    puts:=make([dynamic][]u8,context.temp_allocator)
    send :: proc(s:^Session,st:^Collab_State,peer:^Collab_Peer,path:string,puts:^[dynamic][]u8) {
        if payload,present,ok:=collab_file_payload(s,st,path);ok {
            if !present {collab_queue(peer,payload)}
            else {append(puts,payload)}
        }
    }
    for path in st.changed_files {send(s,st,peer,path,&puts)}
    for &held in r.memory {
        if held.path not_in st.changed_files {send(s,st,peer,held.path,&puts)}
    }
    for payload in puts {collab_queue(peer,payload)}
}

@(private)
collab_file_sender :: proc(st:^Collab_State,from,origin:int) -> bool {
    if st.phase!=.Joined || origin>=COLLAB_PEERS || origin==int(st.self) {return false}
    if st.role==.Guest {return from==0 && st.peers[0].used}
    if st.role!=.Host || from<=0 || from!=origin {return false}
    peer:=&st.peers[from]
    return peer.used && peer.admitted && collab_writes(peer)
}

@(private)
collab_fetch_active :: proc(st:^Collab_State,f:^Collab_Fetch) -> bool {
    return st.peers[f.from].connection==f.connection && collab_file_sender(st,f.from,f.origin)
}

// A file from another end: removed or put at once when it is here or came
// with its bytes, else its chunks are fetched from the end that told of it,
// and then the whole one changes here as there.
@(private)
collab_file_receive :: proc(s:^Session,st:^Collab_State,from:int,kind:Collab_Message,message:[]u8,r:^serial.Reader) {
    origin:=int(serial.read_u8(r))
    relative:=serial.read_string(r)
    flag:=serial.read_u8(r)
    present:=flag==1
    size:=serial.read_u64(r)
    inline:=kind==.File_Inline
    bytes:[]u8
    address:store.Hash
    if inline {bytes=serial.read_bytes(r,int(min(size,COLLAB_INLINE_MAX+1)))} else {copy(address[:],serial.read_bytes(r,len(address)))}
    sender:=max(from,0)
    if r.failed || serial.reader_remaining(r)!=0 || flag>1 {return}
    if from < -1 || !collab_file_sender(st,sender,origin) {return}
    if inline && (size>COLLAB_INLINE_MAX || !present) {return}
    if !inline && present && (address=={} || size>u64(max(int)/2)) {return}
    if !present && (address!={} || size!=0) {return}
    registry:=files_registry(s)
    if !collab_file_path(registry,relative,existing=st.role==.Host) {return}
    if st.role==.Host && (!present || !collab_file_editable(s,registry,relative)) {return}
    if inline {
        if collab_file_put(s,st,origin,relative,true,bytes,message) {collab_fetch_cancel(st,relative)}
        return
    }
    if !present || asset.object_whole(&s.store,address) {
        if collab_file_apply(s,st,origin,relative,present,address,size,message) {collab_fetch_cancel(st,relative)}
        return
    }
    collab_fetch_cancel(st,relative)
    append(&st.fetches,Collab_Fetch{path=strings.clone(relative),address=address,size=size,origin=origin,
        from=sender,connection=st.peers[sender].connection,message=st.role==.Host?slice_clone(message):nil})
}

@(private)
collab_fetch_cancel :: proc(st:^Collab_State,path:string) {
    for &f,k in st.fetches {
        if f.path!=path {continue}
        collab_fetch_free(&f)
        ordered_remove(&st.fetches,k)
        return
    }
}

@(private)
slice_clone :: proc(bytes:[]u8) -> []u8 {
    out:=make([]u8,len(bytes))
    copy(out,bytes)
    return out
}

@(private)
collab_fetch_free :: proc(f:^Collab_Fetch) {
    delete(f.path)
    delete(f.message)
}

// Each fetch asks for what its store lacks of the file, one Get at a time,
// and is applied once it is whole; one whose end left or did not serve it is told.
@(private)
collab_files_poll :: proc(s:^Session,st:^Collab_State) {
    for k:=0;k<len(st.fetches); {
        f:=&st.fetches[k]
        peer:=&st.peers[f.from]
        if !collab_fetch_active(st,f) {
            collab_fetch_free(f)
            ordered_remove(&st.fetches,k)
            continue
        }
        if f.asking {k+=1;continue}
        lacking:=make([dynamic]store.Hash,context.temp_allocator)
        walked:=collab_lacking(&s.store,f.address,&lacking)
        if walked && len(lacking)==0 {
            collab_file_apply(s,st,f.origin,f.path,true,f.address,f.size,f.message)
        } else if walked && !f.lacked {
            st.chunk_ids+=1
            f.id,f.asking=st.chunk_ids,true
            collab_chunk_get(peer,f.id,lacking[:])
            k+=1
            continue
        } else {
            notify(s,strings.concatenate({f.path," did not arrive from the session: the editor that changed it left or no longer has it"},context.temp_allocator))
        }
        collab_fetch_free(f)
        ordered_remove(&st.fetches,k)
    }
}

// Puts the file of the store in the registry as the other end has it.
@(private)
collab_file_apply :: proc(s:^Session,st:^Collab_State,origin:int,relative:string,present:bool,address:store.Hash,size:u64,message:[]u8) -> bool {
    data:[]u8
    defer delete(data)
    if present {
        e:vcs.Error
        if data,e=vcs.file_bytes(&s.store,address,limit=i64(size));e!=.None || u64(len(data))!=size {return false}
    }
    if !collab_file_put(s,st,origin,relative,present,data,message) {return false}
    if st.role==.Host {collab_serve(s,st,address)}
    return true
}

// Validate again after a fetch: the host may have moved or replaced the
// file in the meantime. Only a successful write earns credit or travels.
@(private)
collab_file_put :: proc(s:^Session,st:^Collab_State,origin:int,relative:string,present:bool,data:[]u8,message:[]u8) -> bool {
    registry:=files_registry(s)
    if !collab_file_path(registry,relative,existing=st.role==.Host) {return false}
    if st.role==.Host {
        if !present || !collab_file_editable(s,registry,relative) {return false}
        file,_:=asset.registry_find_path(registry,relative)
        a:asset.Asset
        if asset.asset_open(&a,data)!=.None {return false}
        defer asset.asset_close(&a)
        h:=a.blob.header
        if h.id!=file.id || h.owner!=file.owner || h.flags!=file.flags ||
           h.kind!=file.kind || h.kind_version!=file.kind_version {return false}
        // A reimport requires approval even if it would keep the same id.
        types:=&s.app.assets.types
        source,e:=asset.import_info(&a,types)
        if e!=.None || (source!=nil)!=(.Cooked in h.flags) {return false}
        if source!=nil {
            previous:asset.Asset
            if !asset_read(s,relative,&previous,context.allocator) {return false}
            defer asset.asset_close(&previous)
            old,error:=asset.import_info(&previous,types)
            if error!=.None || old==nil || old^!=source^ {return false}
        }
    }
    path:=asset.registry_file_path(registry,relative,context.temp_allocator)
    if path=="" {return false}
    st.applying_file=true
    written:=file_set(s,path,data,!present)
    st.applying_file=false
    if !written || st.role!=.Host {return written}
    kai_coauthor(s,st.peers[origin].key)
    for &peer,i in st.peers {
        if i!=0 && i!=origin && collab_editor_peer(&peer) {collab_queue(&peer,message)}
    }
    return true
}
