package game

import "core:fmt"
import "core:math"
import "mirai:core"
import mixer "mirai:audio"
import "mirai:std/base"
import mm "mirai:std/math"
import acoustics "plugins:acoustics/runtime"
import media "plugins:fluid_media/runtime"
import phys "plugins:physics/runtime"

// The gallery of fluids (fluid_gallery/fluid_gallery.scene): tanks of media of
// fluid_media at their temperatures, with probes of known density that float or
// sink by them, and a label at each that tells the properties of its fluid as
// fluid_media computes them (plugins/fluid_media/fits/gallery_scene.py writes
// the scene). A table there slides and holds, and the liquids of the beakers on it
// slosh (phys.Fluid_Motion.Mechanical), each settling at the rate of its viscosity.

@(component,description="A station of the gallery of fluids: the Fluid whose properties its Gallery_Label tells, under the name it shows.")
Fluid_Station :: struct {
    fluid:core.Entity,
    name:[48]u8 `mirai:"text"`, // shown in place of the name of the medium's row; empty: that name
}

// What the label of a station says of its fluid: its name (that of the medium's row
// without one) and its temperature, then its properties, each in the unit a reader
// expects. A medium whose model of a property is unknown leaves it out. What it takes
// of the top band of the mixer is said on a line of its own, in dB a meter, from
// LOSS_SHOWN up: less, no room of the gallery makes heard. A gas says by how much the
// formants of a voice in it move (audio.Vocal_Tract): its speed of sound over the air's.
fluid_station_text :: proc(name:string,p:phys.Fluid_Properties) -> (title:[64]u8,detail:[96]u8) {
    shown:[48]u8
    copy(shown[:len(shown)-1],name)
    for &c in shown {
        if c=='_' {c=' '}
    }
    if shown[0]>='a' && shown[0]<='z' {shown[0]-='a'-'A'}
    // Outside the data of its medium the title says so: the detail is full with a gas's lines.
    fmt.bprintf(title[:len(title)-1],"%s, %.1f C%s",base.text_get(shown[:]),p.temperature-273.15,", outside its data" if .Out_Of_Range in p.flags else "")
    out:=detail[:len(detail)-1]
    at:=len(fmt.bprintf(out,"rho %s kg/m3  mu %s mPa s",figure(p.density,4),figure(p.viscosity*1e3,3)))
    if p.surface_tension>0 {at+=len(fmt.bprintf(out[at:],"  sigma %s mN/m",figure(p.surface_tension*1e3,3)))}
    if p.sound_speed>0 {at+=len(fmt.bprintf(out[at:],"  c %s m/s",figure(p.sound_speed,4)))}
    TOP :: mixer.BANDS-1
    lined:=false
    if loss:=f32(20/math.LN10)*p.sound_absorption[TOP];loss>=LOSS_SHOWN {
        at+=len(fmt.bprintf(out[at:],"\n%.0f kHz loses %s dB/m",mixer.BAND_MIDDLES[TOP]/1000,figure(loss,3)))
        lined=true
    }
    if .Gas in p.flags && p.sound_speed>0 {
        at+=len(fmt.bprintf(out[at:],"%svoice formants x%.2f","  " if lined else "\n",p.sound_speed/mixer.AIR_SPEED))
    }
    return
}

// dB a meter (of what a medium takes of the top band) a label says from: 0.1 dB over ten meters.
LOSS_SHOWN :: 0.01

// A value to about that many significant digits, never in an exponent: 13546, 998.2, 0.0152.
@(private="file")
figure :: proc(v:f32,digits:int) -> string {
    magnitude:=f32(1)
    for _ in 0..<digits {magnitude*=10}
    if v>=magnitude/10 {return fmt.tprintf("%.0f",v)}
    switch digits {
    case 3: return fmt.tprintf("%.3g",v)
    }
    return fmt.tprintf("%.4g",v)
}

