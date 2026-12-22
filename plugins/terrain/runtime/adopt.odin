package terrain

import "base:intrinsics"
import "base:runtime"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"

// What a Terrain_Resident built, named by the data it built it for and by
// the copies of that data: a World copied from another, as Play copies the
// edited one, shows what the resident of that one built instead of building
// it again (resident_adopt). The resident and each Terrain_Data that names it
// hold it; the resident leaves it without itself when it is freed.
Resident_Link :: struct {
    resident:^Terrain_Resident,
    serial:u64,  // advances each time the resident takes data of another line (resident_sync): data that names an older one is not what it built for
    holders:i32,
    allocator:runtime.Allocator,
}

// The meshes and textures the residents of several Worlds show together, one
// having adopted them from another: by id, its holders past the first. A
// holder lets go of one by counting it down; the last one releases it. Every
// resident of a family of adoptions holds the same one.
Piece_Shares :: struct {
    holds:map[base.Asset_Id]u32,
    holders:i32,
    allocator:runtime.Allocator,
}

@(private)
link_hold :: proc "contextless" (link:^Resident_Link) {if link!=nil {intrinsics.atomic_add(&link.holders,1)}}

@(private)
link_let_go :: proc(link:^Resident_Link) {
    if link==nil || intrinsics.atomic_sub(&link.holders,1)!=1 {return}
    free(link,link.allocator)
}

// Names the resident that builds for data in it: what a copy of it takes.
@(private)
data_link_set :: proc(data:^Terrain_Data,link:^Resident_Link) {
    if data.link!=link {
        link_hold(link)
        link_let_go(data.link)
        data.link=link
    }
    data.link_serial=link!=nil?link.serial:0
}

@(private)
shares_let_go :: proc(shares:^Piece_Shares) {
    if shares==nil || intrinsics.atomic_sub(&shares.holders,1)!=1 {return}
    delete(shares.holds)
    free(shares,shares.allocator)
}

// Whether another resident still shows asset id: this one then only counts
// its hold down, and does not release it.
@(private)
resident_asset_shared :: proc(resident:^Terrain_Resident,id:base.Asset_Id) -> bool {
    shares:=resident.shares
    if shares==nil {return false}
    count,found:=shares.holds[id]
    if !found {return false}
    if count<=1 {delete_key(&shares.holds,id)} else {shares.holds[id]=count-1}
    return true
}

@(private)
resident_mesh_release :: proc(resident:^Terrain_Resident,id:base.Asset_Id) {
    if id=={} || resident.assets==nil || resident_asset_shared(resident,id) {return}
    host.assets_mesh_release(resident.assets,id)
}

@(private)
resident_texture_release :: proc(resident:^Terrain_Resident,id:base.Asset_Id) {
    if id=={} || resident.assets==nil || resident_asset_shared(resident,id) {return}
    host.assets_texture_release(resident.assets,id)
}

@(private)
resident_maps_release :: proc(resident:^Terrain_Resident,maps:^Piece_Maps) {
    for id in ([4]base.Asset_Id{maps.control,maps.normal,maps.paint,maps.mask}) {resident_texture_release(resident,id)}
    maps^={}
}

// Makes a resident ready for data it did not build for (a World copied over
// its own, swapped, reset, or new): what the resident the data names built
// for it, adopted, or nothing. False without memory, reported.
@(private)
resident_sync :: proc(resident:^Terrain_Resident,data:^Terrain_Data,assets:^host.Assets,allocator:runtime.Allocator,problems:^core.Problems) -> bool {
    memory :: proc(problems:^core.Problems,data:^Terrain_Data) {
        core.report(problems,core.NONE,"terrain.memory","out of memory for the meshes of %d terrain sources (Terrain_Settings.sources); no terrain shows until it fits: free memory, or lower it",data.settings.sources)
    }
    if resident.link==nil {
        link,error:=new(Resident_Link,allocator)
        if error!=nil {memory(problems,data);return false}
        link^={resident=resident,holders=1,allocator=allocator}
        resident.link=link
    }
    sources,source_error:=make([dynamic]Resident_Source,0,int(data.settings.sources),allocator)
    owners,owner_error:=make([dynamic]Resident_Owner,0,int(data.settings.sources),allocator)
    if source_error!=nil || owner_error!=nil {
        delete(sources);delete(owners)
        memory(problems,data)
        return false
    }
    link,shares,stats:=resident.link,resident.shares,resident.stats
    history:=resident.history
    resident_pieces_free(resident)
    resident^={history=history}
    resident.link,resident.shares,resident.stats=link,shares,stats
    resident.stats.meshes=0
    link.serial+=1
    resident.assets,resident.epoch,resident.ready=assets,data.epoch,true
    // What collides is taken from the World as it is, whatever is adopted.
    resident.grounds_full=true
    resident.sources,resident.owners=sources,owners
    // What the data names was built for it as it was copied: its line has not moved since.
    if named:=data.link;named!=nil && named!=link && named.resident!=nil && named.serial==data.link_serial {
        donor:=named.resident
        if donor.link==named && donor.ready && donor.assets==assets {resident_adopt(resident,donor,data,allocator)}
    }
    return true
}

@(private)
shares_room :: proc(donor:^Terrain_Resident,count:int,allocator:runtime.Allocator) -> bool {
    if donor.shares==nil {
        shares,error:=new(Piece_Shares,allocator)
        if error!=nil {return false}
        shares^={holds=make(map[base.Asset_Id]u32,allocator),holders=1,allocator=allocator}
        donor.shares=shares
    }
    shares:=donor.shares
    return reserve(&shares.holds,len(shares.holds)+count)==nil
}

