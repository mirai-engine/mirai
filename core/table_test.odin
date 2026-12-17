package core

import "base:runtime"
import "core:testing"
import "core:mem"

@(test)
rows_written_take_a_stamp_above_the_version_a_reader_saw :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    names:Table(Name)
    table_init(&names,"Name")
    defer table_destroy(&names)
    a,b,c:=create(&es),create(&es),create(&es)
    add(&names,a,name_make("a"));add(&names,b,name_make("b"));add(&names,c,name_make("c"))
    testing.expect(t,table_settle(&names,&es))

    // Reading a table received to write stamps nothing, by entity or by row.
    seen:=names.version
    looked:Seen;shape:Shape
    testing.expect(t,touched(&names,&looked) && reshaped(&names,&shape))
    value,found:=get(&names,a)
    _,missing:=get(&names,NONE)
    testing.expect(t,found && !missing && value==at(&names,0) && has(&names,b) && row_of(&names,c)==2 && name_get(&names,a)=="a")
    item,found_view:=view(read(&names),a)
    testing.expect(t,found_view && item.ptr==view_at(&names,row_of(&names,a)).ptr)
    testing.expect(t,view_at(&names,-1).ptr==nil && view_at(&names,count(&names)).ptr==nil)
    j:=join(&names,read(&names))
    joined,a_value,b_value,matched:=each_joined(&j)
    testing.expect(t,matched && joined==a && a_value==item.ptr^ && b_value==item.ptr^)
    testing.expect_value(t,names.version,seen)
    testing.expect(t,!touched(&names,&looked) && !reshaped(&names,&shape))

    // A row asked for to write is written, at the settle, when its bytes differ
    // from those it had when it was first asked for, or when it was new to its
    // writer; otherwise it keeps its stamp and the table its version.
    Case :: struct {entity:Entity,values:[]string,written:bool}
    for c in ([?]Case{{b,{"b"},true},{b,{"b"},false},{b,{"d"},true},{b,{"d"},false},{b,{"x","d"},false},{b,{"d","y"},true}}) {
        before:=names.version
        for value in c.values {edit(&names,c.entity)^=name_make(value)}
        table_settle(&names,&es)
        testing.expect_value(t,names.version>before,c.written)
        testing.expect_value(t,touched(&names,&looked),c.written)
    }
    // A reader that looks between the ask and the settle is never given that version again.
    peek:Seen
    before:=names.version
    edit(&names,b)^=at(&names,row_of(&names,b))
    testing.expect(t,touched(&names,&peek))
    table_settle(&names,&es)
    testing.expect_value(t,names.version,before)
    edit(&names,b)^=name_make("z")
    table_settle(&names,&es)
    testing.expect(t,touched(&names,&peek) && touched(&names,&looked))
    testing.expect(t,stamp(&names,row_of(&names,a))<=seen)
    testing.expect(t,stamp(&names,row_of(&names,b))>seen)
    testing.expect(t,edit(&names,NONE)==nil && !reshaped(&names,&shape))

    // A row that takes the place of one removed keeps its stamp.
    written:=stamp(&names,row_of(&names,b))
    remove(&names,a)
    table_settle(&names,&es)
    testing.expect(t,reshaped(&names,&shape) && touched(&names,&looked))
    testing.expect_value(t,row_of(&names,c),0)
    testing.expect(t,stamp(&names,0)<=seen)
    testing.expect_value(t,stamp(&names,row_of(&names,b)),written)

    // An add over a row writes it.
    seen=names.version
    add(&names,c,name_make("e"))
    testing.expect(t,!table_settle(&names,&es))
    testing.expect(t,stamp(&names,row_of(&names,c))>seen && names.version>seen)
    testing.expect(t,touched(&names,&looked) && !reshaped(&names,&shape))
    // A table the World does not have never changes.
    absent:^Table(Name,.Read)
    testing.expect(t,!touched(absent,&looked) && !reshaped(absent,&shape) && !touched((^Table(Name))(nil),&looked))

    // Copied over, a table only grows its version and layout.
    other:Table(Name)
    table_init(&other,"Name")
    defer table_destroy(&other)
    other.version,other.layout=1000,1000
    table_copy(&other,&names)
    testing.expect(t,other.version>1000 && other.layout>1000)
    for row in 0..<count(&other) {testing.expect(t,stamp(&other,row)<=other.version)}
}

