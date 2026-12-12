package editor

import "base:runtime"
import "core:hash/xxhash"
import "core:math"
import "core:mem"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"

// The past of a run, to go back to any frame it played, look at it and play
// on from there. Each frame leaves what it gave its World (host.Frame_Record:
// its time and its input, plus any view the editor supplied). The World is copied
// whole only now and then, as keyframes. Going to a frame takes the keyframe
// before it and plays again the frames between, as the rollback of the
// network does, with Time.resimulating: the fixed ticks are deterministic from
// a copy, so what comes out is what played. A hash of the transforms each
// frame left says whether it was. What an edit changes between frames is in
// no frame: a paused run that plays on after one keeps its World as a
// keyframe first. The frames span Play_History.seconds and
// the keyframes fit in Play_History.megabytes: what their copies take is
// counted, and they are spaced so that those that fit span that time, at
// least HISTORY_KEY_TICKS apart. A run on the network keeps none: its past
// belongs to its server.

@(storage)
Play_History :: struct {
    on:bool,
    seconds:f32,   // of the past a run keeps
    megabytes:int, // the copies of a run take at most
}
// Enabled by default only in optimized (release) builds: in dev builds
// (-o:minimal), periodic World keyframe copies still add ~4 ms per snapshot.
PLAY_HISTORY_DEFAULT :: Play_History{on=ODIN_OPTIMIZATION_MODE>=.Speed,seconds=10,megabytes=256}

// Frames a second the ring of frames holds room for, at most.
@(private) HISTORY_FRAME_RATE :: 240
// Ticks from one keyframe to the next at least: a run pays a copy of what
// changed in its World that often at most, and going to a frame plays again
// fewer ticks than these. A history too short for HISTORY_KEYS_LEAST
// keyframes that far apart spaces them closer.
@(private) HISTORY_KEY_TICKS :: 30
@(private) HISTORY_KEYS_LEAST :: 8

Run_History :: struct {
    frames:[]History_Frame,
    frame_first,frame_count:int, // the oldest frame kept and how many are
    serial:u64,      // of the newest frame kept: frames count from 1 since the run began
    at:u64,          // the frame the World is at; serial while it plays on
    keys:[]History_Slot,
    first,count:int, // the oldest keyframe and how many are kept
    limit:int,       // the keyframes the budget leaves; len(keys) until it is reached
    interval:u64,    // ticks from one keyframe to the next: it grows with what a keyframe takes
    budget:i64,      // bytes of the keyframes
    counted:base.Counted, // the allocator of every keyframe: what they take
    failed:bool,     // a copy found no memory: the ring keeps what it has
    fingerprint:u64, // of the tables and queues as the current frame left them
    queues:[dynamic]uintptr, // offsets of request arrays in the World
    reading:bool,    // replaying on a temporary World with its own table versions
    viewport:Maybe(core.View), // last view the editor wrote between game frames
    held:bool,       // paused since the last frame: an edit may have changed it
}

History_Frame :: struct {
    record:host.Frame_Record,
    viewport:Maybe(core.View),
    tick:u64,      // the World after the frame
    seconds:f64,
    hash:u64,      // of the transforms it left
}

History_Slot :: struct {
    world:rawptr, // nil: never used
    marks:[]core.Copy_Mark,
    frame:u64,    // it is the World after that frame
    tick:u64,
    seconds:f64,
    accumulator:f64, // Frame_Time.accumulator, which the copy does not carry
    edited:bool,     // made from an edit while paused: the frames before it do not lead to it
}

@(private)
history_bytes :: proc(h:^Run_History) -> i64 {return base.counted_bytes(&h.counted)}

