package acoustics

import "core:math"
import "mirai:core"
import mixer "mirai:audio"
import audio "mirai:engine/audio"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"

// How the rooms of the listeners are measured: rays traced from each listener every frame, the last window of
// them averaged into its echogram (rays.odin), whose decay (decay.odin) the room reverb of the mixer rings with
// (audio.Audio_Rooms). Fewer rays a frame cost less and follow a moving listener more slowly; a wider window is steadier.
// The walls those rays meet mirror the spatial sources the listener hears into image sources (images.odin), the
// early reflections of each (audio.Audio_Reflections).
@(storage,life="setting")
Acoustics_Settings :: struct {
    rays:i32 `mirai:"min=0,max=4096"`,         // traced each frame from each listener in a measured room; 0: none
    window:i32 `mirai:"min=64,max=1000000"`,   // the rays a measure averages
    detector:f32 `mirai:"min=0.05,max=10,unit=m"`, // radius of the sphere about the listener that hears them come back
    seconds:f32 `mirai:"min=0.1,max=2.048,unit=s"`,  // the longest a ray is followed
    order:i32 `mirai:"min=0,max=2"`,   // of the image sources of a source: the walls its early reflections meet at most; 0: none
    reflected:i32 `mirai:"min=0,max=32"`, // sources heard with their reflections at most, the nearest to their listener
    sources:i32 `mirai:"min=0,max=32"`, // whose image sources are found again each frame, a new one before the others
}

// For a low-end PC, measured on an i5-7400 in the gallery of fluids: 8 rays a frame cost 0.4 to 0.6 ms (p95 2 ms)
// in its room of concrete, the costliest to trace (a ray reflects about 200 times in its 2 s there), 0.11 ms in its
// soft room and nothing where no measured room holds a listener; the 512 of the window gather in about a second. A detector of
// 1 m: the spread of a bin of the echogram is 4.34 sqrt(V / (N pi r^2 c dt)) dB (Vorländer 2008, eq. 11.18), about
// 2 dB in a room of 150 m3 over 512 rays. Rays followed for 2 s read a room of up to some 5 s from its T20.
ACOUSTICS_SETTINGS_DEFAULT :: Acoustics_Settings{rays=8,window=512,detector=1,seconds=2,order=2,reflected=8,sources=2}

// A listener that moves farther than this in a frame starts its measure again: it is in another room.
@(private) MEASURE_JUMP :: f32(2)
// The energy at which a ray is no longer followed: 60 dB under its start.
@(private) RAY_FLOOR :: f32(1e-6)
@(private) MEASURE_SEED :: u64(0x61636f7573746963) // "acoustic"

@(component,description="Makes the room reverb ring, for the listeners in the Volume of this entity (without one, every listener), as long as rays measure their room rings at each band: in place of the room_size and damping of the Audio_Reverb they hear, whose wet and width stay.")
Measured_Reverb :: struct {
    times:[BANDS]f32 `mirai:"transient,readonly,unit=s"`, // the room rings for, at the middle of each band; 0: not measured
}

// The measure of each listener, by its slot; the source whose image sources are found again next, and the room
// to find them in: the reflections being written and the images of a source. Each world measures its own rooms.
@(storage,life="world_host")
Room_Measures :: struct {
    listeners:[audio.AUDIO_LISTENERS_MAX]Room_Measure,
    next_source:int,
    reflections:audio.Audio_Reflections,
    images:[IMAGES_TRIED]Image,
}

Room_Measure :: struct {
    echogram:Echogram,
    weight:f32,      // rays in the echogram, the old ones fading as the window passes
    next:int,        // the index of the next ray of the sequence
    position:[3]f32, // where it was measured last
    speed:f32,       // m/s of sound where it was measured last
    decay:Decay,
    measuring:bool,
    fresh:int,       // rays traced since its decay was read last
    read:bool,       // its decay was read since the measure began: an echogram that fits none is not read each frame
    band:int,        // of a read under way, the band read next: one a frame, so no frame reads all of them
    reflectors:Reflectors, // the walls its rays meet first and second
}