// An edit is followed until its table settles: what the check of writes keeps
// at a settle finds, at the next, a row written through a pointer asked for
// before it, unless the row was asked for and written again since.
@(test)
a_row_written_through_an_edit_asked_for_before_the_last_settle_is_found :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    Case :: struct {after:proc(names:^Table(Name),es:^Entities,e:Entity,late:^Name),stale:bool}
    cases:=[?]Case{
        {proc(names:^Table(Name),es:^Entities,e:Entity,late:^Name) {late^=name_make("late");table_settle(names,es)},true},
        {proc(names:^Table(Name),es:^Entities,e:Entity,late:^Name) {late^=name_make("late");_=edit(names,e);table_settle(names,es)},true},
        {proc(names:^Table(Name),es:^Entities,e:Entity,late:^Name) {late^=name_make("late");edit(names,e)^=name_make("asked");table_settle(names,es)},false},
        {proc(names:^Table(Name),es:^Entities,e:Entity,late:^Name) {edit(names,e)^=name_make("asked");table_settle(names,es)},false},
    }
    for c in cases {
        names:Table(Name)
        table_init(&names,"Name")
        defer table_destroy(&names)
        kept:Settled_Rows
        defer delete(kept.values)
        a,b:=create(&es),create(&es)
        add(&names,a,name_make("a"));add(&names,b,name_make("b"))
        table_settle(&names,&es)
        testing.expect_value(t,settled_check(raw(&names),&kept,size_of(Name)),NONE)
        late:=edit(&names,b)
        table_settle(&names,&es)
        testing.expect_value(t,settled_check(raw(&names),&kept,size_of(Name)),NONE)
        c.after(&names,&es,b,late)
        testing.expect_value(t,settled_check(raw(&names),&kept,size_of(Name))==b,c.stale)
    }
}

// What each_changed goes through is what a walk of every stamp finds, and no
// page is below a stamp of its rows, whatever wrote, moved or took the rows.
@(test)
a_reader_goes_through_the_rows_changed_and_skips_the_pages_written_before :: proc(t:^testing.T) {
    Probe :: struct {value:u32}
    ROWS :: 5*STAMP_PAGE+17
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    table,copied:Table(Probe)
    table_init(&table,"Probe");table_init(&copied,"Probe")
    defer {table_destroy(&table);table_destroy(&copied)}
    all:=make([dynamic]Entity);defer delete(all)
    for i in 0..<ROWS {
        append(&all,create(&es))
        add(&table,all[i],Probe{u32(i)})
    }
    testing.expect(t,table_settle(&table,&es))
    entities_settle(&es)

    // The rows a reader is given, against those a walk of every stamp finds since it looked.
    same :: proc(t:^testing.T,table:^Table(Probe),seen:^Seen,off:=false,loc:=#caller_location) -> (rows:int) {
        raw_table:=raw(table)
        testing.expect_value(t,len(table.page_stamps),stamp_pages(len(table.stamps)),loc)
        for stamp,row in table.stamps {
            if !testing.expect(t,table.page_stamps[row>>STAMP_PAGE_BITS]>=stamp,loc=loc) {return}
        }
        since:=seen.version
        c:=raw_changes(raw_table,seen,off)
        limit:=off?len(table.stamps):table.on
        expected:=0
        for row,ok:=raw_each_changed(raw_table,&c);ok;row,ok=raw_each_changed(raw_table,&c) {
            for expected<limit && !(c.all || table.stamps[expected]>since) {expected+=1}
            if !testing.expect_value(t,row,expected,loc) {return}
            testing.expect(t,changed(table,c,row),loc=loc)
            expected+=1
            rows+=1
        }
        for expected<limit && !(c.all || table.stamps[expected]>since) {expected+=1}
        testing.expect_value(t,expected,limit,loc)
        return
    }
    seen:Seen
    testing.expect_value(t,same(t,&table,&seen),ROWS)
    testing.expect_value(t,same(t,&table,&seen),0)

    // One row in a page, the last row, a page whole, and nothing.
    edit_at(&table,STAMP_PAGE+3).value=1
    testing.expect_value(t,same(t,&table,&seen),1)
    edit_at(&table,ROWS-1).value=1
    edit(&table,all[0]).value=1
    testing.expect_value(t,same(t,&table,&seen),2)
    for row in 2*STAMP_PAGE..<3*STAMP_PAGE {edit_at(&table,row)^=Probe{9}}
    table_settle(&table,&es)
    testing.expect_value(t,same(t,&table,&seen),STAMP_PAGE)
    for row in 2*STAMP_PAGE..<3*STAMP_PAGE {edit_at(&table,row)^=Probe{9}}
    table_settle(&table,&es)
    _,_=get(&table,all[7]);_=at(&table,7)
    testing.expect_value(t,same(t,&table,&seen),0)
    for &value in writable(&table) {value.value+=1}
    testing.expect_value(t,same(t,&table,&seen),ROWS)

    // Rows written, taken, turned off and added in any order: the stamps move with their rows.
    state:=u64(t.seed)|1
    next :: proc(state:^u64,below:int) -> int {
        state^=state^*6364136223846793005+1442695040888963407
        return int((state^>>33)%u64(below))
    }
    for round in 0..<200 {
        for _ in 0..<next(&state,6) {
            e:=all[next(&state,len(all))]
            switch next(&state,6) {
            case 0: remove(&table,e)
            case 1: disable(&table,e)
            case 2: enable(&table,e)
            case 3: add(&table,e,Probe{u32(round)})
            case 4: if row:=row_of(&table,e);row>=0 {edit_at(&table,row).value+=1}
            case 5: if row:=edit(&table,e);row!=nil {row^=Probe{u32(round%3)}}
            }
        }
        if round%40==39 {
            e:=create(&es)
            append(&all,e)
            add(&table,e,Probe{})
        }
        table_settle(&table,&es)
        entities_settle(&es)
        same(t,&table,&seen,round%2==0)
        if round%50==49 {
            testing.expect(t,table_copy(&copied,&table))
            other:Seen
            same(t,&copied,&other,true)
            table_swap(&copied,&table)
            same(t,&table,&seen)
            same(t,&copied,&other)
        }
    }
    // A copy of what changed leaves the pages of the rows it copied as theirs.
    mark:Copy_Mark
    testing.expect(t,table_copy(&copied,&table) && table_copy_changed(&copied,&table,&mark))
    edit_at(&table,1).value+=1
    testing.expect(t,table_copy_changed(&copied,&table,&mark))
    for stamp,page in table.page_stamps {testing.expect_value(t,copied.page_stamps[page],stamp)}
}

