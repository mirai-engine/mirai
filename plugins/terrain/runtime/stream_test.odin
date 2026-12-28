package terrain

import "base:runtime"
import "core:fmt"
import "core:mem"
import scene "mirai:engine/scene"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"

// A world that plays, with what shows its terrains apart from the simulation.
@(private="file")
Stream :: struct {
    assets:host.Assets,
    app:host.App,
    w:Terrain_Test_World,
    fixed:Terrain_Resident,
    v:Terrain_Visual,
    settings:Terrain_Settings,
    view:core.View,
}

@(private="file")
stream_init :: proc(t:^testing.T,s:^Stream,root:string,threads:int,settings:Terrain_Settings) -> bool {
    context.allocator=runtime.heap_allocator()
    if !testing.expect(t,host.assets_init(&s.assets,{root=root,capacity=1024})) {return false}
    s.app={assets=&s.assets,allocator=context.allocator}
    if threads>0 && !testing.expect(t,jobs.system_init(&s.app.jobs,{threads=threads,allocator=context.allocator})) {return false}
    s.settings,s.view=settings,core.VIEW_DEFAULT
    s.view.size={1280,720}
    return terrain_test_world_init(t,&s.w)
}
@(private="file")
stream_free :: proc(s:^Stream,threads:int) {
    context.allocator=runtime.heap_allocator()
    terrain_visual_free(&s.v)
    terrain_resident_free(&s.fixed)
    work_wait(&s.w.data)
    terrain_test_world_free(&s.w)
    if threads>0 {jobs.system_destroy(&s.app.jobs)}
    host.assets_destroy(&s.assets)
}
// A frame: the tick, then what it shows.
@(private="file")
stream_call :: proc(t:^testing.T,s:^Stream,position:[3]f32) {
    context.allocator=runtime.heap_allocator()
    s.view.position=position
    source_place(&s.w,position)
    terrain_test_tick(&s.w,&s.fixed,&s.app,{playing=true,dt=1.0/60},s.view,s.settings)
    testing.expect(t,test_visual(&s.v,&s.w,&s.app,s.settings,s.view))
}
@(private="file")
stream_settle :: proc(t:^testing.T,s:^Stream,position:[3]f32) {
    for _ in 0..<512 {
        work_wait(&s.v.data)
        stream_call(t,s,position)
        if !work_busy(&s.v.data) && s.v.resident.stats.pending=={} {return}
    }
    testing.expectf(t,false,"it never settles: %v",s.v.resident.stats.pending)
}
// A Volume solid up to height, bumpy, in roots of 64 cells and chunks of 32.
@(private="file")
stream_source :: proc(t:^testing.T,root:string,id:base.Asset_Id,samples:[3]int,height:f32) {
    source:Source;testing.expect(t,source_make(&source,.Volume,samples,1,32));defer source_destroy(&source)
    testing.expect(t,grid_prepare(&source.field,{},samples-1,source.allocator))
    for z in 0..<samples.z {for y in 0..<samples.y {for x in 0..<samples.x {
        block_set(&source.field,{x,y,z},clamp(f32(y)-height-f32((x*7+z*3)%5)*0.3,-3,3))
    }}}
    grid_settle(&source.field,{},samples-1,source.allocator)
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%v.terrain",root,id[1]),id,&types),asset.Error.None)
}
@(private="file")
stream_owner :: proc(s:^Stream,id:base.Asset_Id,position:=[3]f32{}) -> core.Entity {
    owner:=core.create(&s.w.entities)
    core.add(&s.w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&s.w.worlds,owner,core.World_Transform{transform={position=position,rotation=1,scale=1}})
    core.add(&s.w.terrains,owner,Terrain{source=id})
    test_world_settle(&s.w.w)
    return owner
}