// The ring of a run, made the first time it keeps a frame; nil when the run
// keeps none.
@(private)
history_of :: proc(s:^Session,r:^Run) -> ^Run_History {
    if r.history!=nil {return r.history}
    p:=s.play_history
    if p==nil || !p.on || r.history_off {return nil}
    if network:=core.world_storage_of(run_ref(s,r),core.Network);network!=nil && network.role!=.Standalone {return nil}
    rate:=s.app.tick_dt>0?1/s.app.tick_dt:f32(core.SIMULATION_SETTINGS_DEFAULT.tick_rate)
    keys:=clamp(int(math.round(p.seconds*rate)),2,36000)
    frames:=clamp(int(math.ceil(p.seconds*HISTORY_FRAME_RATE)),2,HISTORY_FRAME_RATE*600)
    h,error:=new(Run_History,s.app.allocator)
    if error!=nil {r.history_off=true;return nil}
    h.keys,error=make([]History_Slot,keys,s.app.allocator)
    if error==nil {h.frames,error=make([]History_Frame,frames,s.app.allocator)}
    h.queues.allocator=s.app.allocator
    if error==nil {
        for &info in s.info.storages {
            if info.place!=.World || info.local || info.by_world || info.info==nil {continue}
            storage,ok:=runtime.type_info_base(info.info).variant.(^runtime.Type_Info_Struct)
            if !ok {continue}
            for i in 0..<int(storage.field_count) {
                if queue_item_type(storage.types[i])==nil {continue}
                if append(&h.queues,info.offset+storage.offsets[i])!=1 {error=.Out_Of_Memory;break}
            }
            if error!=nil {break}
        }
    }
    if error!=nil {
        delete(h.queues)
        delete(h.frames,s.app.allocator)
        delete(h.keys,s.app.allocator)
        free(h,s.app.allocator)
        r.history_off=true
        return nil
    }
    h.limit,h.interval=keys,u64(clamp(keys/HISTORY_KEYS_LEAST,1,HISTORY_KEY_TICKS))
    // A run paused before its first frame, as play.step pauses it, holds from then on.
    h.held=play_paused(s)
    h.budget=i64(max(p.megabytes,1))*1024*1024
    base.counted_init(&h.counted,s.app.allocator)
    r.history=h
    return h
}

history_free :: proc(s:^Session,r:^Run) {
    h:=r.history
    if h==nil {return}
    for &slot in h.keys {history_slot_free(s,h,&slot)}
    delete(h.keys,s.app.allocator)
    delete(h.frames,s.app.allocator)
    delete(h.queues)
    free(h,s.app.allocator)
    r.history=nil
}

@(private)
history_slot_free :: proc(s:^Session,h:^Run_History,slot:^History_Slot) {
    // Storage destructors release bare slices through the allocator used for the keyframe.
    context.allocator=base.counted_allocator(&h.counted)
    if slot.world!=nil {
        core.world_destroy(s.info,.World,slot.world)
        mem.free(slot.world)
    }
    delete(slot.marks)
    slot^={}
}

// The n-th keyframe and the n-th frame kept, from the oldest.
@(private)
history_at :: proc "contextless" (h:^Run_History,n:int) -> ^History_Slot {return &h.keys[(h.first+n)%len(h.keys)]}
@(private)
history_frame_at :: proc "contextless" (h:^Run_History,n:int) -> ^History_Frame {return &h.frames[(h.frame_first+n)%len(h.frames)]}

// The frame of a serial while it is kept; nil otherwise.
@(private)
history_frame_of :: proc "contextless" (h:^Run_History,serial:u64) -> ^History_Frame {
    if h==nil || h.frame_count==0 || serial==0 || serial>h.serial || serial+u64(h.frame_count)<=h.serial {return nil}
    return history_frame_at(h,h.frame_count-1-int(h.serial-serial))
}

// A walk over the frames kept after a first one, up to a tick: what looking at
// the past plays, a sample every some ticks.
History_Walk :: struct {
    h:^Run_History,
    at:u64, // the serial of the frame it gave last
    to:u64,
    every:u64,
    last:u64, // the tick of the frame that was due last
}

history_walk :: proc "contextless" (h:^Run_History,first,to,every:u64) -> History_Walk {
    return {h=h,at=first,to=to,every=every,last=history_frame_of(h,first).tick}
}

// The next frame up to the tick to, and whether it is due: every ticks past
// the last that was.
history_walk_next :: proc "contextless" (walk:^History_Walk) -> (f:^History_Frame,due,more:bool) {
    walk.at+=1
    if walk.at>walk.h.serial {return}
    f=history_frame_of(walk.h,walk.at)
    if f==nil || f.tick>walk.to {return nil,false,false}
    due=f.tick>=walk.last+walk.every
    if due {walk.last=f.tick}
    return f,due,true
}