@(test)
rows_of_a_component_without_fields_are_found_by_reflection :: proc(t:^testing.T) {
    Tag :: struct {}
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    tags:Table(Tag)
    table_init(&tags,"Tag")
    defer table_destroy(&tags)
    e:=create(&es)
    add(&tags,e,Tag{})
    table_settle(&tags,&es)
    info:^runtime.Type_Info=type_info_of(Tag)
    testing.expect(t,raw_find(raw(&tags),info,e)!=nil)
    testing.expect(t,raw_find(raw(&tags),info,create(&es))==nil)
}

@(test)
reflected_immediate_removal_moves_the_last_row_releases_locks_and_never_allocates :: proc(t:^testing.T) {
    es:Entities;entities_init(&es);defer entities_destroy(&es)
    names:Table(Name);table_init(&names,"Name");defer table_destroy(&names)
    a,b,c:=create(&es),create(&es),create(&es)
    owner:Table(u8);table_init(&owner,"Transform");defer table_destroy(&owner)
    owners:=&owner.owners
    testing.expect(t,resize(owners,len(es.generation))==nil)
    locks:=[1]Lock{{offset=lock_offset(&names,&owner),id=1,target="Transform",names={"","Test owner"}}}
    plan:=locks[:]
    names.lock_plan=&plan
    add(&names,a,name_make("a"));add(&names,b,name_make("b"));add(&names,c,name_make("c"))
    unowned:=owner.version
    table_settle(&names,&es)
    testing.expect(t,owner.version>unowned,"who owns its rows is part of what a table holds: a copy of what changed takes it")
    owned:=owner.version
    prior_version,prior_layout,last_stamp:=names.version,names.layout,names.stamps[2]
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    removed:=false
    {
        context.allocator=mem.tracking_allocator(&tracker)
        removed=raw_drop(raw(&names),type_info_of(Name),b)
    }
    testing.expect(t,removed && !has(&names,b) && row_of(&names,c)==1)
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect_value(t,names.stamps[1],last_stamp)
    testing.expect(t,names.version>prior_version && names.layout>prior_layout)
    testing.expect_value(t,owners[entity_index(b)],Row_Owner{})
    testing.expect_value(t,owners[entity_index(c)].id,u16(1))
    testing.expect(t,owner.version>owned)
    testing.expect(t,!raw_drop(raw(&names),type_info_of(Name),b))
    testing.expect(t,!raw_drop(nil,type_info_of(Name),a) && !raw_drop(raw(&names),nil,a) && !raw_drop(raw(&names),type_info_of(Name),NONE))
    remove(&names,a)
    add(&names,c,name_make("new c"))
    testing.expect(t,raw_drop(raw(&names),type_info_of(Name),c))
    table_settle(&names,&es)
    testing.expect_value(t,count(&names),1)
    testing.expect_value(t,owners[entity_index(a)],Row_Owner{})
    testing.expect_value(t,name_get(&names,c),"new c")
}