// The roots of a Volume that comes as the view moves are built in the
// background, so no wait of the main thread runs one, and a call holds no
// more of them than the cap, whatever the threads; a call that waits for
// what it shows has them as jobs of the frame. A root without a surface is
// built by none, and nothing under it is looked at but beside the simulation.
@(test)
roots_that_no_call_waits_for_are_built_in_the_background_a_few_at_a_time :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{381,1}
    // Of its three layers of roots those inside the middle one are all solid.
    stream_source(t,root,id,{257,193,257},150)
    for threads in ([2]int{0,7}) {
        s:=new(Stream);defer free(s)
        defer stream_free(s,threads)
        if !stream_init(t,s,root,threads,{resident_distance=100,samples=32<<20,chunks=65536}) {return}
        stream_owner(s,id)
        s.view.cut=true
        stream_call(t,s,{2000,0,0})
        s.view.cut=false
        s.v.resident.looked=true
        // More come as the view moves.
        for i in 1..<8 {stream_owner(s,id,{0,0,1000*f32(i)})}
        cap_:=max((threads+1)/WORK_COVERS_SHARE,WORK_COVERS_MIN)
        most:=0
        owner,source:=&s.v.resident.owners[0],&s.v.resident.sources[0]
        q:=&source.quad
        for call in 0..<256 {
            stream_call(t,s,{-110+f32(min(call,20)),70,-100})
            held:=0
            for slot in s.v.data.work {
                if slot.kind!=.Build || !slot.covers {continue}
                held+=1
                testing.expectf(t,slot.background,"%d threads, call %d: a root is a job of the frame",threads,call)
                testing.expectf(t,slot.index>=q.first[1],"%d threads: chunk %d covers",threads,slot.index)
            }
            most=max(most,held)
            testing.expectf(t,held<=cap_,"%d threads, call %d: %d roots at once, past %d",threads,call,held,cap_)
            work_wait(&s.v.data)
            if call>20 && !work_busy(&s.v.data) && s.v.resident.stats.pending=={} {break}
        }
        testing.expect_value(t,most,cap_)
        testing.expect_value(t,s.v.resident.stats.visual.waited,0)
        testing.expect_value(t,s.v.resident.stats.pending,Terrain_Pending{})
        entry:=&s.v.data.entries[0]
        closed:=0
        for i in 0..<quad_total(q) {
            node,chunk:=slot_at(&owner.nodes,i),slot_at(&source.chunks,i)
            if base.bits_test(entry.surfaces,i) {
                testing.expect(t,i<q.first[q.depth] || chunk!=nil && chunk.shown)
                continue
            }
            closed+=int(i>=q.first[1])
            testing.expect(t,chunk==nil || chunk.mesh=={})
            testing.expect(t,node==nil || !node.open)
            for child in quad_children(q,i) {testing.expect(t,child<0 || slot_at(&owner.nodes,child)==nil || slot_at(&owner.nodes,child).visit!=s.v.resident.lod_pass)}
        }
        testing.expectf(t,closed>0,"%d threads: no node without a surface stays closed",threads)
        // A dig in one of them gives it a surface: it opens and shows it.
        at:=[3]f32{-28,4,-28}
        dig(&s.w.terrain_requests,{kind=.Carve,center=at,radius=5,amount=1})
        stream_settle(t,s,{-90,70,-100})
        chunk:=chunk_index(&s.v.data.entries[0].source,{3,3,3})
        testing.expectf(t,slot_at(&owner.nodes,chunk).visible && slot_at(&source.chunks,chunk).mesh!={},"%d threads: the dig in solid ground shows on its chunk",threads)
        testing.expect_value(t,s.w.problems.count,0)
    }
}

