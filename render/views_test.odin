package mirai_render

import "core:testing"
import "mirai:render/abi"

@(test)
the_settled_editor_view_is_kept_only_while_its_inputs_stay_still :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    r.view_count,r.views[0].has_previous=1,true
    f:=Frame_Desc{on_demand=true,views={{rect={40,80,900,620}}},ui={{vertices={{material=1}}}}}
    for _ in 0..<32 {_=frame_work(r,f)}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.ui[0].vertices[0].position.x+=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    r.font_pending={width=16,height=16}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
    r.font_pending={}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.ui[0].vertices[0].material=UI_MATERIAL_THUMBNAIL
    testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    for material in ([]u32{UI_MATERIAL_PREVIEW_BIT,UI_MATERIAL_IMAGE_BIT,UI_MATERIAL_PROGRAM_BIT}) {
        f.ui[0].vertices[0].material=material
        testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
        testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
        f.ui[0].vertices[0].material=1
        testing.expect_value(t,frame_work(r,f),Frame_Work.Compose)
        testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    }
    r.settings.gi_enabled=true
    r.ddgi.valid,r.ddgi.budget=true,256
    r.gi_warm_spread=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    r.gi_warm_spread=0
    ddgi_feedback(r,{moving=1})
    for _ in 0..<20 {testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)}
    ddgi_feedback(r,{})
    ddgi_feedback(r,{})
    r.stats.exposure_settling=true
    for _ in 0..<20 {testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)}
    r.stats.exposure_settling=false
    for _ in 0..<32 {_=frame_work(r,f)}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    settled:=r.demand
    for change in ([]proc(r:^Renderer,f:^Frame_Desc){
        proc(r:^Renderer,f:^Frame_Desc) {f.views[0].camera.position.x+=1},
        proc(r:^Renderer,f:^Frame_Desc) {f.views[0].rect.z-=8},
        proc(r:^Renderer,f:^Frame_Desc) {f.on_demand=false},
        proc(r:^Renderer,f:^Frame_Desc) {f.offscreen=true},
        proc(r:^Renderer,f:^Frame_Desc) {f.ui_only=true},
        proc(r:^Renderer,f:^Frame_Desc) {r.scene.touched_count=1},
        proc(r:^Renderer,f:^Frame_Desc) {r.scene.lights_changed=true},
        proc(r:^Renderer,f:^Frame_Desc) {r.scene.materials_dirty=true},
        proc(r:^Renderer,f:^Frame_Desc) {r.scene.programmed_rows=1},
        proc(r:^Renderer,f:^Frame_Desc) {r.node_count=1},
        proc(r:^Renderer,f:^Frame_Desc) {r.views[0].has_previous=false},
    }) {
        r.demand=settled
        r.scene.touched_count,r.scene.lights_changed,r.scene.materials_dirty,r.scene.programmed_rows=0,false,false,0
        r.node_count=0
        changed:=f
        views:=[1]Frame_View{f.views[0]}
        changed.views=views[:]
        change(r,&changed)
        testing.expect_value(t,frame_work(r,changed),Frame_Work.Draw)
        testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    }
}

@(test)
a_document_skips_an_unchanged_screen_but_not_the_transition_to_it :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    f:=Frame_Desc{on_demand=true,ui_only=true,ui={{vertices={{material=UI_MATERIAL_THUMBNAIL}}}}}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.ui[0].vertices[0].position.x+=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.on_demand=false
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    f.on_demand=true
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    f.ui_only=false
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    f.ui_only=true
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    for _ in 0..<2 {
        f.ui[0].vertices[0].material=UI_MATERIAL_IMAGE_BIT
        testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    }
}

@(test)
world_indicators_follow_their_shapes_even_when_the_screen_renumbers_them :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    r.view_count,r.views[0].has_previous=1,true
    f:=Frame_Desc{on_demand=true,views={{rect={40,80,900,620}}}}
    f.panels={{vertices={{material=UI_MATERIAL_SHAPE_BIT}},shapes={{},{}}}}
    for _ in 0..<32 {_=frame_work(r,f)}
    panel:=&f.panels[0]
    panel.vertices[0].material=UI_MATERIAL_SHAPE_BIT|1
    panel.shapes[0].fill.x=1 // a screen shape now occupies the former index
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    panel.shapes[1].stroke.x=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    for _ in 0..<32 {_=frame_work(r,f)}
    panel.origin.x+=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    for material in ([]u32{UI_MATERIAL_SHAPE_BIT|2,UI_MATERIAL_IMAGE_BIT,UI_MATERIAL_PROGRAM_BIT}) {
        panel.vertices[0].material=material
        for _ in 0..<20 {testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)}
    }
    panel.vertices[0].material=1
    for _ in 0..<32 {_=frame_work(r,f)}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    r.font_pending={width=16,height=16}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
}