@(params)
Acoustic_Rooms :: struct {
    measured:^core.Table(Measured_Reverb),
    heard:^audio.Audio_Rooms,
    volumes:^core.Table(volume.Volume,.Read),
    parents:^core.Table(core.Parent,.Read),
    sections:^core.Table(scene.Scene_Reference,.Read),
    splines:^core.Table(volume.Spline,.Read),
    sources:^core.Table(audio.Audio_Source,.Read),
    states:^core.Table(audio.Audio_Source_State,.Read),
    reflections:^audio.Audio_Reflections,
}

// Before audio_sources: a source that starts is heard with the reflections found for it this frame.
@(step="late",stage="end",after="camera_view",before="audio_sources")
acoustics_measure :: proc(
    settings:core.Ref(Acoustics_Settings),measures:^Room_Measures,rooms:Acoustic_Rooms,
    world:core.World_Read,queries:core.Ref(core.World_Queries),surfaces:^core.Table(Acoustic_Surface,.Read),
    worlds:^core.Table(core.World_Transform,.Read),listeners:^core.Table(audio.Audio_Listener,.Read),view:core.Ref(core.View),
    medium:core.Ref(audio.Audio_Medium),atmosphere:core.Ref(audio.Audio_Atmosphere),
) {
    if measures==nil {return}
    if core.count(rooms.measured)==0 {
        if rooms.heard!=nil && rooms.heard^!={} {rooms.heard^={}}
        if rooms.reflections!=nil && rooms.reflections.count>0 {rooms.reflections.count=0}
        return
    }
    s:=settings.ptr^ if settings.ptr!=nil else ACOUSTICS_SETTINGS_DEFAULT
    positions,count:=audio.listener_positions(worlds,listeners,view)
    where_:=volume.Where{rooms.volumes,worlds,rooms.parents,rooms.sections,rooms.splines}
    // Which listeners a measured room wants.
    wanted:[audio.AUDIO_LISTENERS_MAX]bool
    for row in 0..<core.count(rooms.measured) {
        e:=core.entity_at(rooms.measured,row)
        for position,i in positions[:count] {wanted[i]||=room_holds(where_,e,position)}
    }
    query:=core.world_query_read(world,queries)
    air:=audio.atmosphere_air(atmosphere.ptr^ if atmosphere.ptr!=nil else audio.AUDIO_ATMOSPHERE_DEFAULT)
    air_absorption,air_speed,ok:=mixer.air_bands(air)
    if !ok {air_absorption,air_speed=mixer.AIR_ABSORPTION,mixer.AIR_SPEED}
    for position,i in positions[:count] {
        m:=&measures.listeners[i]
        if !wanted[i] || query.probe==nil || s.rays<=0 {
            m.measuring=false
            continue
        }
        if !m.measuring || length3(position-m.position)>MEASURE_JUMP {measure_reset(m)}
        m.measuring,m.position=true,position
        absorption,speed:=audio.medium_air(medium.ptr,i,air_absorption,air_speed)
        m.speed=speed
        n:=int(s.rays)
        window:=f32(max(s.window,s.rays))
        if m.weight+f32(n)>window {measure_fade(m,(window-f32(n))/m.weight)}
        reflectors_fade(&m.reflectors,PLANE_KEEP)
        trace(&m.echogram,query,{origin=position,receiver=position,detector=s.detector,medium=absorption,speed=speed,seconds=min(s.seconds,f32(ECHOGRAM_BINS)*ECHOGRAM_BIN),floor=RAY_FLOOR,seed=MEASURE_SEED,first=m.next,count=n},surface_on,surfaces,&m.reflectors)
        m.next+=n
        m.weight+=f32(n)
        // Its decay is read first at once, then again once a sixteenth of the window has come in since, a band a frame.
        m.fresh+=n
        switch {
        case !m.read:
            // The first read at once, all of it: a room entered rings as measured as soon as it can.
            m.decay=decay_of(&m.echogram)
            m.fresh,m.read,m.band=0,true,0
        case m.band>0 || f32(m.fresh)>=window/16:
            decay_band(&m.echogram,m.band,&m.decay)
            m.band+=1
            if m.band==BANDS {m.fresh,m.band=0,0}
        }
    }
    for i in count..<len(measures.listeners) {measures.listeners[i].measuring=false}
    if rooms.reflections!=nil {reflect(rooms,s,measures,positions[:count],query,worlds,surfaces)}
    // What each listener's room rings for, for the mixer.
    if rooms.heard!=nil {
        next:audio.Audio_Rooms
        for &m,i in measures.listeners {
            if !m.measuring {continue}
            times:[BANDS]f32
            for &t,b in times {t=decay_time(m.decay,b)}
            if times[0]>0 && times[1]>0 && times[2]>0 {
                next.listeners[i]=times
                next.nodes[i]=reflectors_nodes(&m.reflectors,m.position)
                // Its tail past the reflections its image sources give: the orders of them, each a mean free path.
                from:f32
                if m.echogram.free_paths>0 && m.speed>0 {from=f32(s.order)*f32(m.echogram.free_path/f64(m.echogram.free_paths))/m.speed}
                next.levels[i]=tail_level(&m.echogram,m.weight,s.detector,from,times,min(s.seconds,f32(ECHOGRAM_BINS)*ECHOGRAM_BIN))
            }
        }
        if rooms.heard^!=next {rooms.heard^=next}
    }
    for row in 0..<core.count(rooms.measured) {
        e:=core.entity_at(rooms.measured,row)
        times:[BANDS]f32
        heard:=0
        for position,i in positions[:count] {
            m:=&measures.listeners[i]
            if !m.measuring || !room_holds(where_,e,position) {continue}
            for b in 0..<BANDS {
                t:=decay_time(m.decay,b)
                if !(t>0) {continue}
                times[b]+=math.ln(t)
            }
            heard+=1
        }
        if heard==0 {continue}
        for &t in times {t=math.exp(t/f32(heard)) if t!=0 else 0}
        if core.at(rooms.measured,row).times!=times {core.edit_at(rooms.measured,row).times=times}
    }
}