// The jobs of a Volume read copies of their own: a dig while they run waits for
// none, and what shows once they end holds it.
@(test)
a_dig_waits_for_no_build_of_a_volume :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{381,2}
    stream_source(t,root,id,{129,65,129},30)
    s:=new(Stream);defer free(s)
    defer stream_free(s,1)
    if !stream_init(t,s,root,1,{resident_distance=40,samples=32<<20,chunks=65536}) {return}
    stream_owner(s,id)
    s.view.cut=true
    stream_call(t,s,{2000,0,0})
    s.view.cut=false
    s.v.resident.looked=true
    gate:Work_Gate
    work_gate_close(&gate,&s.app.jobs)
    defer work_gate_open(&gate)
    at:=[3]f32{-28,-2,-28}
    stream_call(t,s,at)
    running :: proc(data:^Terrain_Data) -> (count:int) {
        for slot in data.work {count+=int(slot.kind==.Build && work_pending(slot))}
        return
    }
    before,waited:=running(&s.v.data),s.v.resident.stats.visual.waited
    dig(&s.w.terrain_requests,{kind=.Carve,center=at,radius=5,amount=1})
    stream_call(t,s,at)
    testing.expect_value(t,s.w.data.stats.edits,1)
    testing.expectf(t,before>0 && running(&s.v.data)>=before && s.v.resident.stats.visual.waited==waited,"%d jobs of %d go on, %d waits",running(&s.v.data),before,s.v.resident.stats.visual.waited-waited)
    work_gate_open(&gate)
    stream_settle(t,s,at)
    entry,source:=&s.v.data.entries[0],&s.v.resident.sources[0]
    cursor:=0
    for chunk,i in slot_next(&source.chunks,&cursor) {testing.expectf(t,!chunk.visible || chunk.edits==data_edits(entry,i),"piece %d shows what was before the dig",i)}
    testing.expect_value(t,s.w.problems.count,0)
}

// A page of a Heightfield beside another has its levels chosen again as it first
// comes, for what was built without it, and not as it comes back unchanged.
@(test)
a_page_that_comes_back_chooses_no_levels_again :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    left,right:=base.Asset_Id{382,3},base.Asset_Id{382,4}
    for id in ([2]base.Asset_Id{left,right}) {
        source:Source;testing.expect(t,source_make(&source,.Heightfield,{129,1,129},1,32));defer source_destroy(&source)
        for z in 0..<129 {for x in 0..<129 {source_set(&source,{x,0,z},f32((x*7+z*3)%5)*0.3)}}
        source.revision=1
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%v.terrain",root,id[1]),id,&types),asset.Error.None)
    }
    s:=new(Stream);defer free(s)
    defer stream_free(s,1)
    if !stream_init(t,s,root,1,{resident_distance=400,samples=32<<20,chunks=65536}) {return}
    stream_owner(s,left);stream_owner(s,right,{128,0,0})
    at:=[3]f32{-40,4,-40}
    stream_settle(t,s,at)
    data,resident:=&s.v.data,&s.v.resident
    entry:=data_find(data,left)
    g:=&entry.source.field
    if !testing.expect(t,g.pages[0].values!=nil && pages_shared(resident,left)) {return}
    for returning in ([2]bool{false,true}) {
        data.samples-=u32(len(g.pages[0].values))
        testing.expect(t,grid_page_leave(g,0,entry.source.allocator))
        g.blocks[0].returning=returning
        slot:=work_slot(data,false,false)
        if !testing.expect(t,slot!=nil && work_page(data,slot,entry,.Field,0,.Render)) {return}
        chosen,read:=resident.stats.visual.chosen,data.stats.pages_read
        stream_settle(t,s,at)
        testing.expect_value(t,data.stats.pages_read,read+1)
        testing.expectf(t,(resident.stats.visual.chosen==chosen)==returning,"returning %v: the levels are chosen %d times",returning,resident.stats.visual.chosen-chosen)
    }
}