// Each label tells the properties its fluid has now; written only when they change.
@(step="frame")
fluid_gallery_labels :: proc(
    stations:^core.Table(Fluid_Station,.Read),labels:^core.Table(Gallery_Label),substances:^core.Table(media.Fluid_Substance,.Read),
    properties:^core.Table(phys.Fluid_Properties,.Read),media_rows:core.Records(media.Fluid_Medium),
) {
    for row in 0..<core.count(stations) {
        e:=core.entity_at(stations,row)
        fluid:=core.at(stations,row).fluid
        at:=core.row_of(labels,e)
        if at<0 {continue}
        p,has:=core.get(properties,fluid)
        s,named:=core.get(substances,fluid)
        if !has || !named {continue}
        next:Gallery_Label
        station:=core.at(stations,row)
        name:=base.text_get(station.name[:])
        if name=="" {name=core.record_name(media_rows,s.medium)}
        next.title,next.detail=fluid_station_text(name,p)
        if core.at(labels,at)!=next {core.edit_at(labels,at)^=next}
    }
}

@(component,description="A room of the gallery of fluids whose Gallery_Label tells how long the acoustics plugin measures it rings for.")
Room_Station :: struct {
    room:core.Entity, // with an acoustics.Measured_Reverb
    name:[48]u8 `mirai:"text"`,
}

// What the label of a room says: its name, then how long it rings for at 400 Hz and 16 kHz, or that it is still
// being measured.
room_station_text :: proc(name:string,times:[acoustics.BANDS]f32) -> (title:[64]u8,detail:[96]u8) {
    copy(title[:len(title)-1],name)
    if !(times[0]>0) || !(times[acoustics.BANDS-1]>0) {
        copy(detail[:len(detail)-1],"measuring how long it rings...")
        return
    }
    fmt.bprintf(detail[:len(detail)-1],"rings %.2f s at 400 Hz, %.2f s at 16 kHz",times[0],times[acoustics.BANDS-1])
    return
}

// Each room label tells what its room measures now; written only when it changes.
@(step="frame")
room_labels :: proc(stations:^core.Table(Room_Station,.Read),labels:^core.Table(Gallery_Label),measured:^core.Table(acoustics.Measured_Reverb,.Read)) {
    for row in 0..<core.count(stations) {
        e:=core.entity_at(stations,row)
        at:=core.row_of(labels,e)
        station:=core.at(stations,row)
        if at<0 {continue}
        m,_:=core.get(measured,station.room)
        next:Gallery_Label
        next.title,next.detail=room_station_text(base.text_get(station.name[:]),m.times)
        if core.at(labels,at)!=next {core.edit_at(labels,at)^=next}
    }
}

@(component,description="A table of the gallery of fluids that slides along x and back, holding at each end, so the liquids of the vessels on it slosh and settle, each at its own rate.")
Gallery_Shaker :: struct {
    origin:[3]f32,                  // where it stands in its parent
    reach:f32 `mirai:"unit=m"`,      // how far along x it slides
    move:f32 `mirai:"min=0,unit=s"`, // how long a slide takes
    hold:f32 `mirai:"min=0,unit=s"`, // how long it holds at each end
}

// m along x from its origin that a shaker is at `t` s into its going: a slide out that a cosine eases,
// reach (1 - cos(pi t / move)) / 2, a hold, a slide back, a hold. By cos_det: the same place, so the same
// sloshing, on every machine.
gallery_shaker_at :: proc "contextless" (s:Gallery_Shaker,t:f64) -> f32 {
    move,hold:=f64(max(s.move,0)),f64(max(s.hold,0))
    cycle:=2*(move+hold)
    if !(cycle>0) || !(move>0) {return 0}
    at:=t-cycle*math.floor(t/cycle)
    share:=f64(0)
    switch {
    case at<move:        share=0.5*(1-mm.cos_det_f64(math.PI*at/move))
    case at<move+hold:   share=1
    case at<2*move+hold: share=0.5*(1+mm.cos_det_f64(math.PI*(at-move-hold)/move))
    }
    return f32(share)*s.reach
}

// Each shaker where its going puts it at the time of the tick, before the physics steps its vessels.
@(step="fixed",stage="apply")
gallery_shakers :: proc(shakers:^core.Table(Gallery_Shaker,.Read),transforms:^core.Table(core.Transform),time:core.Time) {
    if !time.playing {return}
    for row in 0..<core.count(shakers) {
        e:=core.entity_at(shakers,row)
        s:=core.at(shakers,row)
        place:=s.origin+{gallery_shaker_at(s,f64(time.tick)*f64(time.dt)),0,0}
        if current,has:=core.get(transforms,e);!has || current.position==place {continue}
        if out:=core.free(transforms,e);out!=nil {out.position=place}
    }
}