// Whether the measured room of e holds a point: inside its Volume, or anywhere without one.
@(private)
room_holds :: proc(at:volume.Where,e:core.Entity,point:[3]f32) -> bool {
    if !core.has(at.volumes,e) {return true}
    v,pose,outline,ok:=volume.placed(at,e)
    return ok && volume.holds(v,pose,point,outline)
}

// What a body does to a sound: its Acoustic_Surface, else SURFACE_DEFAULT.
@(private)
surface_on :: proc(user:rawptr,body:core.Entity) -> Surface {
    surfaces:=(^core.Table(Acoustic_Surface,.Read))(user)
    if a,has:=core.get(surfaces,body);has {return acoustic_surface(a)}
    return surface_of_material(SURFACE_DEFAULT)
}

@(private)
measure_reset :: proc(m:^Room_Measure) {
    next:=m.next
    m^={next=next}
}

// The rays of a measure weigh share of what they did, as the window passes them.
@(private)
measure_fade :: proc(m:^Room_Measure,share:f32) {
    keep:=clamp(share,0,1)
    for &band in m.echogram.energy {
        for &e in band {e*=keep}
    }
    m.weight*=keep
}

@(private) length3 :: proc "contextless" (a:[3]f32) -> f32 {return math.sqrt(a.x*a.x+a.y*a.y+a.z*a.z)}

