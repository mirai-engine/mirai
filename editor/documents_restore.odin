package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:std/serial"

Documents_Restore :: struct {
    active:int,
    tabs:[dynamic]Document_Restore,
    assets:[dynamic]string, // the asset documents, by their path in the registry or that of the source of a program
    asset:int,              // the one in front; -1: a scene
}

Document_Restore :: struct {
    path,selection:string, // path: empty for a document without a file yet
    orbit:Orbit,
    preview_sun:bool,
}

// The tabs, for the editor a restart starts: their files hold the documents.
// Written under folder, where documents_restore reads and removes it.
documents_save_restart :: proc(s:^Session,folder:string) -> (file:string,ok:bool) {
    data,encoded:=documents_snapshot(s,context.temp_allocator)
    if !encoded {return "",false}
    file=project.path(folder,"restart-documents.json",allocator=context.temp_allocator)
    return file,serial.file_write_atomic(file,data)==.None
}

@(private)
documents_snapshot :: proc(s:^Session,allocator:runtime.Allocator) -> ([]u8,bool) {
    documents_ensure(s)
    saved:=Documents_Restore{active=s.active_document,asset=s.asset_shown-1}
    temp:=context.temp_allocator
    saved.tabs.allocator,saved.assets.allocator=temp,temp
    if resize(&saved.tabs,len(s.documents))!=nil {return nil,false}
    if resize(&saved.assets,len(s.asset_documents))!=nil {return nil,false}
    for &d,index in s.asset_documents {
        path,error:=strings.clone(asset_document_path(s,&d),temp)
        if error!=nil {return nil,false}
        saved.assets[index]=path
    }
    for &tab,index in s.documents {
        // Read parked tabs without activating them, which follows changes on disk.
        parked:=index!=s.active_document
        if parked {document_tab_exchange(s,&tab)}
        defer if parked {document_tab_exchange(s,&tab)}
        if document_flush(s)!=.None {return nil,false}
        path,error:=strings.clone(document_path(s.document),temp)
        if error!=nil {return nil,false}
        saved.tabs[index]={path,selected_ids(s),s.viewport.orbit,s.viewport.preview_sun}
    }
    return serial.text_encode(saved,.Line,allocator)
}

// The tabs a file lists, the first in the tab in front. "" or why not all of
// them came back.
documents_restore :: proc(s:^Session,file:string) -> string {
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil {return fmt.tprintf("%s could not be read: %s",file,os.error_string(error))}
    _=os.remove(file)
    return documents_restore_data(s,data)
}

@(private)
documents_restore_data :: proc(s:^Session,data:[]u8) -> string {
    saved:Documents_Restore
    if serial.text_decode(string(data),&saved,context.temp_allocator)!="" || len(saved.tabs)==0 {return "The saved project lists no tabs"}
    documents_ensure(s)
    first:=s.active_document
    for tab,index in saved.tabs {
        if index>0 && !document_tab_new(s) {return fmt.tprintf("%s could not be opened in a new tab",tab.path)}
        if tab.path!="" {
            if failure:=scene_open(s,tab.path);failure!=.None {return fmt.tprintf("%s: %s",tab.path,document_error_text(failure))}
        }
        s.viewport.orbit,s.viewport.preview_sun=tab.orbit,tab.preview_sun
        select_ids(s,tab.selection)
    }
    document_activate(s,first+clamp(saved.active,0,len(saved.tabs)-1))
    // The asset documents open again; one whose asset is gone does not.
    for path,index in saved.assets {
        opened:=false
        if asset.registry_outside(path) {
            opened=asset_document_open_program(s,path)
        } else if record,found:=asset.registry_find_path(&s.app.assets.registry,path);found {
            opened=asset_document_open(s,record.id)
        }
        if !opened && saved.asset>=index {saved.asset-=1}
    }
    s.requests-={.Asset_Switch}
    if saved.asset>=0 {asset_document_activate(s,saved.asset)}
    return ""
}
