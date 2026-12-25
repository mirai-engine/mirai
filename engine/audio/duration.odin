package audio

import "mirai:host"
import "mirai:std/base"

// Length at the recorded rate, before playback pitch and looping. A set lasts through
// its longest available variant or delayed layer, without drawing a random pick.
sound_duration :: proc(app:^host.App,id:base.Asset_Id) -> (seconds:f32,ok:bool) {
    if app==nil || app.assets==nil || id=={} {return}
    set:=host.content_sound_set_info(app,id)
    if set==nil {return clip_duration(app,id)}
    for variation in set.sounds {
        if variation.sound=={} {continue}
        length,found:=clip_duration(app,variation.sound)
        if !found {continue}
        if set.mode==.Layered {length+=variation.delay}
        seconds=max(seconds,length)
        ok=true
    }
    return
}

@(private="file")
clip_duration :: proc(app:^host.App,id:base.Asset_Id) -> (seconds:f32,ok:bool) {
    info:=host.content_sound_info(app,id)
    if info==nil {return 0,false}
    return f32(info.frames)/f32(info.sample_rate),true
}
