package multiplayer

import "mirai:core"
import "mirai:engine/audio"
import "mirai:std/base"

@(net_message)
Cue_Net :: struct {
    sound:base.Asset_Id,
    position:[3]f32 `mirai:"precision=0.01"`,
    placed:bool,
    bus:audio.Audio_Bus,
    volume,pitch:u8, // in 1/CUE_UNIT
    skip_owner:bool,
}

// 0, 1 and 2 are exact, and 2 still fits a byte.
CUE_UNIT :: 127

// A server one-shot for everyone who sees about, including a listen host.
// Leave the owner's predicted sound to that end with skip_owner.
play_sound :: proc(outbox:^Net_Outbox,sound:base.Asset_Id,at:Maybe([3]f32)=nil,
                   bus:=audio.BUS_EFFECTS,volume:f32=1,pitch:f32=1,
                   about:=core.NONE,skip_owner:=false) -> bool {
    if outbox==nil || sound=={} || int(bus)>=audio.AUDIO_BUS_CAPACITY {return false}
    if !(volume>=0 && volume<=2 && pitch>=0 && pitch<=2) {return false}
    position,placed:=at.?
    for x in position {if !(abs(x)<=max(f32)) {return false}}
    cue:=Cue_Net{sound=sound,position=position,placed=placed,bus=bus,skip_owner=skip_owner,
                 volume=u8(volume*CUE_UNIT+0.5),pitch=u8(pitch*CUE_UNIT+0.5)}
    return send(outbox,cue,about)
}

@(step="fixed",stage="react")
net_sound_cues :: proc(world:core.World_Ref,inbox:core.Inbox(Cue_Net),
                       sounds:^audio.Sound_Requests,time:core.Time) {
    if time.resimulating {return}
    for item in inbox.items {
        cue:=item.value
        if cue.skip_owner && item.about!=core.NONE && locally_owned(world,item.about) {continue}
        at:Maybe([3]f32)
        if cue.placed {at=cue.position}
        audio.play(sounds,cue.sound,at,cue.bus,f32(cue.volume)/CUE_UNIT,f32(cue.pitch)/CUE_UNIT,item.about)
    }
}
