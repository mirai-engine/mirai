package audio

import "core:fmt"
import "core:testing"
import "mirai:asset"
import mixer "mirai:audio"
import "mirai:host"
import "mirai:std/base"

@(test)
sound_duration_uses_the_same_clip_and_set_lengths_with_or_without_a_mixer :: proc(t:^testing.T) {
    root:=base.test_folder(t,"sound-duration")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    tone,short:=base.Asset_Id{1,1},base.Asset_Id{2,2}
    random,layered:=base.Asset_Id{3,3},base.Asset_Id{4,4}
    missing,invalid:=base.Asset_Id{5,5},base.Asset_Id{6,6}
    desc:=asset.Sound_Desc{id=tone,channels=1,sample_rate=44100,frames=22050,
                           file=#load("../../audio/testdata/sine_mono.ogg")}
    path:=fmt.tprintf("%s/tone.sound",root)
    if !testing.expect_value(t,asset.sound_save(path,&types,desc),asset.Error.None) {return}
    samples:=make([]i16,12000,context.temp_allocator)
    data,error:=mixer.lossless_encode(samples,1,48000,context.temp_allocator)
    if !testing.expect_value(t,error,mixer.Error.None) {return}
    desc={id=short,channels=1,sample_rate=48000,frames=len(samples),lossless=data}
    path=fmt.tprintf("%s/short.sound",root)
    if !testing.expect_value(t,asset.sound_save(path,&types,desc),asset.Error.None) {return}

    set:=asset.SOUND_SET_DEFAULTS
    set.sounds[0]={sound=short,delay=0.75}
    set.sounds[2]={sound=tone}
    set.sounds[3]={sound=missing,delay=5}
    for id,i in ([3]base.Asset_Id{random,layered,invalid}) {
        if id==layered {set.mode=.Layered}
        if id==invalid {set.sounds={};set.sounds[0].sound=id}
        path=fmt.tprintf("%s/set%d.sound_set",root,i)
        saved:=asset.sound_set_save(path,&types,{id=id,info=set})
        if !testing.expect_value(t,saved,asset.Error.None) {return}
    }
    a:host.Assets
    if !testing.expect(t,host.assets_init(&a,{root=root,capacity=8})) {return}
    defer host.assets_destroy(&a)
    for client in ([2]bool{false,true}) {
        app:=host.App{assets=&a,allocator=context.allocator}
        defer host.app_content_destroy(&app)
        if client {
            app.mixer,error=mixer.mixer_create({sound_capacity=1})
            if !testing.expect_value(t,error,mixer.Error.None) {return}
        }
        defer if client {mixer.mixer_destroy(app.mixer)}
        content:=host.app_content(&app)
        generation:=host.content_sound_generation(&app,layered)
        rng:=content.rng
        for c in ([]struct{id:base.Asset_Id,seconds:f32,ok:bool}{
            {tone,0.5,true},{short,0.25,true},{random,0.5,true},{layered,1,true},
            {{},0,false},{missing,0,false},{invalid,0,false},
        }) {
            seconds,ok:=sound_duration(&app,c.id)
            testing.expect_value(t,ok,c.ok)
            testing.expect_value(t,seconds,c.seconds)
        }
        testing.expect(t,content.rng==rng)
        testing.expect(t,(host.content_sound_generation(&app,layered)!=generation)==client)
        testing.expect(t,(host.content_sound(&app,tone)!={})==client)
        testing.expect(t,host.content_sound(&app,short)=={})
    }
    _,ok:=sound_duration(nil,tone)
    testing.expect(t,!ok)
}