@(test)
a_row_put_back_at_once_takes_its_place_its_lock_and_no_memory :: proc(t:^testing.T) {
    es:Entities;entities_init(&es);defer entities_destroy(&es)
    names:Table(Name);table_init(&names,"Name");defer table_destroy(&names)
    owner:Table(u8);table_init(&owner,"Transform");defer table_destroy(&owner)
    a,b,c:=create(&es),create(&es),create(&es)
    locks:=[1]Lock{{offset=lock_offset(&names,&owner),id=1,target="Transform",names={"","Test owner"}}}
    plan:=locks[:]
    names.lock_plan=&plan
    add(&names,a,name_make("a"));add(&names,b,name_make("b"));add(&names,c,name_make("c"))
    table_settle(&names,&es)
    disable(&names,c)
    table_settle(&names,&es)
    value:=name_make("b")
    testing.expect(t,raw_drop(raw(&names),type_info_of(Name),b))
    seen:Seen
    _=changes(&names,&seen)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    put,again:bool
    {
        context.allocator=mem.tracking_allocator(&tracker)
        put=raw_put(raw(&names),type_info_of(Name),&es,b,&value,false)
        again=raw_put(raw(&names),type_info_of(Name),&es,b,&value,false)
    }
    testing.expect(t,put && !again)
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect(t,has(&names,b) && name_get(&names,b)=="b" && count(&names)==2)
    testing.expect_value(t,owner_at(raw(&owner),entity_index(b)).id,u16(1))
    c1:=changes(&names,&seen)
    testing.expect(t,changed(&names,c1,row_of(&names,b)) && !changed(&names,c1,row_of(&names,a)))
    // Off by itself it waits among the rows off, without the lock; a row that
    // went while off is among the entities gone.
    testing.expect(t,raw_drop(raw(&names),type_info_of(Name),c))
    c2:=changes(&names,&seen)
    testing.expect(t,len(c2.gone)==1 && c2.gone[0]==c)
    testing.expect(t,raw_put(raw(&names),type_info_of(Name),&es,c,&value,true))
    on,turned_off,found:=raw_state(raw(&names),c)
    testing.expect(t,found && !on && turned_off && count(&names)==2)
    testing.expect_value(t,owner_at(raw(&owner),entity_index(c)),Row_Owner{})
    // Not for an entity gone, nor past the room of the table.
    destroy(&es,a)
    testing.expect(t,!raw_put(raw(&names),type_info_of(Name),&es,a,&value,false))
    shrink(&names.entities)
    d:=create(&es)
    testing.expect(t,!raw_put(raw(&names),type_info_of(Name),&es,d,&value,false))
}

// A single table keeps one row on: the one turned on last. Turning one on
// turns off the one that was on, which keeps its value and comes back when
// the one on goes off or away, in the order they were turned on. One added
// while another is on comes off and is on only once turned on; with none on,
// the first one added is on.
@(test)
a_single_table_keeps_on_the_row_turned_on_last :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es);defer entities_destroy(&es)
    table:Table(i32)
    table_init(&table,"Sky");defer table_destroy(&table)
    table.single=true
    on :: proc(table:^Table(i32)) -> Entity {return count(table)==1?entity_at(table,0):NONE}
    a,b,c:=create(&es),create(&es),create(&es)
    add(&table,a,1)
    add(&table,b,2)
    table_settle(&table,&es)
    testing.expect_value(t,on(&table),a)
    _,off,_:=raw_state(raw(&table),b)
    testing.expect(t,off,"what comes while one is on comes off")
    version,shape:=table.version,table.layout
    testing.expect(t,!table_settle(&table,&es))
    testing.expect(t,table.version==version && table.layout==shape)
    enable(&table,a)
    table_settle(&table,&es)
    testing.expect(t,table.layout==shape && on(&table)==a)
    plain:Table(i32)
    table_init(&plain,"Plain");defer table_destroy(&plain)
    add(&plain,a,1);add(&plain,b,2)
    table_settle(&plain,&es)
    testing.expect(t,count(&plain)==2 && len(plain.turns)==0)

    enable(&table,b)
    table_settle(&table,&es)
    testing.expect_value(t,on(&table),b)
    testing.expect_value(t,table.values[rows_at(raw(&table),entity_index(a))-1],1)
    disable(&table,b)
    table_settle(&table,&es)
    testing.expect(t,on(&table)==a,"turning off the one on turns on the one before")

    add(&table,c,3)
    enable(&table,b)
    table_settle(&table,&es)
    testing.expect_value(t,on(&table),b)
    remove(&table,b)
    table_settle(&table,&es)
    testing.expect(t,on(&table)==a,"c was never turned on: it does not come back")
    disable(&table,a)
    table_settle(&table,&es)
    testing.expect_value(t,count(&table),0)
    enable(&table,c)
    table_settle(&table,&es)
    testing.expect_value(t,on(&table),c)

    // One added while the one on goes away in the same function is not on.
    d:=create(&es)
    add(&table,d,4)
    remove(&table,c)
    table_settle(&table,&es)
    testing.expect_value(t,count(&table),0)
    destroy(&es,d)
    table_settle(&table,&es)
    entities_settle(&es)
    e:=create(&es)
    add(&table,e,5)
    table_settle(&table,&es)
    testing.expect_value(t,on(&table),e)
}

