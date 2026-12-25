package host

import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"

@(test)
headless_sound_metadata_is_cached_without_a_playable_handle :: proc(t:^testing.T) {
    root:=base.test_folder(t,"sound-metadata")
    if root=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{1,1}
    desc:=asset.Sound_Desc{id=id,channels=1,sample_rate=44100,frames=22050,
                           file=#load("../audio/testdata/sine_mono.ogg")}
    path:=fmt.tprintf("%s/tone.sound",root)
    if !testing.expect_value(t,asset.sound_save(path,&types,desc),asset.Error.None) {return}
    a:Assets
    if !testing.expect(t,assets_init(&a,{root=root,capacity=8})) {return}
    defer assets_destroy(&a)
    app:=App{assets=&a,allocator=context.allocator}
    defer app_content_destroy(&app)
    info:=content_sound_info(&app,id)
    if !testing.expect(t,info!=nil) {return}
    testing.expect_value(t,info^,asset.Sound_Info{1,44100,22050,0,.File})
    testing.expect(t,content_sound(&app,id)=={} && content_sound_pick(&app,id).count==0)
    testing.expect_value(t,content_sound_generation(&app,id),u32(0))
    testing.expect(t,content_sound_info(&app,id)==info && app.content.stats.loads==1)
    testing.expect(t,content_sound_info(&app,{})==nil && content_sound_info(&app,{2,2})==nil)
}
