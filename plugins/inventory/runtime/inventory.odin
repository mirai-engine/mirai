package inventory

import "mirai:core"
import "mirai:engine/scene"

Inventory_Tags :: struct {bits:scene.Tag_Bits}
Amount :: struct {item:core.Record(Inventory_Item),count:i32}

CELLS :: 64
EQUIPMENT :: 8
AUTO :: u8(255)

Craft_Job :: struct {
    recipe:core.Record(Craft_Recipe),
    station:core.Entity,
    ends:u64,
}

@(component,description="Grid stacks, tagged equipment slots and a pending craft.")
Inventory :: struct {
    width,height:u8,
    equipment:[EQUIPMENT]scene.Tags, // all required, zero disables the slot
    slots:[CELLS+EQUIPMENT]Amount, // row-major anchors, then equipment
    job:Craft_Job `mirai:"readonly"`,
}

INVENTORY_DEFAULT :: Inventory{width=8,height=8}

@(params)
Catalog :: struct {
    items:core.Records(Inventory_Item),
    recipes:core.Records(Craft_Recipe),
}

Op :: enum u8 {Move,Consume,Produce,Start,Finish,Cancel}
Request :: struct {
    op:Op,
    owner,to:core.Entity, // to absent: move within owner
    amount:Amount,
    from,at:u8,
    recipe:core.Record(Craft_Recipe),
    station:core.Entity,
    tag:u64,
}

Error :: enum u8 {
    None,Invalid,Missing,Occupied,Full,Wrong_Slot,Station,Tool,Busy,No_Job,Early,
}

@(storage,queue)
Inventory_Requests :: struct {using queue:core.Queue(Request)}

Result :: struct {request:Request,error:Error}

@(storage)
Inventory_Results :: struct {using events:core.Events(Result)}

request :: proc(requests:^Inventory_Requests,r:Request) {
    if requests!=nil {core.offer(&requests.queue,r)}
}

@(step="fixed",stage="apply",server)
inventory_apply :: proc(
    bags:^core.Table(Inventory),tags:^core.Table(scene.Tags,.Read),data:Catalog,
    requests:^Inventory_Requests,results:^Inventory_Results,time:core.Time,problems:^core.Problems,
) {
    ROOM :: core.QUEUE_FIRST_ROOM
    core.queue_serve(&requests.queue,ROOM,problems,"inventory.requests","inventory requests",
        "the inventory request capacity")
    if cap(results.items)<4*ROOM && reserve(&results.items,4*ROOM)!=nil {
        core.report(problems,core.NONE,"inventory.memory","out of memory for inventory results")
        return
    }
    dropped:=false
    for r in core.take(&requests.queue) {
        if len(results.items)>=cap(results.items) {
            results.lost+=1
            dropped=true
            continue
        }
        core.events_push(&results.events,Result{r,transaction(bags,tags,data,r,time)},cap(results.items))
    }
    if dropped {
        core.report(problems,core.NONE,"inventory.results","inventory results full, submit fewer requests")
    }
}

// Work only on local copies until both sides fit, including moves within a single bag.
@(private)
transaction :: proc(
    bags:^core.Table(Inventory),tags:^core.Table(scene.Tags,.Read),data:Catalog,r:Request,time:core.Time,
) -> Error {
    bag,found:=core.get(bags,r.owner)
    if !found {return .Missing}
    original:=bag
    switch r.op {
    case .Cancel:
        if bag.job.recipe=={} {return .No_Job}
        bag.job={}
    case .Start,.Finish:
        job:=bag.job
        if r.op==.Start {
            if job.recipe!={} {return .Busy}
            job={recipe=r.recipe,station=r.station}
        } else {
            if job.recipe=={} {return .No_Job}
            if !core.due(time,job.ends) {return .Early}
        }
        recipe,known:=core.record_get(data.recipes,job.recipe)
        if !known || !recipe_valid(recipe) {return .Invalid}
        craft(&bag,tags,data.items,job.station,recipe) or_return
        if r.op==.Start {
            job.ends=core.deadline(time,recipe.seconds)
            core.edit(bags,r.owner).job=job
            return .None
        }
        bag.job={}
    case .Move,.Consume,.Produce:
        if r.amount.count<=0 || r.amount.item=={} {return .Invalid}
        src_full:=r.op==.Move && r.from!=AUTO && int(r.from)<len(bag.slots) && bag.slots[r.from]==r.amount
        if r.op!=.Produce {take(&bag,data.items,r.amount,r.from) or_return}
        if r.op==.Move && r.to!=core.NONE && r.to!=r.owner {
            other,exists:=core.get(bags,r.to)
            if !exists {return .Missing}
            move_place(&bag,&other,data.items,r.amount,r.from,r.at,src_full) or_return
            core.edit(bags,r.to)^=other
        } else if r.op!=.Consume {
            move_place(&bag,&bag,data.items,r.amount,r.from,r.at,src_full) or_return
        }
    case: return .Invalid
    }
    if bag!=original {core.edit(bags,r.owner)^=bag}
    return .None
}