// What a function asked waits for the settle: staged_has answers as has will after it.
@(test)
staged_has_says_what_has_will_say_when_the_function_ends :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    marks:Table(Name)
    table_init(&marks,"Name")
    defer table_destroy(&marks)
    kept,gone,turned,fresh:=create(&es),create(&es),create(&es),create(&es)
    add(&marks,kept,{});add(&marks,gone,{});add(&marks,turned,{})
    table_settle(&marks,&es)

    remove(&marks,gone)
    set_on(&marks,turned,false)
    add(&marks,fresh,{})
    testing.expect(t,staged_has(&marks,kept) && !staged_has(&marks,gone) && !staged_has(&marks,turned) && staged_has(&marks,fresh))
    testing.expect(t,has(&marks,gone) && has(&marks,turned) && !has(&marks,fresh),"has keeps the rows of before the settle")
    table_settle(&marks,&es)
    testing.expect(t,has(&marks,kept) && !has(&marks,gone) && !has(&marks,turned) && has(&marks,fresh))

    set_on(&marks,turned,true)
    testing.expect(t,staged_has(&marks,turned) && !has(&marks,turned))
    set_on(&marks,turned,false)
    testing.expect(t,!staged_has(&marks,turned),"the last turn counts")
}

@(test)
first_sole_and_entity_named_find_the_entity_a_function_asks_for :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    names:Table(Name)
    table_init(&names,"Name")
    defer table_destroy(&names)
    _,any:=first(&names)
    _,one:=sole(&names)
    testing.expect(t,!any && !one && entity_named(&names,"lift")==NONE)

    a,b:=create(&es),create(&es)
    add(&names,a,name_make("lift"))
    table_settle(&names,&es)
    e,found:=sole(&names)
    testing.expect(t,found && e==a)

    add(&names,b,name_make("door"))
    table_settle(&names,&es)
    e,found=first(&names)
    testing.expect(t,found && e==a)
    _,found=sole(&names)
    testing.expect(t,!found,"sole is the only one")
    testing.expect_value(t,entity_named(&names,"door"),b)
}

@(test)
a_component_added_without_a_value_is_zeroed_whatever_its_size :: proc(t:^testing.T) {
    Empty :: struct {}
    Small :: struct {value:u64}
    Large :: struct {bytes:[8192]u8,tail:u64}
    check :: proc(t:^testing.T,$T:typeid,name:string) {
        es:Entities
        entities_init(&es)
        defer entities_destroy(&es)
        table:Table(T)
        table_init(&table,name)
        defer table_destroy(&table)
        info:=type_info_of(T)
        // The memory the adds wait in holds what the last ones left.
        filled:T
        mem.set(&filled,0xff,size_of(T))
        first,second:=create(&es),create(&es)
        raw_add(raw(&table),info,first,&filled)
        testing.expect(t,table_settle(&table,&es))
        raw_add(raw(&table),info,second,nil)
        testing.expectf(t,table_settle(&table,&es) && has(&table,second),"%s: added",name)
        if size_of(T)==0 {return}
        zero:T
        testing.expectf(t,mem.compare_ptrs(raw_edit(raw(&table),info,second),&zero,size_of(T))==0,"%s: zeroed",name)
        testing.expectf(t,mem.compare_ptrs(raw_edit(raw(&table),info,first),&filled,size_of(T))==0,"%s: the value given stays",name)
    }
    check(t,Empty,"Empty")
    check(t,Small,"Small")
    check(t,Large,"Large")
}

