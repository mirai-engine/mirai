package foliage

import "base:runtime"
import "core:testing"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import pcg "plugins:pcg/runtime"

// What foliage_render does in a frame where nothing an owner was built from
// changed: nothing, and an owner whose cells wait asks only for what they
// wait for, without its looks and parts made again each frame.

@(private="file")
Settle_Fixture :: struct {
    resident:Foliage_Resident,
    owner:Resident_Owner,
    entry:pcg.Pcg_Data_Entry,
    gen:pcg.Generated_Graph,
    app:host.App,
    problems:^core.Problems,
    f:Foliage,
}

// An owner of a source with no layers left, built from entry and gen as they
// are, showing one look with a far form of asset {5,5}.
@(private="file")
settle_init :: proc(s:^Settle_Fixture) {
    s.app=host.App{allocator=context.allocator}
    s.resident=Foliage_Resident{app=nil,detail={1,1},instances_left=INSTANCES_A_FRAME}
    s.entry=pcg.Pcg_Data_Entry{id={9,9},epoch=1,loads=1}
    s.gen=pcg.Generated_Graph{entity=1,cells=make([dynamic]pcg.Generated_Cell)}
    s.f=FOLIAGE_DEFAULT
    s.owner=Resident_Owner{entity=1,source={9,9},foliage=s.f,epoch=1,loads=1,transform=mm.TRANSFORM_IDENTITY}
    append(&s.owner.looks,Look{layer=1,asset={5,5},scale={1,1},height={1,1},impostor_distance=10})
    append(&s.owner.parts,Part_Draw{placement=1,identity=true})
    append(&s.owner.types,Type_Draw{first=0,count=1,kind=-1})
    append(&s.owner.kinds,Kind_Key{{5,5},64})
    s.problems=new(core.Problems)
}

@(private="file")
settle_destroy :: proc(s:^Settle_Fixture) {
    resident_owner_free(&s.resident,&s.owner)
    foliage_resident_free(&s.resident)
    delete(s.gen.cells)
    free(s.problems)
}

@(private="file")
settle_publish :: proc(s:^Settle_Fixture) -> bool {
    return owner_publish(&s.resident,&s.owner,s.f,&s.entry,&s.gen,mm.TRANSFORM_IDENTITY,{},nil,{index=1},&s.app,s.problems)
}

@(private="file")
settle_due :: proc(s:^Settle_Fixture) -> bool {
    return owner_due(&s.owner,&s.entry,&s.gen,s.f,mm.TRANSFORM_IDENTITY,0,0,s.resident.zones_revision)
}

// A built owner whose source, graph, values, frame, sources and marks are
// those it was built from has nothing to do, however the assets change
// elsewhere; any of those, or cells that wait, give it work.
@(test)
an_owner_built_from_what_is_there_has_nothing_to_do :: proc(t:^testing.T) {
    s:Settle_Fixture
    settle_init(&s)
    defer settle_destroy(&s)
    s.owner.built=true
    testing.expect(t,!settle_due(&s),"nothing changed")
    s.owner.pending=true
    testing.expect(t,settle_due(&s),"cells wait for the budget")
    s.owner.pending=false
    s.owner.waits=true
    testing.expect(t,settle_due(&s),"cells wait for far forms")
    s.owner.waits=false
    s.owner.verify=true
    testing.expect(t,settle_due(&s),"the assets changed without saying which")
    s.owner.verify=false
    s.gen.revision+=1
    testing.expect(t,settle_due(&s),"its graph places otherwise")
    s.gen.revision-=1
    s.entry.loads+=1
    testing.expect(t,settle_due(&s),"its source was read again")
}