// What says that a replay left the World as the frame did.
@(private)
history_hash :: proc(w:core.World_Ref) -> u64 {
    h:=u64(0)
    if t:=core.world_storage_of(w,core.Time);t!=nil {h=t.tick}
    if transforms:=core.world_table_of(w,core.Transform);transforms!=nil && len(transforms.values)>0 {
        h~=xxhash.XXH3_64_default(mem.slice_to_bytes(transforms.values[:]))
    }
    return h
}

// Table versions, living entities and requests added between frames.
@(private)
history_fingerprint :: proc(w:core.World_Ref,h:^Run_History) -> u64 {
    key:=u64(core.world_entities(w).alive)
    for &info in w.info.tables {
        if info.place!=w.place {continue}
        t:=core.world_table_at(w,&info)
        key=base.hash_u64(key~t.version)
    }
    // An external request appends without writing a table. A storage revision
    // also moves when an inspector asks for a mutable pointer and writes nothing.
    for offset in h.queues {
        items:=cast(^runtime.Raw_Dynamic_Array)(uintptr(w.data)+offset)
        key=base.hash_u64(key~u64(items.len))
    }
    return key
}

// Drops the past after the frame the World is at.
@(private)
history_branch :: proc(h:^Run_History) {
    if h.at>=h.serial {return}
    h.frame_count-=int(h.serial-h.at)
    h.serial=h.at
    for h.count>0 && history_at(h,h.count-1).frame>h.at {h.count-=1}
}

// Before a frame of a run that was paused: a World that an edit changed since
// the frame it is at becomes that frame, as a keyframe, and the past after it
// goes. Going back to it then finds the edit. Content that loaded again since
// that frame is an edit too, while the run plays or not: the frames before it
// read what it replaced.
history_before :: proc(s:^Session,r:^Run) {
    h:=r.history
    if h==nil {return}
    f:=history_frame_of(h,h.at)
    reloaded:=f!=nil && host.content_reloaded_after(s.app,f.record.content)
    if !reloaded && !h.held && r.owner==0 {return}
    if r.owner==0 && !play_paused(s) {h.held=false}
    w:=run_ref(s,r)
    fingerprint:=history_fingerprint(w,h)
    t:=core.world_storage_of(w,core.Time)
    if !reloaded && fingerprint==h.fingerprint || f==nil || t==nil {return}
    history_branch(h)
    if h.count>0 && history_at(h,h.count-1).frame==h.at {h.count-=1}
    history_key(s,h,w,t,edited=true)
    f.hash=history_hash(w)
    h.fingerprint=fingerprint
}

// The paused run plays on: from the newest frame it played, or with here from
// the frame it is at, without the past after it.
history_resume :: proc(s:^Session,r:^Run,here:bool) {
    h:=r.history
    if h==nil {return}
    if here {
        history_branch(h)
    } else if h.at<h.serial && !history_seek(s,r,h.serial).ok {
        notify(s,"No memory to go back to the newest frame: the game plays on from here")
    }
}

// Keeps the frame a run just played, with what it gave its World. A frame
// played after going back drops the past that was after it. Now and then the
// World is copied as a keyframe.
history_frame :: proc(s:^Session,r:^Run,record:^host.Frame_Record) {
    w:=run_ref(s,r)
    t:=core.world_storage_of(w,core.Time)
    if t==nil {return}
    h:=history_of(s,r)
    if h==nil {return}
    history_branch(h)
    if h.frame_count==len(h.frames) {
        h.frame_first=(h.frame_first+1)%len(h.frames)
        h.frame_count-=1
    }
    h.serial+=1
    h.at=h.serial
    h.frame_count+=1
    history_frame_at(h,h.frame_count-1)^={record=record^,viewport=h.viewport,tick=t.tick,seconds=t.seconds,hash=history_hash(w)}
    h.viewport=nil
    h.fingerprint=history_fingerprint(w,h)
    // A keyframe whose frames after it are gone leads nowhere but to itself.
    oldest:=h.serial+1-u64(h.frame_count)
    for h.count>1 && history_at(h,1).frame<=oldest {
        h.first=(h.first+1)%len(h.keys)
        h.count-=1
    }
    if h.count>0 && t.tick<history_at(h,h.count-1).tick+h.interval {return}
    history_key(s,h,w,t)
}