// The rows by entity of a table come in pages made for the entities it has
// rows of: an entity far from the others costs a page, not room for every
// entity before it. A copy brings every row and forgets those it had, and
// the room of the entities gone is made when the first one goes.
@(test)
a_table_holds_rows_by_entity_only_where_it_has_rows :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es);defer entities_destroy(&es)
    names,copied:Table(i32)
    table_init(&names,"Name");defer table_destroy(&names)
    table_init(&copied,"Name");defer table_destroy(&copied)
    near:=create(&es)
    far:Entity
    for _ in 0..<5*ROWS_PAGE {far=create(&es)}
    add(&names,near,1);add(&names,far,2)
    table_settle(&names,&es)
    pages:=0
    for page in names.rows {if len(page)>0 {pages+=1}}
    testing.expect_value(t,pages,2)
    testing.expect(t,cap(names.gone.items)==0,"no entity went: there is no room for them yet")
    value,found:=get(&names,far)
    testing.expect(t,found && value==2 && !has(&names,entity_make(2*ROWS_PAGE,1)))
    testing.expect(t,table_copy(&copied,&names))
    value,found=get(&copied,far)
    testing.expect(t,found && value==2 && has(&copied,near))
    // A table a storage holds is copied and freed as any value is, including after edits.
    edit(&names,near)^=3
    table_settle(&names,&es)
    held:Table(i32)
    testing.expect(t,value_copy(&held,&names,type_info_of(Table(i32))))
    value,found=get(&held,far)
    testing.expect(t,found && value==2 && raw_data(held.rows[0])!=raw_data(names.rows[0]) && !table_has_edits(&held))
    edit(&held,near)^=4
    table_settle(&held,&es)
    value_free(&held,type_info_of(Table(i32)))
    seen:Seen
    _=changes(&names,&seen)
    remove(&names,far)
    table_settle(&names,&es)
    c:=changes(&names,&seen)
    testing.expect(t,!has(&names,far) && has(&names,near) && !c.all && len(c.gone)==1 && c.gone[0]==far)
    testing.expect(t,table_copy(&copied,&names))
    testing.expect(t,!has(&copied,far) && has(&copied,near) && raw_row(raw(&copied),far)<0)
}

// A row is added, new to its writer, from the add that gives it its value
// until it is written: by any write but its author's (the editor), and not by
// a read, a turn, a settle of other rows or a move of its row. It is of the row, so a copy of the table,
// a copy of what changed and a swap keep it, as a rollback does.
@(test)
a_row_is_added_until_its_writer_writes_it :: proc(t:^testing.T) {
    es:Entities
    entities_init(&es)
    defer entities_destroy(&es)
    names,kept,rolled:Table(Name)
    table_init(&names,"Name");table_init(&kept,"Name");table_init(&rolled,"Name")
    defer {table_destroy(&names);table_destroy(&kept);table_destroy(&rolled)}
    entities:[7]Entity
    for &e in entities {
        e=create(&es)
        add(&names,e,name_make("new"))
    }
    testing.expect(t,table_settle(&names,&es))
    for row in 0..<count(&names) {testing.expect(t,added(&names,row) && added(&names,row))}
    Write :: enum {Edit,Edit_At,Edit_Same,Read,Raw_Edit,Raw_Touch,Raw_Author}
    for write in Write {
        e:=entities[int(write)]
        _,_=get(&names,e)
        testing.expect(t,added(&names,row_of(&names,e)),"reading is not writing")
        switch write {
        case .Edit:      edit(&names,e)^=name_make("a")
        case .Edit_At:   edit_at(&names,row_of(&names,e))^=name_make("b")
        case .Edit_Same: edit(&names,e)^=name_make("new")
        case .Read:
        case .Raw_Edit:  raw_edit(raw(&names),type_info_of(Name),e)
        case .Raw_Touch: raw_touch(raw(&names),e)
        case .Raw_Author:
            // What the editor writes is still new to the writer, and its readers see it.
            seen:Seen
            _=touched(&names,&seen)
            (^Name)(raw_author(raw(&names),type_info_of(Name),e))^=name_make("d")
            c:=changes(&names,&seen)
            row,found:=each_changed(&names,&c)
            testing.expect(t,found && entity_at(&names,row)==e && !touched(&names,&seen))
        }
        // Until the table settles, a row asked for with edit is still new, before and after the ask.
        testing.expectf(t,added(&names,row_of(&names,e))==(write<=.Read || write==.Raw_Author),"%v",write)
    }
    // Written by its writer, with other bytes or the same, it is no longer new.
    testing.expect(t,!table_settle(&names,&es))
    for write in Write {testing.expectf(t,added(&names,row_of(&names,entities[int(write)]))==(write==.Read || write==.Raw_Author),"%v",write)}
    // A row turned off and on, and one whose row moved when another went, are as they were.
    mark:Copy_Mark
    testing.expect(t,table_copy_changed(&kept,&names,&mark))
    disable(&names,entities[3]);remove(&names,entities[0])
    testing.expect(t,table_settle(&names,&es))
    enable(&names,entities[3])
    testing.expect(t,table_settle(&names,&es))
    testing.expect(t,added(&names,row_of(&names,entities[3])) && !added(&names,row_of(&names,entities[5])) && !added(&names,row_of(&names,entities[1])))
    // An add over a row gives it a value again; writable hands out every row.
    add(&names,entities[1],name_make("again"))
    testing.expect(t,!table_settle(&names,&es) && added(&names,row_of(&names,entities[1])))
    testing.expect(t,table_copy(&rolled,&names) && table_copy_changed(&kept,&names,&mark))
    for other in ([2]^Table(Name){&rolled,&kept}) {
        for row in 0..<count(&names) {testing.expect_value(t,added(other,row_of(other,entity_at(&names,row))),added(&names,row))}
    }
    _=writable(&names)
    for row in 0..<count(&names) {testing.expect(t,!added(&names,row))}
    table_swap(&names,&rolled)
    testing.expect(t,added(&names,row_of(&names,entities[1])) && added(&names,row_of(&names,entities[3])))
    // Every stamp a reader compares still grows.
    seen:Seen
    testing.expect(t,touched(&names,&seen))
    add(&names,create(&es),name_make("late"))
    testing.expect(t,table_settle(&names,&es) && touched(&names,&seen))
    c:=changes(&names,&seen)
    testing.expect(t,!c.written)
    edit_at(&names,0).text[0]='z'
    c=changes(&names,&seen)
    row,found:=each_changed(&names,&c)
    testing.expect(t,found && row==0 && !added(&names,0))
}

