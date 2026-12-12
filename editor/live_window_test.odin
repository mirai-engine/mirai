package editor

import "core:os"
import "core:testing"
import "mirai:core"
import "mirai:editor/api"
import "mirai:project"
import "mirai:std/base"

@(test)
joining_flushes_parked_documents_and_keeps_the_active_tab_on_failure :: proc(t:^testing.T) {
    f:=new(Prefab_Fixture);defer free(f)
    if !prefab_fixture_init(t,f,"live-flush") {return}
    defer prefab_fixture_destroy(f)
    s:=&f.s
    documents_ensure(s)
    defer documents_free(s)
    testing.expect_value(t,live_flush(s),"")
    entity_create(s,{name="Original",named=true})
    core.world_settle(edited_world(s))
    testing.expect(t,live_flush(s)!="","A changed, untitled scene has no file to return to")
    if !testing.expect_value(t,document_file_give(s,"original.scene"),Document_Error.None) {return}
    testing.expect_value(t,live_flush(s),"")
    testing.expect(t,os.is_file(document_file(s.document)))
    local:=s.edit_world
    if !testing.expect(t,document_tab_new(s)) {return}
    scene_new(s,true)
    defer document_activate(s,0)
    root:=test_only_root(edited_world(s))
    testing.expect(t,entity_rename(s,root,"Workshop"))
    if !testing.expect(t,document_activate(s,0)) {return}
    testing.expect(t,live_flush(s)!="","A parked untitled prefab cannot be discarded")
    testing.expect(t,s.active_document==0 && s.edit_world==local)
    document_tab_exchange(s,&s.documents[1])
    testing.expect_value(t,document_file_give(s,"workshop.scene"),Document_Error.None)
    document_tab_exchange(s,&s.documents[1])
    testing.expect_value(t,live_flush(s),"")
    testing.expect(t,s.active_document==0 && s.edit_world==local)
    testing.expect(t,os.is_file(document_file(&s.documents[1].document)))
    data,ok:=documents_snapshot(s,context.allocator)
    if !testing.expect(t,ok) {return}
    defer delete(data)
    document_activate(s,1)
    document_close_active(s)
    testing.expect_value(t,documents_restore_data(s,data),"")
    testing.expect(t,len(s.documents)==2 && s.active_document==0 && s.edit_world==local)
    testing.expect(t,len(s.edits.steps)==0 && len(s.documents[1].edits.steps)==0)
    testing.expect(t,document_activate(s,1))
    restored:=edited_world(s)
    testing.expect_value(t,entity_name(restored,test_only_root(restored)),"Workshop")
}

@(test)
the_window_keeps_its_rpc_listener_and_port_file_across_projects :: proc(t:^testing.T) {
    owner:Editor_Window
    defer api_destroy(owner.api)
    local:=new(Prefab_Fixture);defer free(local)
    if !prefab_fixture_init(t,local,"window-local") {return}
    defer prefab_fixture_destroy(local)
    checkout:=new(Prefab_Fixture);defer free(checkout)
    if !prefab_fixture_init(t,checkout,"window-guest") {return}
    defer prefab_fixture_destroy(checkout)
    visit:Live_Open
    checkout.s.live=&visit
    options:=Options{headless=true,no_gpu=true,api_port_any=true}
    file:=project.path(local.root,".mirai",api.PORT_FILE,allocator=context.temp_allocator)
    guest_file:=project.path(checkout.root,".mirai",api.PORT_FILE,allocator=context.temp_allocator)
    port:=0
    for f in ([3]^Prefab_Fixture{local,checkout,local}) {
        s:=&f.s
        s.api,s.project_root,s.headless,s.has_project=&f.editor.api,f.root,true,true
        if !testing.expect(t,services_open(s,options,&owner)) {return}
        st:=api_state(s)
        if port==0 {port=api_port(s)}
        testing.expect(t,port>0 && api_port(s)==port && st.manual && st.server.user==s)
        testing.expect(t,st.entries[0].session==s && st.count>0)
        api_port_file_refresh(s)
        services_close(s,&owner)
        testing.expect(t,owner.api==st && s.api.state==nil)
        testing.expect(t,os.exists(file) && !os.exists(guest_file))
    }
    api_destroy(owner.api)
    owner.api=nil
    testing.expect(t,!os.exists(file))
}

@(test)
a_failed_checkout_returns_to_the_local_project_with_the_reason :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"live-failed")
    if folder=="" {return}
    options:=Options{project=folder,headless=true,no_gpu=true}
    checkout:=Live_Open{root=folder}
    owner:=Editor_Window{live=&checkout}
    code,next,change:=run(&owner,nil,&options,nil)
    testing.expect(t,code!=EDITOR_OK && next==nil && change && owner.failure[0]!=0)
    owner.live=nil
    _,_,change=run(&owner,nil,&options,nil)
    testing.expect(t,!change,"A missing local library must not loop")

    f:=new(Prefab_Fixture);defer free(f)
    if !prefab_fixture_init(t,f,"live-ended") {return}
    defer prefab_fixture_destroy(f)
    st:=new(Collab_State);defer free(st)
    st.phase,st.reason=.Ended,"Disconnected"
    f.editor.collab.state=st
    live_return_reason(&f.s,&owner)
    testing.expect_value(t,base.text_get(owner.failure[:]),st.reason)
    base.text_set(f.editor.collab.failure[:],"The rebuild failed")
    live_return_reason(&f.s,&owner)
    testing.expect_value(t,base.text_get(owner.failure[:]),"The rebuild failed")
    f.editor.collab.state=nil
}
