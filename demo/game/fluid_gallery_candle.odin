package game

import "mirai:core"
import render "mirai:engine/render"
import media "plugins:fluid_media/runtime"

// The candle of the gallery's CO2 pit: a lift lowers it down into the gas and brings it back up, holding at each end,
// as a visitor lowers a candle into a cellar; its flame (media.Gas_Candle) dims in the layer where the CO2 meets the
// air and goes out in the gas, and is lit again in the air.

// A candle of a candela (what the old unit was), its flame a luminance of a candela over about a square centimetre
// (declared).
CANDLE_CANDELA :: f32(1)
CANDLE_FLAME_NITS :: f32(1e4)
CANDLE_FLAME_COLOR :: [3]f32{1,0.72,0.38}

@(component,description="What the gallery of fluids lowers and raises: it goes `reach` metres down from its origin and back up, holding at each end.")
Gallery_Lift :: struct {
    origin:[3]f32,                   // where it stands at the top
    reach:f32 `mirai:"unit=m"`,      // how far down it goes
    move:f32 `mirai:"min=0,unit=s"`, // how long a way takes
    hold:f32 `mirai:"min=0,unit=s"`, // how long it holds at each end
}

// Each lift where its going puts it at the time of the tick: a shaker's going, down.
@(step="fixed",stage="apply")
gallery_lifts :: proc(lifts:^core.Table(Gallery_Lift,.Read),transforms:^core.Table(core.Transform),time:core.Time) {
    if !time.playing {return}
    for row in 0..<core.count(lifts) {
        e:=core.entity_at(lifts,row)
        l:=core.at(lifts,row)
        place:=l.origin-{0,gallery_shaker_at({reach=l.reach,move=l.move,hold=l.hold},f64(time.tick)*f64(time.dt)),0}
        if current,has:=core.get(transforms,e);!has || current.position==place {continue}
        if out:=core.free(transforms,e);out!=nil {out.position=place}
    }
}

// Each candle's light and flame as bright as it burns.
@(step="fixed",stage="end")
gallery_candles :: proc(candles:^core.Table(media.Gas_Candle,.Read),lights:^core.Table(render.Point_Light),looks:^core.Table(render.Material_Values),time:core.Time) {
    if time.resimulating {return}
    for row in 0..<core.count(candles) {
        e:=core.entity_at(candles,row)
        flame:=core.at(candles,row).flame
        if light,has:=core.get(lights,e);has && light.intensity!=CANDLE_CANDELA*flame {
            if out:=core.edit(lights,e);out!=nil {out.intensity=CANDLE_CANDELA*flame}
        }
        glow:=CANDLE_FLAME_COLOR*(CANDLE_FLAME_NITS*flame)
        if look,has:=core.get(looks,e);has && look.emission!=glow {
            if out:=core.edit(looks,e);out!=nil {out.emission=glow}
        }
    }
}