// A join goes through the rows on of its first table whose entity has the
// others on, whatever the access to each, and gives their values and the row
// of the first: reading stamps nothing, and edit_at of that row writes it.
@(test)
a_join_gives_the_entities_that_have_every_table_on :: proc(t:^testing.T) {
    es:Entities
    testing.expect(t,entities_init(&es))
    defer entities_destroy(&es)
    a,b:Table(i32)
    c:Table(f32)
    table_init(&a,"a");table_init(&b,"b");table_init(&c,"c")
    defer {table_destroy(&a);table_destroy(&b);table_destroy(&c)}
    all:[8]Entity
    for &e,i in all {
        e=create(&es)
        add(&a,e,i32(i))
        if i%2==0 {add(&b,e,i32(10*i))}
        if i%3!=2 {add(&c,e,f32(i))}
    }
    table_settle(&a,&es);table_settle(&b,&es);table_settle(&c,&es)
    disable(&b,all[4]);table_settle(&b,&es)
    version:=a.version
    j:=join(&a,&b,&c)
    seen:[dynamic]Entity
    defer delete(seen)
    for e,x,y,z in each_joined(&j) {
        testing.expect(t,entity_at(&a,j.row)==e && x==at(&a,j.row) && y==10*x && z==f32(x))
        append(&seen,e)
        edit_at(&a,j.row)^+=100
    }
    testing.expect(t,len(seen)==2 && seen[0]==all[0] && seen[1]==all[6] && a.version>version,"the entities with all three on, written through the row of the first")
    pairs:=join(&c,&b)
    n:=0
    for e,z,y in each_joined(&pairs) {
        testing.expect(t,has(&b,e) && y==10*i32(z))
        n+=1
    }
    testing.expect_value(t,n,2)
    empty:Table(i32)
    table_init(&empty,"empty")
    defer table_destroy(&empty)
    none:=join(&empty,&b,&c)
    for _ in each_joined(&none) {testing.fail(t)}
}


@(test)
dirty_edits_preserve_changes_among_unchanged_precise_edits :: proc(t:^testing.T) {
    allocation:=Copy_Allocation{remaining=100,owner=context.allocator}
    es:Entities;entities_init(&es);defer entities_destroy(&es)
    table:Table(Name);table_init(&table,"Name",{copy_allocator,&allocation})
    defer table_destroy(&table)
    a,b:=create(&es),create(&es)
    add(&table,a,name_make("a"));add(&table,b,name_make("b"))
    table_settle(&table,&es)
    _=edit_dirty(&table,a)
    _=edit_dirty(&table,b)
    testing.expect(t,!table_has_edits(&table))
    _=edit(&table,a)
    table_settle(&table,&es)
    unchanged:=stamp(&table,row_of(&table,a))
    allocation.remaining=0
    requests,before:=allocation.requests,version(&table)
    _=edit(&table,a)
    edit_dirty(&table,b)^=name_make("c")
    _=edit(&table,a)
    table_settle(&table,&es)
    testing.expect_value(t,allocation.requests,requests)
    testing.expect_value(t,stamp(&table,row_of(&table,a)),unchanged)
    testing.expect(t,stamp(&table,row_of(&table,b))>before && version(&table)>before)
}