// Two terrains side by side settle. A page that comes wakes the chunks of its
// source whose build reads it and no other that waits; the pages something
// stopped reading go without those anything else reads.
@(test)
a_page_that_comes_or_goes_reaches_only_the_pieces_that_read_it :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    left,right:=base.Asset_Id{382,1},base.Asset_Id{382,2}
    for id in ([2]base.Asset_Id{left,right}) {stream_source(t,root,id,{129,65,129},30)}
    s:=new(Stream);defer free(s)
    defer stream_free(s,3)
    if !stream_init(t,s,root,3,{resident_distance=40,samples=32<<20,chunks=65536}) {return}
    stream_owner(s,left);stream_owner(s,right,{128,0,0})
    stream_settle(t,s,{-40,0,-40})
    data,resident:=&s.v.data,&s.v.resident
    entry:=data_find(data,left)
    g:=&entry.source.field
    for page in ([][3]int{{1,1,1},{2,2,2},{7,1,4},{8,2,4},{4,1,4}}) {
        low,high:=grid_page_region(g,grid_page_id(g,page))
        for &source in resident.sources {
            e:=data_find(data,source.id)
            cursor:=0
            for chunk,_ in slot_next(&source.chunks,&cursor) {chunk.waits=coming_stamp(data,e)}
        }
        pages_wake(resident,entry,low,high)
        woken:=0
        for &source in resident.sources {
            e:=data_find(data,source.id)
            for chunk,i in test_rows(&source.chunks) {
                a,b:=piece_pages_region(&e.source,&source.quad,i)
                reads:=source.id==left && i<source.quad.first[1]
                for axis in 0..<3 {reads&&=a[axis]<=high[axis] && b[axis]>=low[axis]}
                if slot_at(&source.chunks,i)==nil {continue}
                testing.expectf(t,reads==(chunk.waits==0),"page %v: piece %d of %v",page,i,source.id)
                woken+=int(chunk.waits==0)
            }
        }
        testing.expectf(t,woken>0 && woken<=8,"page %v wakes %d chunks",page,woken)
    }
    for &source in resident.sources {cursor:=0;for chunk,_ in slot_next(&source.chunks,&cursor) {chunk.waits=0}}
    // Everything is in memory: only what the resident chunks read stays, whichever region is let go first.
    held :: proc(g:^Grid(f32),out:[]bool) {for _,slot in g.pages {out[slot]=grid_at(g,slot).values!=nil}}
    before,after,whole:=make([]bool,len(g.pages)),make([]bool,len(g.pages)),make([]bool,len(g.pages))
    defer {delete(before);delete(after);delete(whole)}
    fill :: proc(t:^testing.T,data:^Terrain_Data,entry:^Data_Source) {
        cost:=source_cost(&entry.source)
        testing.expect(t,source_region_read(&entry.source,{},entry.source.field.size-1))
        data.samples+=u32(source_cost(&entry.source)-cost)
    }
    testing.expect(t,!pages_leave(data,resident,entry),"nothing was let go")
    fill(t,data,entry)
    held(g,before)
    source_let_go(entry)
    testing.expect(t,pages_leave(data,resident,entry))
    held(g,whole)
    testing.expect(t,slice.contains(whole,true) && !slice.equal(whole,before))
    fill(t,data,entry)
    q:=&entry.quad
    last:=q.first[1]-1
    piece_let_go(entry,last)
    testing.expect_value(t,entry.leaving_count,1)
    piece_let_go(entry,last)
    testing.expect_value(t,entry.leaving_count,1)
    testing.expect(t,pages_leave(data,resident,entry) && entry.leaving_count==0)
    held(g,after)
    low,high:=piece_pages_region(&entry.source,q,last)
    from,to:=grid_pages(g,low,high)
    for _,slot in g.pages {
        page:=grid_at(g,slot)
        id:=grid_id(g,slot)
        if id<0 {continue}
        p:=grid_page_coord(g,id)
        inside:=p.x>=from.x && p.y>=from.y && p.z>=from.z && p.x<=to.x && p.y<=to.y && p.z<=to.z
        testing.expectf(t,after[slot]==(inside?whole[slot]:before[slot]) && !page.kept,"page %v",p)
    }
    // Past what the list holds the next look is at all of it.
    for i in 0..=PAGES_LEAVING {pages_let_go(entry,i,i)}
    testing.expect(t,entry.whole && pages_leave(data,resident,entry) && !entry.whole)
    held(g,after)
    testing.expect(t,slice.equal(after,whole))
    testing.expect_value(t,int(data.samples),source_cost(&entry.source)+source_cost(&data_find(data,right).source))
}