// Takes what donor built and shows for data, as its own: the same meshes and
// textures, held in their shares, the pieces and what each terrain wants and
// shows of them; jobs and builds that wait to show stay with the donor. A
// piece whose chunk changed since it was built shows what it showed until it
// is built again. Without memory it adopts nothing.
@(private)
resident_adopt :: proc(resident,donor:^Terrain_Resident,data:^Terrain_Data,allocator:runtime.Allocator) {
    held :: proc(chunk:^Resident_Chunk) -> (ids:[5]base.Asset_Id) {
        return {chunk.mesh,chunk.maps.control,chunk.maps.normal,chunk.maps.paint,chunk.maps.mask}
    }
    adoptable :: proc(data:^Terrain_Data,source:^Resident_Source) -> ^Data_Source {
        entry:=data_find(data,source.id)
        if entry==nil || entry.quad!=source.quad || len(source.chunks)!=quad_total(&entry.quad) || len(source.chunks)!=len(entry.dirty) {return nil}
        return entry
    }
    // Room first: what fails leaves nothing adopted.
    count:=0
    for &source in donor.sources {
        if adoptable(data,&source)==nil {continue}
        count+=1
        for &chunk in source.chunks {for id in held(&chunk) {if id!={} {count+=1}}}
        for &ground in source.grounds {if ground.mesh!={} {count+=1}}
    }
    if count==0 {return}
    lists:=resident.assets.allocator // of the pieces and owners, as resident_source makes them
    if !shares_room(donor,count,allocator) || reserve(&resident.places,len(donor.owners))!=nil {return}
    shares:=donor.shares
    // Its own pieces are gone: it holds nothing in the shares it had.
    if resident.shares!=shares {
        shares_let_go(resident.shares)
        intrinsics.atomic_add(&shares.holders,1)
        resident.shares=shares
    }
    hold ::proc(shares:^Piece_Shares,id:base.Asset_Id) {if id!={} {shares.holds[id]+=1}}
    for &from in donor.sources {
        entry:=adoptable(data,&from)
        if entry==nil {continue}
        source:=from
        e0,e1,e2,e3,e4,e5,e6,e7:runtime.Allocator_Error
        source.grounds,e7=make([]Ground_Piece,len(from.grounds),lists)
        source.chunks,e0=make([]Resident_Chunk,len(from.chunks),lists)
        source.deep,e1=make([]bool,len(from.deep),lists)
        source.changed,e2=make([dynamic]u32,0,len(from.chunks),lists)
        source.dirty,e3=make([]bool,len(from.chunks),lists)
        source.pending,e4=make([dynamic]u32,0,len(from.chunks),lists)
        source.staged,e5=make([dynamic]u32,0,len(from.chunks),lists)
        source.join.cuts,e6=make([dynamic]Join_Cut,len(from.join.cuts),lists)
        if e0!=nil || e1!=nil || e2!=nil || e3!=nil || e4!=nil || e5!=nil || e6!=nil || e7!=nil || append(&resident.sources,source)!=1 {
            delete(source.chunks,lists);delete(source.grounds,lists);delete(source.deep,lists);delete(source.changed)
            delete(source.dirty,lists);delete(source.pending);delete(source.staged);delete(source.join.cuts)
            continue
        }
        adopted:=&resident.sources[len(resident.sources)-1]
        copy(adopted.chunks,from.chunks);copy(adopted.deep,from.deep);copy(adopted.join.cuts[:],from.join.cuts[:])
        // What it collides with: the same entities, as the World was copied with them, and their heights.
        copy(adopted.grounds,from.grounds)
        for &ground in adopted.grounds {
            hold(shares,ground.mesh)
            ground.seen,ground.marks=0,{}
        }
        adopted.leave=false
        adopted.node_paging=0
        if adopted.table!={} {hold(shares,adopted.table)}
        for &chunk,i in adopted.chunks {
            again:=from.dirty[i] || chunk.working || chunk.next.ready
            chunk.next,chunk.listed,chunk.working,chunk.waits,chunk.group={},false,false,0,0
            for id in held(&chunk) {hold(shares,id)}
            if chunk.mesh!={} {resident.stats.meshes+=1}
            // Built from a change of its chunk this data does not have: a version of another line.
            if chunk.shown && chunk.revision!=data_version(entry,i) {chunk.revision=0;again=true}
            if again {source_pending(adopted,i)}
        }
    }
    for &from in donor.owners {
        if resident_source_find(resident,from.source,from.entity)==nil {continue}
        owner:=from
        owner.spare=nil
        owner.reserved=false
        e0,e1,e2,e3,e4:runtime.Allocator_Error
        owner.chunks,e0=make([]core.Entity,len(from.chunks),lists)
        owner.nodes,e1=make([]Owner_Node,len(from.nodes),lists)
        owner.changed,e2=make([dynamic]u32,0,2*len(from.chunks),lists)
        owner.visit,e3=make([dynamic]u32,len(from.visit),lists)
        owner.kept,e4=make([dynamic]u32,0,len(from.kept),lists)
        if e0!=nil || e1!=nil || e2!=nil || e3!=nil || e4!=nil || append(&resident.owners,owner)!=1 {
            resident_owner_free(&owner)
            continue
        }
        adopted:=&resident.owners[len(resident.owners)-1]
        copy(adopted.chunks,from.chunks);copy(adopted.nodes,from.nodes);copy(adopted.visit[:],from.visit[:])
        adopted.full=true
        // The sides are found again, by the order of these owners.
        for &side in adopted.sides {side=OWNER_SIDE_NONE}
    }
    resident.pass,resident.lod_pass,resident.group=donor.pass,donor.lod_pass,donor.group
    resident.marks=donor.marks+1
    resident.cut=true
}