@(test)
a_row_turned_off_and_on_takes_no_memory :: proc(t:^testing.T) {
    allocation:=Copy_Allocation{remaining=100,owner=context.allocator}
    es:Entities;entities_init(&es);defer entities_destroy(&es)
    table:Table(i32);table_init(&table,"number",{copy_allocator,&allocation})
    defer table_destroy(&table)
    e:=create(&es)
    add(&table,e,1)
    table_settle(&table,&es)
    testing.expect(t,has(&table,e))
    // The first row that goes makes the room of gone.
    disable(&table,e)
    testing.expect(t,table_settle(&table,&es) && !has(&table,e) && row_off(&table,0))

    allocation.remaining=0
    requests:=allocation.requests
    enable(&table,e)
    testing.expect(t,table_settle(&table,&es) && has(&table,e) && !row_off(&table,0))
    disable(&table,e)
    testing.expect(t,table_settle(&table,&es) && !has(&table,e) && row_off(&table,0))
    testing.expect_value(t,allocation.requests,requests)
}

@(test)
each_borrows_enabled_rows_without_allocating :: proc(t:^testing.T) {
    empty:Rows(Name,.Write)
    for _ in each(&empty) {testing.fail(t)}
    for _ in each_edit(&empty) {testing.fail(t)}
    for n in ([?]int{0,1,8}) {
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        context.allocator=mem.tracking_allocator(&tracker)
        es:Entities
        entities_init(&es)
        defer entities_destroy(&es)
        names:Table(Name)
        table_init(&names,"Name")
        defer table_destroy(&names)
        off:=create(&es)
        add(&names,off,name_make("off"))
        for _ in 0..<n {add(&names,create(&es),name_make("on"))}
        table_settle(&names,&es)
        disable(&names,off)
        table_settle(&names,&es)
        testing.expect(t,table_edit_reserve(&names,n))
        for i in 0..<n {edit_at(&names,i)} // consume added before measuring steady edits
        table_settle(&names,&es)
        before,allocs:=names.version,tracker.total_allocation_count
        seen,edited:=0,0
        borrowed:=true
        reader:=rows(read(&names))
        for e,name in each(&reader) {
            borrowed&&=e!=off && e==entity_at(&names,seen) && name.ptr==&names.values[seen]
            seen+=1
        }
        unstamped:=names.version==before
        writer:=rows(&names)
        for e,name in each_edit(&writer) {
            borrowed&&=e!=off && e==entity_at(&names,edited) && name==&names.values[edited]
            if writer.row==0 {name^=name_make("changed")}
            edited+=1
        }
        testing.expect_value(t,tracker.total_allocation_count,allocs)
        testing.expect(t,unstamped && borrowed && seen==n && edited==n)
        table_settle(&names,&es)
        for row in 0..<n {testing.expect_value(t,stamp(&names,row)>before,row==0)}
    }
}

@(test)
owned_views_filter_before_writing_or_stamping :: proc(t:^testing.T) {
    #assert(size_of(Owned(Name))==2*size_of(rawptr))
    es:Entities;entities_init(&es);defer entities_destroy(&es)
    names:Table(Name);table_init(&names,"Name");defer table_destroy(&names)
    tags:Table(Remote);table_init(&tags,"Remote");defer table_destroy(&tags)
    other,locked,local:=create(&es),create(&es),create(&es)
    add(&tags,other,{})
    table_settle(&tags,&es)
    add(&names,other,name_make("other"))
    add(&names,locked,name_make("locked"))
    rw:=Owned(Name){&names,read(&tags)}
    ro:=Owned(Name,.Read){read(&names),read(&tags)}
    add(&names,local,name_make("local"))
    table_settle(&names,&es)
    resize(&names.owners,len(es.generation))
    names.owners[entity_index(locked)]={generation=entity_generation(locked),id=1}
    version:=names.version
    _,visible:=get(ro,other)
    testing.expect(t,!visible)
    for e in ([2]Entity{other,locked}) {
        testing.expect(t,edit(rw,e)==nil)
    }
    testing.expect(t,len(names.pending)==0 && names.version==version && len(names.edits)==0)
    seen:=0
    it:=rows(ro)
    for e,v in each(&it) {
        value,ok:=get(rw,e)
        testing.expect(t,ok && e!=other && v.ptr^==value)
        seen+=1
    }
    testing.expect(t,seen==2 && names.version==version)
    writes:=rows(rw)
    for e,v in each_edit(&writes) {
        testing.expect_value(t,e,local)
        v^=name_make("written")
    }
    testing.expect(t,len(names.edits)==1 && names.stamps[0]<=version && names.stamps[1]<=version)
    table_settle(&names,&es)
    testing.expect_value(t,name_get(&names,local),"written")
    testing.expect(t,edit(rw,local)!=nil)
    table_settle(&names,&es)
}