@(component,description="A cart of the gallery of fluids on ice, a dynamic body carrying a beaker of water: every so often it is sent the other way along x, and between, its liquid sloshing pulls it back and forth (the physics' fluid_carried, Dodge eq. 3.4b).")
Gallery_Cart :: struct {
    speed:f32 `mirai:"min=0,unit=m/s"`, // it is sent at, along +x and -x by turns
    every:f32 `mirai:"min=0,unit=s"`,   // between two sendings
}

// Each cart sent the other way at the turn of its period: at the first tick of Play along +x, then by turns.
@(step="fixed",stage="apply")
gallery_carts :: proc(carts:^core.Table(Gallery_Cart,.Read),requests:^phys.Body_Requests,time:core.Time) {
    if !time.playing || !(time.dt>0) {return}
    t:=f64(time.tick)*f64(time.dt)
    for row in 0..<core.count(carts) {
        c:=core.at(carts,row)
        if !(c.every>0) {continue}
        turn:=int(math.floor(t/f64(c.every)))
        before:=time.tick>0?int(math.floor((t-f64(time.dt))/f64(c.every))):-1
        if turn==before {continue}
        way:=f32(turn%2==0?1:-1)
        phys.set_velocity(requests,core.entity_at(carts,row),{way*c.speed,0,0})
    }
}

@(component,description="A vessel of the gallery of fluids poured into, on its Fluid_Vessel: it pours flow, and every so often more by a share of it for a while; each rise disturbs the stream, whose cavity takes in air (Zhu et al. 2000).")
Gallery_Pour :: struct {
    flow:f32 `mirai:"min=0,unit=m3/s"`, // poured between the pulses
    rise:f32 `mirai:"min=0"`,           // the share of flow a pulse adds
    every:f32 `mirai:"min=0,unit=s"`,   // from the start of a pulse to the next
    lasts:f32 `mirai:"min=0,unit=s"`,   // how long a pulse pours more
}

// m3/s a pour gives `t` s into its going: flow (1 + rise) for the first `lasts` s of each `every`, flow between.
gallery_pour_at :: proc "contextless" (p:Gallery_Pour,t:f64) -> f32 {
    flow:=max(p.flow,0)
    if !(p.every>0) || !(p.lasts>0) {return flow}
    at:=t-f64(p.every)*math.floor(t/f64(p.every))
    return at<f64(p.lasts)?flow*(1+max(p.rise,0)):flow
}

// Each vessel poured into pours what its going gives at the time of the tick, before the physics steps it;
// written only when it changes.
@(step="fixed",stage="apply")
gallery_pours :: proc(pours:^core.Table(Gallery_Pour,.Read),vessels:^core.Table(phys.Fluid_Vessel),time:core.Time) {
    if !time.playing {return}
    for row in 0..<core.count(pours) {
        e:=core.entity_at(pours,row)
        flow:=gallery_pour_at(core.at(pours,row),f64(time.tick)*f64(time.dt))
        if v,has:=core.get(vessels,e);!has || v.pour==flow {continue}
        if out:=core.edit(vessels,e);out!=nil {out.pour=flow}
    }
}

@(component,description="A tank of the gallery of fluids that rolls about its z, as sloshingTank2D's tank of OpenFOAM does: a sine of its amplitude and period while on; upright while off.")
Gallery_Roller :: struct {
    amplitude:f32 `mirai:"unit=rad"`, // of its roll
    period:f32 `mirai:"min=0,unit=s"`,
    on:bool,                          // the gallery panel switches it
}

// rad a roller is rolled `t` s into its going: amplitude sin(2 pi t / period), by sin_det; 0 off or without a period.
gallery_roll_at :: proc "contextless" (r:Gallery_Roller,t:f64) -> f32 {
    if !r.on || !(r.period>0) {return 0}
    at:=t-f64(r.period)*math.floor(t/f64(r.period))
    return r.amplitude*f32(mm.sin_det_f64(2*math.PI*at/f64(r.period)))
}