// While the far form of a layer cannot be made (the budget of the frame is
// spent), the owner only asks for it again: its looks are not made again,
// nothing is published and nothing is swept. Once it is made, the looks are
// made again from the source and the owner is built.
@(test)
an_owner_that_waits_for_far_forms_asks_for_them_alone :: proc(t:^testing.T) {
    s:Settle_Fixture
    settle_init(&s)
    defer settle_destroy(&s)
    s.owner.waits=true
    for _ in 0..<3 {
        s.resident.kinds_left=0
        testing.expect(t,!settle_publish(&s),"waiting changes nothing")
        testing.expect(t,s.owner.waits && !s.owner.built)
        testing.expect_value(t,len(s.owner.looks),1) // made again, they would be those of the source: none
        testing.expect_value(t,len(s.resident.kinds),0)
    }
    s.resident.kinds_left=KINDS_A_FRAME
    testing.expect(t,settle_publish(&s),"its far form is made: it is built")
    testing.expect(t,s.owner.built && !s.owner.waits && !s.owner.pending)
    testing.expect_value(t,len(s.owner.looks),0)
    testing.expect_value(t,s.problems.count,0)
}

// Cells that only wait for the budget of a frame keep the looks of their
// owner: they are not made again each frame until every cell is built.
@(test)
cells_that_wait_for_the_budget_keep_their_looks :: proc(t:^testing.T) {
    s:Settle_Fixture
    settle_init(&s)
    defer settle_destroy(&s)
    // A look without a far form, which nothing waits for.
    s.owner.looks[0].impostor_distance=0
    s.owner.built,s.owner.pending=true,true
    testing.expect(t,!settle_publish(&s),"a budget retry keeps the global tables")
    testing.expect_value(t,len(s.owner.looks),1)
    testing.expect(t,s.owner.built && !s.owner.pending)
}

// When the assets change without saying which, an owner whose looks resolve
// to what they did keeps its cells; one whose looks resolve to something
// else is built again whole.
@(test)
an_owner_whose_assets_resolve_the_same_keeps_its_cells :: proc(t:^testing.T) {
    s:Settle_Fixture
    settle_init(&s)
    defer settle_destroy(&s)
    clear(&s.owner.looks);clear(&s.owner.parts);clear(&s.owner.types);clear(&s.owner.kinds)
    s.owner.built=true
    // What types_draw resolves of a source with no layers.
    s.owner.print=base.HASH_SEED
    append(&s.owner.cells,Resident_Cell{coord={3,4},built=true})
    s.owner.verify=true
    testing.expect(t,!settle_publish(&s),"unchanged looks keep the global tables")
    testing.expect(t,!s.owner.verify && s.owner.built)
    testing.expect_value(t,len(s.owner.cells),1)
    s.owner.print=1234
    s.owner.verify=true
    testing.expect(t,settle_publish(&s))
    testing.expect_value(t,len(s.owner.cells),0) // its graph builds no cell: built again, it holds none
}

@(private)
kind_held :: proc(key:Kind_Key,stale:=false) -> ^Resident_Kind {
    made:=new(Resident_Kind,runtime.heap_allocator())
    made^={key=key,holds=1,made=true,stale=stale}
    return made
}

// Releasing a far form no owner shows moves another into its place: each
// look finds its own again by its key. One of an asset that changed goes,
// even while a new one of the same key is held.
@(test)
releasing_a_far_form_finds_the_others_again_by_their_key :: proc(t:^testing.T) {
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    a,b:=Kind_Key{{5,5},64},Kind_Key{{6,6},64}
    append(&resident.kinds,kind_held(a),kind_held(b,true),kind_held(b))
    owner:Resident_Owner
    append(&owner.kinds,b)
    append(&owner.types,Type_Draw{first=0,count=1,far=true,kind=2})
    append(&resident.owners,owner)
    resident_sweep(&resident)
    if !testing.expect_value(t,len(resident.kinds),1) {return}
    testing.expect(t,resident.kinds[0].key==b && !resident.kinds[0].stale)
    testing.expect_value(t,resident.owners[0].types[0].kind,0)
    testing.expect(t,resident.owners[0].types[0].far)
}

// What a part shows is settled without assets to wait for.
@(test)
a_part_without_assets_is_settled :: proc(t:^testing.T) {
    testing.expect(t,piece_settled(nil,{mesh={5,5}},{}))
    resident:Foliage_Resident
    defer foliage_resident_free(&resident)
    testing.expect(t,look_settled(&resident,nil,Look{}))
    testing.expect(t,look_settled(&resident,nil,Look{asset={5,5}}))
}