// Copies the World of a run as the keyframe of the frame it is at.
@(private)
history_key :: proc(s:^Session,h:^Run_History,w:core.World_Ref,t:^core.Time,edited:=false) {
    zone:base.Profile_Scope
    if host.profile_active(s.app) {zone=base.profile_begin(&s.app.profiler.profile,host.PROFILE_MAIN,"history")}
    defer base.profile_end(zone)
    allocator:=base.counted_allocator(&h.counted)
    if h.count==h.limit {
        // The oldest copy becomes the newest: its World is copied over again.
        oldest:=history_at(h,0)
        h.first=(h.first+1)%len(h.keys)
        h.count-=1
        if next:=history_at(h,h.count);next!=oldest {next^,oldest^=oldest^,next^}
    }
    slot:=history_at(h,h.count)
    copied:=false
    {
        context.allocator=allocator
        if slot.world==nil {
            data,error:=mem.alloc(max(s.info.sizes[.World],1),max(s.info.aligns[.World],1),allocator)
            if error==nil && data!=nil {
                slot.world=data
                marks,marks_error:=make([]core.Copy_Mark,core.copy_marks_count(s.info),allocator)
                slot.marks=marks
                if marks_error!=nil || !core.world_init(s.info,.World,data,allocator) {history_slot_free(s,h,slot)}
            }
        }
        if slot.world!=nil {
            copied=core.world_copy_changed(s.info,slot.world,w.data,slot.marks)
        }
    }
    if !copied {
        // Without memory for it the ring keeps what it has, smaller.
        history_slot_free(s,h,slot)
        h.limit=max(h.count,1)
        h.failed=true
        return
    }
    slot.frame,slot.tick,slot.seconds,slot.edited=h.serial,t.tick,t.seconds,edited
    if f:=core.world_storage_of(w,core.Frame_Time);f!=nil {slot.accumulator=f.accumulator}
    h.count+=1
    // Over the budget, the oldest copies go and their slots stay empty.
    for history_bytes(h)>h.budget && h.count>1 {
        history_slot_free(s,h,history_at(h,0))
        h.first=(h.first+1)%len(h.keys)
        h.count-=1
        h.limit=h.count
    }
    // The keyframes the budget holds span the time asked for: as what one takes grows with its World,
    // they are spaced further.
    fit:=max(int(h.budget/max(history_bytes(h)/i64(h.count),1)),2)
    if fit<len(h.keys) {
        h.interval=max(h.interval,u64((len(h.keys)+fit-1)/fit))
        h.limit=min(h.limit,fit)
    }
}

// The frame that first reached the newest tick at or before tick, among
// those it can go to: where going to that tick lands. 0 when none.
history_frame_for :: proc(h:^Run_History,tick:u64) -> u64 {
    if h==nil || h.count==0 {return 0}
    oldest:=history_at(h,0).frame
    found:=u64(0)
    for serial:=h.serial;serial>=oldest && serial>0;serial-=1 {
        f:=history_frame_of(h,serial)
        if f==nil {break}
        if f.tick>tick {continue}
        if found!=0 && f.tick<history_frame_of(h,found).tick {break}
        found=serial
    }
    return found
}

// The frame that first reached a tick after tick; 0 when none.
history_frame_after :: proc(h:^Run_History,tick:u64) -> u64 {
    if h==nil || h.count==0 {return 0}
    for serial:=history_at(h,0).frame;serial<=h.serial;serial+=1 {
        if f:=history_frame_of(h,serial);f!=nil && f.tick>tick {return serial}
    }
    return 0
}

History_Seek :: struct {
    ok:bool,
    replayed:int,  // frames played again
    matches:bool,  // what they left is what played
}