// Each roller turned about its z as its going puts it at the time of the tick, before the physics steps its tank;
// switched by the panel's tick before (stale).
@(step="fixed",stage="apply",stale="Gallery_Roller")
gallery_rollers :: proc(rollers:^core.Table(Gallery_Roller,.Read),transforms:^core.Table(core.Transform),time:core.Time) {
    if !time.playing {return}
    for row in 0..<core.count(rollers) {
        e:=core.entity_at(rollers,row)
        turn:=mm.quat_axis_angle({0,0,1},gallery_roll_at(core.at(rollers,row),f64(time.tick)*f64(time.dt)))
        if current,has:=core.get(transforms,e);!has || current.rotation==turn {continue}
        if out:=core.free(transforms,e);out!=nil {out.rotation=turn}
    }
}

@(component,description="A station of the gallery of fluids whose Gallery_Label tells how the liquids of its vessels slosh: the frequency each rings at and how long each takes to settle.")
Slosh_Station :: struct {
    fluids:[SLOSH_STATION_FLUIDS]core.Entity, // each with a Fluid_Vessel; NONE leaves a place empty
}

SLOSH_STATION_FLUIDS :: 3

// What the label of a sloshing station says: for each liquid, by the name of its medium, the frequency of its
// first mode as it rings (Hz) and the seconds it takes to settle by 1/e (never, undamped); of one that moves as a sheet of shallow
// water or as a volume of fluid, that and its cells.
slosh_station_text :: proc(names:[]string,hertz,settle:[]f32,motions:[]phys.Fluid_Motion,cells:[]u32) -> (title:[64]u8,detail:[96]u8) {
    copy(title[:len(title)-1],"Sloshing: Hz it rings at, s to settle by 1/e")
    out:=detail[:len(detail)-1]
    at:=0
    for name,i in names {
        apart:=i==0?"":i%2==0?"\n":"  "
        if motions[i]==.Shallow {
            at+=len(fmt.bprintf(out[at:],"%s%s as shallow water, %dx%d",apart,name,phys.SHALLOW_CELLS,phys.SHALLOW_CELLS))
        } else if motions[i]==.Vof {
            at+=len(fmt.bprintf(out[at:],"%s%s as a volume of fluid, %d across",apart,name,cells[i]))
        } else {
            // A liquid nothing damps (no viscosity) never settles.
            if settle[i]>0 {
                at+=len(fmt.bprintf(out[at:],"%s%s %.2f Hz %s s",apart,name,hertz[i],figure(settle[i],3)))
            } else {
                at+=len(fmt.bprintf(out[at:],"%s%s %.2f Hz, never settles",apart,name,hertz[i]))
            }
        }
    }
    return
}

// Each sloshing label tells what the physics finds of its liquids; written only when it changes.
@(step="frame")
slosh_labels :: proc(
    stations:^core.Table(Slosh_Station,.Read),labels:^core.Table(Gallery_Label),substances:^core.Table(media.Fluid_Substance,.Read),
    media_rows:core.Records(media.Fluid_Medium),physics:core.Ref(phys.Physics_State),
) {
    for row in 0..<core.count(stations) {
        e:=core.entity_at(stations,row)
        at:=core.row_of(labels,e)
        if at<0 {continue}
        names:[SLOSH_STATION_FLUIDS]string
        hertz,settle:[SLOSH_STATION_FLUIDS]f32
        motions:[SLOSH_STATION_FLUIDS]phys.Fluid_Motion
        cells:[SLOSH_STATION_FLUIDS]u32
        count:=0
        for fluid in core.at(stations,row).fluids {
            s,named:=core.get(substances,fluid)
            f,d,ok:=phys.fluid_slosh_mode(physics,fluid)
            motion,across,_:=phys.fluid_motion(physics,fluid)
            if !named || !ok && motion!=.Shallow && motion!=.Vof {continue}
            names[count],hertz[count],settle[count],motions[count],cells[count]=core.record_name(media_rows,s.medium),f,d,motion,across
            count+=1
        }
        if count==0 {continue}
        next:Gallery_Label
        next.title,next.detail=slosh_station_text(names[:count],hertz[:count],settle[:count],motions[:count],cells[:count])
        if core.at(labels,at)!=next {core.edit_at(labels,at)^=next}
    }
}