// The draws follow the pieces that changed alone: a view that moves without
// changing the cut makes none again, one piece that goes or comes makes one,
// and the rows are those of making every one again.
@(test)
the_draws_follow_only_the_pieces_that_change :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{383,1}
    stream_source(t,root,id,{129,65,129},30)
    s:=new(Stream);defer free(s)
    defer stream_free(s,3)
    if !stream_init(t,s,root,3,{resident_distance=60,samples=32<<20,chunks=65536}) {return}
    for x in 0..<2 {stream_owner(s,id,{f32(x)*400,0,0})}
    stream_settle(t,s,{0,4,0})
    v,resident:=&s.v,&s.v.resident
    draws :: proc(t:^testing.T,s:^Stream,all:bool) -> (made:int,changed:bool) {
        context.allocator=runtime.heap_allocator()
        // No renderer took them: any handle stands for that of a mesh.
        for &source in s.v.resident.sources {for chunk in test_rows(&source.chunks) {if mesh:=host.assets_mesh(&s.assets,chunk.mesh);mesh!=nil {mesh.handle=1}}}
        before:=s.v.resident.stats.visual.draws
        ok:bool
        changed,ok=visual_draws(&s.v,&s.assets,all,{},nil,core.read(&s.w.parents),core.read(&s.w.worlds),core.read(&s.w.transforms),nil,{})
        testing.expect(t,ok && len(s.v.draws)==len(s.v.instances))
        return int(s.v.resident.stats.visual.draws-before),changed
    }
    // Each piece that shows a mesh has one draw, that of its mesh, and knows its place.
    check :: proc(t:^testing.T,v:^Terrain_Visual,label:string) {
        shown:=0
        for &owner in v.resident.owners {
            source:=resident_source_find(&v.resident,owner.source,owner.entity)
            for node,i in test_rows(&owner.nodes) {
                at,held:=visual_drawn(v,owner.entity,u32(i),node.draw)
                chunk:=slot_at(&source.chunks,i)
                testing.expectf(t,held==(node.visible && chunk.shown && chunk.mesh!={}),"%s: node %d draws %v",label,i,held)
                if !held {continue}
                shown+=1
                testing.expect(t,v.draws[at].mesh.renderer.mesh==chunk.mesh && v.draws[at].chunk.owner==owner.entity && v.draws[at].chunk.revision==chunk.revision)
            }
        }
        testing.expectf(t,shown==len(v.draws),"%s: %d draws of %d pieces",label,len(v.draws),shown)
    }
    for &owner in resident.owners {owner.drawing=true;owner.tint,owner.override=render.MATERIAL_VALUES_DEFAULT,render.MATERIAL_VALUES_DEFAULT}
    count,_:=draws(t,s,true)
    if !testing.expectf(t,count>8 && count==len(v.draws),"%d draws",count) {return}
    check(t,v,"all")
    pass:=resident.lod_pass
    // Within a share of a chunk nothing would be chosen anew (LOD_MOVE_CHUNK).
    stream_call(t,s,{0.3,4,0})
    testing.expect_value(t,resident.lod_pass,pass)
    share:=LOD_MOVE_CHUNK*f32(data_find(&v.data,id).source.chunk_cells)+0.1
    for step in 1..=2 {
        stream_call(t,s,{f32(step)*share,4,0})
        made,changed:=draws(t,s,false)
        testing.expectf(t,made==0 && !changed,"step %d makes %d draws",step,made)
    }
    testing.expect(t,resident.lod_pass>=pass+2,"the levels were chosen again")
    owner:=&resident.owners[0]
    source:=resident_source_find(resident,owner.source,owner.entity)
    for draw in ([2]int{0,count-1}) {
        node:=u32(v.instances[draw].copy_variant-1)
        of:=&resident.owners[0]
        for &other in resident.owners {if u64(other.entity)==v.instances[draw].copy_owner {of=&other}}
        for shows in ([2]bool{false,true}) {
            slot_at(&of.nodes,node).visible=shows
            clear(&of.changed);append(&of.changed,node)
            made,changed:=draws(t,s,false)
            testing.expect(t,changed && made==int(shows) && len(v.draws)==count-int(!shows))
            check(t,v,"one")
        }
        clear(&of.changed)
    }
    // A piece built again is drawn in its place.
    node:=u32(0)
    for each,i in test_rows(&owner.nodes) {if _,held:=visual_drawn(v,owner.entity,u32(i),each.draw);held {node=u32(i);break}}
    place:=slot_at(&owner.nodes,node).draw
    slot_at(&source.chunks,node).revision+=1
    append(&source.changed,node)
    made,changed:=draws(t,s,false)
    testing.expect(t,changed && made==1 && slot_at(&owner.nodes,node).draw==place)
    check(t,v,"again")
}