// The World of a run goes to the frame serial: from where it is when that is
// at or before it and after the keyframe that leads there, as the frame it is
// at left it, or else from that keyframe, playing the frames between again. Not ok when the frame cannot
// be reached, or without memory for the copy: then the run stays as it was.
history_seek :: proc(s:^Session,r:^Run,serial:u64) -> (result:History_Seek) {
    h:=r.history
    if h==nil || h.count==0 || serial==0 || serial>h.serial {return}
    key:^History_Slot
    for n:=h.count-1;n>=0;n-=1 {
        if slot:=history_at(h,n);slot.frame<=serial {key=slot;break}
    }
    if key==nil {return}
    w:=run_ref(s,r)
    // A World an edit changed since the frame it is at leads to no other frame: the keyframe does.
    edited:=h.at!=serial && history_fingerprint(w,h)!=h.fingerprint
    if (edited || h.at<key.frame || h.at>serial) && !history_load(s,r,key) {return}
    kept:=extras_mark(s.app)
    for h.at<serial {
        f:=history_frame_of(h,h.at+1)
        if f==nil || !history_replay(s,r,f) {break}
        result.replayed+=1
    }
    extras_drop(s.app,kept)
    s.view_cut=true
    h.fingerprint=history_fingerprint(w,h)
    result.ok=h.at==serial
    if !h.reading {h.viewport=nil}
    reached:=history_frame_of(h,h.at)
    result.matches=result.ok && (reached==nil || reached.hash==history_hash(w))
    return
}

// The World of a run becomes the keyframe: only what it changed since that copy is brought back
// (core.world_restore). False without memory, and then it stays as it was.
@(private)
history_load :: proc(s:^Session,r:^Run,key:^History_Slot) -> bool {
    h:=r.history
    w:=run_ref(s,r)
    if h.reading {
        // Only a seek on the live World can use or advance its copy marks.
        if !core.world_copy(s.info,r.world,key.world) {return false}
    } else {
        if !host.app_world_replace(s.app,r.world,key.world,key.marks) {return false}
        for n in 0..<h.count {
            if other:=history_at(h,n);other!=key {core.copy_marks_follow(w,key.marks,other.marks)}
        }
        core.copy_marks_follow(w,key.marks,key.marks)
    }
    if f:=core.world_storage_of(w,core.Frame_Time);f!=nil {f.accumulator=key.accumulator}
    h.at=key.frame
    return true
}

// The frame after the one the World of a run is at, played again: no sound,
// no message to the network, no problem counted twice. What it adds to the
// frame of the editor is the caller's to drop.
@(private)
history_replay :: proc(s:^Session,r:^Run,f:^History_Frame) -> bool {
    w:=run_ref(s,r)
    t:=core.world_storage_of(w,core.Time)
    if t==nil {return false}
    if viewport,held:=f.viewport.?;held {
        if view:=core.world_storage_of(w,core.View);view!=nil {view^=viewport}
    }
    t.resimulating=true
    host.app_game_frame(s.app,r.world,host.ALL_PHASES-{.Render},replay=&f.record)
    t.resimulating=false
    r.history.at+=1
    return true
}

// A read starts from a keyframe in a registered World of its own. Replaying on
// the live World's slot would also replace the resources plugins keep by World_Id.
History_Saved :: struct {
    world:rawptr,
    at,fingerprint:u64,
    view_cut:bool,
}

@(private)
history_save :: proc(s:^Session,r:^Run) -> (saved:History_Saved,ok:bool) {
    h:=r.history
    if h==nil || h.reading {return}
    data:=host.app_world_create(s.app)
    if data==nil {return}
    saved={world=r.world,at=h.at,fingerprint=h.fingerprint,view_cut=s.view_cut}
    r.world=data
    h.at,h.reading=0,true
    return saved,true
}

@(private)
history_restore :: proc(s:^Session,r:^Run,saved:^History_Saved) {
    if saved.world==nil {return}
    data:=r.world
    r.world=saved.world
    h:=r.history
    h.at,h.fingerprint,h.reading=saved.at,saved.fingerprint,false
    s.view_cut=saved.view_cut
    saved.world=nil
    host.app_world_free(s.app,data)
}

// What the history of a run spans: the oldest tick it can go to and the
// newest it played, and their seconds.
history_span :: proc(h:^Run_History) -> (oldest,newest:u64,from,to:f64,ok:bool) {
    if h==nil || h.count==0 || h.frame_count==0 {return}
    a:=history_at(h,0)
    b:=history_frame_at(h,h.frame_count-1)
    return a.tick,b.tick,a.seconds,b.seconds,true
}