// The image sources of the spatial sources that play within reach of a listener measuring its room, the nearest
// of them hearing each, for the mixer: those of settings.sources of them found again each frame, new ones first
// and then in turn, the others kept as they were. A source of no such listener has none.
@(private)
reflect :: proc(rooms:Acoustic_Rooms,s:Acoustics_Settings,measures:^Room_Measures,positions:[][3]f32,query:core.World_Query,worlds:^core.Table(core.World_Transform,.Read),surfaces:^core.Table(Acoustic_Surface,.Read)) {
    out:=rooms.reflections
    next:=&measures.reflections
    next^={serial=out.serial}
    candidates:[audio.REFLECTING_SOURCES]Candidate
    kept:=0
    wanted:=min(int(max(s.reflected,0)),audio.REFLECTING_SOURCES)
    if s.order>0 && wanted>0 && rooms.sources!=nil {
        for row in 0..<core.count(rooms.sources) {
            source:=core.at(rooms.sources,row)
            if !source.spatial || !source.playing {continue}
            e:=core.entity_at(rooms.sources,row)
            world,placed:=core.get(worlds,e)
            if !placed {continue}
            // One the mixer gave no voice last frame is not heard; one that starts has no state yet.
            if state,has:=core.get(rooms.states,e);has && state.voice==0 {continue}
            nearest,distance:=-1,source.max_distance
            for position,i in positions {
                if !measures.listeners[i].measuring {continue}
                if d:=length3(world.position-position);d<distance {nearest,distance=i,d}
            }
            if nearest>=0 {kept=candidate_keep(candidates[:wanted],kept,{e,nearest,world.position,distance})}
        }
    }
    heard:[audio.REFLECTING_SOURCES]int // the listener of each
    at:[audio.REFLECTING_SOURCES][3]f32
    fresh:[audio.REFLECTING_SOURCES]bool
    for c in candidates[:kept] {
        k:=next.count
        if old:=audio.reflections_of(out,c.e);old!=nil {next.sources[k]=old^} else {next.sources[k]={source=c.e};fresh[k]=true}
        heard[k],at[k]=c.listener,c.at
        next.count+=1
    }
    budget:=int(max(s.sources,0))
    images:=&measures.images
    find :: proc(next:^audio.Audio_Reflections,k:int,measures:^Room_Measures,listener,source:[3]f32,listener_slot:int,order:int,query:core.World_Query,surfaces:^core.Table(Acoustic_Surface,.Read),images:^[IMAGES_TRIED]Image) {
        entry:=&next.sources[k]
        count:=images_find(query,&measures.listeners[listener_slot].reflectors,{listener=listener,source=source,source_entity=entry.source,order=order},surface_on,surfaces,images)
        if slots_assign(entry,images_strongest(images[:count])) {
            next.serial+=1
            if next.serial==0 {next.serial=1}
            entry.serial=next.serial
        }
    }
    for k in 0..<next.count {
        if budget>0 && fresh[k] {
            find(next,k,measures,positions[heard[k]],at[k],heard[k],int(s.order),query,surfaces,images)
            budget-=1
        }
    }
    for turn in 0..<next.count {
        if budget<=0 {break}
        k:=(measures.next_source+turn)%next.count
        if fresh[k] {continue}
        find(next,k,measures,positions[heard[k]],at[k],heard[k],int(s.order),query,surfaces,images)
        budget-=1
        measures.next_source=k+1
    }
    if out^!=next^ {out^=next^}
}

// Puts the images kept for a source in its slots: one it had keeps its index, a new one takes the first free; the
// slots between hold silence. Whether anything changed.
@(private)
slots_assign :: proc(entry:^audio.Reflecting_Source,kept:[]Image) -> bool {
    images:[mixer.REFLECTIONS_MAX]mixer.Reflection
    keys:[mixer.REFLECTIONS_MAX]u32
    placed:[mixer.REFLECTIONS_MAX]bool
    for image,i in kept {
        for k in 0..<int(entry.count) {
            if entry.keys[k]==image.key {
                images[k],keys[k],placed[i]=image.reflection,image.key,true
                break
            }
        }
    }
    free:=0
    for image,i in kept {
        if placed[i] {continue}
        for free<mixer.REFLECTIONS_MAX && keys[free]!=0 {free+=1}
        if free==mixer.REFLECTIONS_MAX {break}
        images[free],keys[free]=image.reflection,image.key
    }
    count:=0
    for key,k in keys {
        if key!=0 {count=k+1}
    }
    if u8(count)==entry.count && keys==entry.keys && images==entry.images {return false}
    entry.images,entry.keys,entry.count=images,keys,u8(count)
    return true
}

// A source within reach of a listener measuring its room.
@(private)
Candidate :: struct {e:core.Entity,listener:int,at:[3]f32,distance:f32}

// Keeps c among the kept nearest of candidates, nearest first, as many as it holds: the farthest leaves when it is
// full. The count kept.
@(private)
candidate_keep :: proc(candidates:[]Candidate,kept:int,c:Candidate) -> int {
    if len(candidates)==0 || kept==len(candidates) && c.distance>=candidates[kept-1].distance {return kept}
    at:=min(kept,len(candidates)-1)
    for at>0 && candidates[at-1].distance>c.distance {
        candidates[at]=candidates[at-1]
        at-=1
    }
    candidates[at]=c
    return min(kept+1,len(candidates))
}