@(test)
private_volume_builds_release_their_pages_and_buffers :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{384,1}
    stream_source(t,root,id,{65,65,65},30)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=128})) {return}
    defer host.assets_destroy(&assets)
    entry:=Data_Source{id=id,change=1}
    defer data_entry_free(&entry)
    if !testing.expect(t,terrain_read(&entry.source,&assets,id,paged=true) && data_chunks_allocate(&entry,context.allocator)) {return}
    for renderer in ([2]bool{false,true}) {
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        data:Terrain_Data
        if !testing.expect(t,work_ready(&data,nil,mem.tracking_allocator(&tracker))) {return}
        slot:=data.work[0]
        whole:=source_cost(&entry.source)
        for round in 0..<8 {
            // A chunk, and the root, which reads no page.
            i:=round%2==0?0:entry.quad.first[entry.quad.depth]
            if !testing.expect(t,work_build(&data,slot,&entry,core.NONE,i,{},false,false,.Render,{renderer=renderer})) {break}
            testing.expect(t,slot.private && slot.ok && len(slot.mesh.geometry.indices)>0)
            testing.expect(t,grid_dense(&entry.source.field)==0 && source_cost(&entry.source)==whole && (source_cost(&slot.views[0])>whole)==(i==0))
            work_release(&data,slot)
            testing.expect(t,!slot.private && slot.views[0].field.size=={} && data.room<=WORK_ROOM)
        }
        work_free(&data)
        testing.expect_value(t,tracker.current_memory_allocated,0)
    }
}

// The far form of a Volume whose section is not loaded is its root, from the
// coarse grid it was read with: every one shows as fast as the builds of the
// call that asks for them end, wherever the view looks, and no page is read.
@(test)
the_root_of_every_unloaded_volume_shows_at_once_without_a_page :: proc(t:^testing.T) {
    context.allocator=runtime.heap_allocator()
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{384,2}
    stream_source(t,root,id,{257,65,257},30)
    SECTIONS :: 12
    for threads in ([2]int{0,7}) {
        s:=new(Stream);defer free(s)
        defer stream_free(s,threads)
        if !stream_init(t,s,root,threads,{resident_distance=64,samples=32<<20,chunks=256}) {return}
        kept:core.Table(scene.Far_Kept)
        core.table_init(&kept,"Far_Kept");defer core.table_destroy(&kept)
        for i in 0..<SECTIONS {
            e:=stream_owner(s,id,{f32(i%4)*300-450,0,f32(i/4)*300-300})
            core.add(&kept,e,scene.Far_Kept{})
        }
        w,v:=&s.w,&s.v
        if !testing.expect(t,core.table_settle(&kept,&w.entities)) {return}
        source_place(w,s.view.position)
        terrain_test_tick(w,&s.fixed,&s.app,{playing=true,dt=1.0/60},s.view,s.settings)
        testing.expect_value(t,core.count(&w.grounds),0)
        calls:=0
        for calls<32 {
            work_wait(&v.data)
            // It looks elsewhere in every call.
            s.view.rotation=calls%2==1?quaternion128(1j):1
            if !testing.expect(t,visual_prepare(v,core.ref(&w.data),&s.app,s.settings,core.read(&w.terrains),core.read(&w.ids),core.read(&w.transforms),core.read(&w.worlds),core.read(&kept),core.ref(&w.streaming),core.ref(&w.simulation),s.view,{},w.settings,&w.problems)) {return}
            calls+=1
            if !work_busy(&v.data) && v.resident.stats.pending=={} {break}
        }
        testing.expectf(t,calls<=1+(SECTIONS+1)/WORK_COVERS_MIN,"%d threads: %d calls for %d roots",threads,calls,SECTIONS)
        testing.expect_value(t,v.data.stats.pages_read,0)
        testing.expect_value(t,v.data.memo.pages.misses,0)
        testing.expect_value(t,v.resident.stats.built,SECTIONS)
        testing.expect_value(t,int(v.resident.stats.meshes),SECTIONS)
        for &owner,o in v.resident.owners {
            testing.expect_value(t,len(owner.visit),1)
            testing.expect(t,slot_at(&owner.nodes,owner.visit[0]).visible && slot_at(&v.resident.sources[o].chunks,owner.visit[0]).mesh!={})
        }
        testing.expect_value(t,w.problems.count,0)
    }
}