@(private)
move_place :: proc(
    src,dst:^Inventory,items:core.Records(Inventory_Item),amount:Amount,from,at:u8,can_swap:bool,
) -> Error {
    try:=dst^
    err:=put(&try,items,amount,at)
    if err==.None {
        dst^=try
        return .None
    }
    if !can_swap || (err!=.Occupied && err!=.Full) || at==AUTO || int(at)>=len(dst.slots) {return err}
    displaced:=dst.slots[at]
    if displaced=={} {return err}
    a,b:=src^,dst^
    if src==dst {
        a.slots[at]={}
        put(&a,items,amount,at) or_return
        put(&a,items,displaced,from) or_return
        src^=a
        return .None
    }
    b.slots[at]={}
    put(&b,items,amount,at) or_return
    put(&a,items,displaced,from) or_return
    src^,dst^=a,b
    return .None
}

@(private)
take :: proc(bag:^Inventory,items:core.Records(Inventory_Item),amount:Amount,from:u8) -> Error {
    if _,known:=core.record_get(items,amount.item);!known {return .Invalid}
    if from!=AUTO && int(from)>=len(bag.slots) {return .Invalid}
    left:=amount.count
    for &slot,i in bag.slots {
        if from!=AUTO && int(from)!=i || slot.item!=amount.item || slot.count<=0 {continue}
        used:=min(left,slot.count)
        slot.count-=used
        left-=used
        if slot.count==0 {slot={}}
        if left==0 {return .None}
    }
    return .Missing
}

@(private)
item_valid :: proc(item:Inventory_Item) -> bool {
    return item.stack>0 && item.width>0 && item.height>0 && i64(item.width)*i64(item.height)<=CELLS
}

@(private)
footprint :: proc(width,height,at:int,item:Inventory_Item) -> (mask:u64) {
    w,h:=int(item.width),int(item.height)
    if w<=0 || h<=0 || w>width-at%width || h>height-at/width {return 0}
    row:=(~u64(0))>>uint(CELLS-w)
    for y in 0..<h {mask|=row<<uint(at+y*width)}
    return
}

// Occupancy is derived only when placing something. No cache to invalidate on load or reload.
@(private)
put :: proc(bag:^Inventory,items:core.Records(Inventory_Item),amount:Amount,at:u8) -> Error {
    item,known:=core.record_get(items,amount.item)
    if !known || !item_valid(item) || amount.count<=0 {return .Invalid}
    if at!=AUTO && at>=CELLS {
        if int(at)>=len(bag.slots) || amount.count!=1 {return .Wrong_Slot}
        need:=bag.equipment[at-CELLS]
        if need.bits==0 || !scene.tag_has_all({item.tags.bits},need) {return .Wrong_Slot}
        if bag.slots[at]!={} {return .Occupied}
        bag.slots[at]=amount
        return .None
    }
    w,h:=int(bag.width),int(bag.height)
    if w*h==0 || w*h>CELLS || at!=AUTO && int(at)>=w*h {return .Invalid}
    occupied:u64
    left:=amount.count
    for &slot,i in bag.slots[:CELLS] {
        if slot=={} {continue}
        def,ok:=core.record_get(items,slot.item)
        if !ok || slot.count<=0 || slot.count>def.stack {return .Invalid}
        mask:=footprint(w,h,i,def)
        if mask==0 || occupied&mask!=0 {return .Invalid}
        occupied|=mask
        if slot.item==amount.item && (at==AUTO || i==int(at)) {
            added:=min(left,item.stack-slot.count)
            slot.count+=added
            left-=added
        }
    }
    if left==0 {return .None}
    for i in 0..<w*h {
        if at!=AUTO && i!=int(at) {continue}
        mask:=footprint(w,h,i,item)
        if mask==0 || occupied&mask!=0 {continue}
        placed:=min(left,item.stack)
        bag.slots[i]={amount.item,placed}
        occupied|=mask
        left-=placed
        if left==0 {return .None}
    }
    return .Full
}