// A reset of the history leaves none in any view: the main one, those of a
// frame with several and those drawn into a texture.
@(test)
a_reset_of_the_history_reaches_every_view :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	for view in views_all(r) {
		v := &view.targets
		v.taa_valid = true
		v.hiz_valid, view.has_previous = true, true
	}
	renderer_reset_history(r, reset_camera = true)
	for view, i in views_all(r) {
		v := view.targets
		kept := v.taa_valid || v.hiz_valid || view.has_previous
		testing.expectf(t, !kept, "view %d keeps a history after the reset", i)
	}
}

// The targets of a view drawn into a texture go with its texture, and when
// no frame drew it for a while unless this one does.
@(test)
a_texture_view_no_frame_draws_gives_up_its_targets :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	resize(&r.textures.textures, 4)
	defer delete(r.textures.textures)
	for &texture in r.textures.textures[:3] {texture = 1}
	r.textures.count = 4
	r.frame = 10 * TEXTURE_VIEW_IDLE_FRAMES
	Case :: struct {
		name:       string,
		last_frame: u64,
		kept:       bool,
	}
	cases := [4]Case {
		{"drawn in the frame before", r.frame - 1, true},
		{"idle, and drawn by this frame", 0, true},
		{"idle", 0, false},
		{"without its texture", r.frame - 1, false},
	}
	for c, i in cases {
		r.texture_views[i].texture, r.texture_views[i].last_frame = Texture_Handle(i + 1), c.last_frame
	}
	texture_views_evict(r, {{texture = 2}, {texture = 3, disabled = true}})
	for c, i in cases {testing.expectf(t, (r.texture_views[i].texture != 0) == c.kept, "a view %s", c.name)}
}

// What the targets of the views drawn into textures hold comes out of the
// pool of the textures, which then loads a texture without its largest
// levels; a pool they fill is a full one, not one without a limit.
@(test)
the_targets_of_texture_views_take_room_from_the_texture_pool :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	_, limited := texture_pool_room(r)
	testing.expect(t, !limited, "a pool of 0 megabytes is no limit")
	r.settings.texture_pool_megabytes = 1
	texels := make([]u8, 256 * 256 * 4)
	defer delete(texels)
	data := Texture_Data{format = .RGBA8_Unorm, width = 256, height = 256}
	defer delete(data.levels)
	for side := 256; side >= 1; side /= 2 {append(&data.levels, texels[:side * side * 4])}
	whole, _ := texture_pool_first(r, data)
	r.texture_view_bytes = 900 << 10
	room, _ := texture_pool_room(r)
	reduced, _ := texture_pool_first(r, data)
	testing.expect(t, whole == 0 && reduced > 0 && room == (1 << 20) - (900 << 10), "a texture leaves levels out for the targets of the views")
	r.texture_view_bytes = 64 << 20
	room, limited = texture_pool_room(r)
	testing.expect(t, limited && room == 0, "targets past the pool leave it full")
}

@(test)
screen_reuses_only_the_same_ordered_revisions_of_static_layers :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    f:=Frame_Desc{on_demand=true,ui_only=true,ui={
        {revision=1,vertices={{material=1}}},{revision=2,vertices={{material=0}}},
    }}
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    // A sentinel in the cached content hash detects even a redundant byte scan.
    hash:=r.demand.ui
    r.demand.ui=~hash
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    testing.expect_value(t,r.demand.ui,~hash)
    r.demand.ui=hash
    r.font_pending.width=16
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    r.font_pending={}
    f.ui[1].revision=3
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.ui[0].revision=4
    f.ui[0].vertices[0].position.x+=1
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    testing.expect_value(t,frame_work(r,f),Frame_Work.Idle)
    f.ui[0],f.ui[1]=f.ui[1],f.ui[0]
    testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)
    f.ui[0].revision=5
    f.ui[0].vertices[0].material=UI_MATERIAL_PROGRAM_BIT
    for _ in 0..<2 {testing.expect_value(t,frame_work(r,f),Frame_Work.Draw)}
}

@(test)
an_offscreen_widget_keeps_the_main_camera_for_deformation :: proc(t:^testing.T) {
    r:=new(Renderer)
    defer free(r)
    cameras:[VIEW_CAPACITY+TEXTURE_VIEW_CAPACITY+2]Camera
    eyes:[len(cameras)]Vec3
    for c in ([]struct{offscreen,only:bool,count:int}{{true,false,2},{true,true,1},{false,true,2}}) {
        f:=Frame_Desc{offscreen=c.offscreen,views_only=c.only,views={{texture=1}}}
        testing.expect_value(t,len(frame_cameras(r,f,&cameras,nil)),c.count)
        testing.expect_value(t,len(frame_eyes(f,&eyes)),c.count)
    }
}
