package mirai_render

import "core:math/linalg"
import "core:mem"
import "core:math"
import "core:testing"
import "mirai:rhi"

@(test)
ground_grid_is_visible_on_the_background_and_occluded_by_geometry :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.taa=false
    f:Fixture
    if !fixture_init(t,&f,160,120,settings) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    vertices:=[4]Mesh_Vertex{
        {position={-1,1,-1},normal={0,1,0}},
        {position={-1,1,1},normal={0,1,0}},
        {position={1,1,1},normal={0,1,0}},
        {position={1,1,-1},normal={0,1,0}},
    }
    indices:=[6]u32{0,1,2,0,2,3}
    mesh,created:=mesh_add(r,vertices[:],indices[:]);testing.expect(t,created,r.error);if !created {return}
    camera:=Camera{position={3,5,5},forward={-3,-4.5,-5},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    // A normalized prefab can extend below its origin. The background grid
    // must stay off its surfaces on either side of the reference plane.
    elevations:=[2]f32{0,-2}
    for elevation in elevations {
        transform:=Mat4(1);transform[1,3]=elevation
        scene_given(r,[]Instance_Desc{{object_id=1,mesh=mesh,transform=transform}},nil,{}, {background={0.025,0.029,0.035},use_background=true})
        testing.expect(t,renderer_frame(r, {camera = camera}),r.error)
        plain,width,height,captured:=golden_capture(r);testing.expect(t,captured,r.error);if !captured {return};defer delete(plain)
        instances_dirty,instance_storage:=r.scene.instances_dirty,raw_data(r.scene.instances)
        environment:=r.scene.environment;environment.ground_grid=true
        scene_set_environment(r,{},environment)
        testing.expect(t,r.scene.instances_dirty==instances_dirty && raw_data(r.scene.instances)==instance_storage,"The display grid leaves geometry untouched")
        testing.expect(t,renderer_frame(r, {camera = camera}),r.error)
        grid,_,_,read:=golden_capture(r);testing.expect(t,read,r.error);if !read {return};defer delete(grid)
        changed,opaque,covered_changes:=0,0,0
        for y in 0..<int(height) {for x in 0..<int(width) {
            offset:=(y*int(width)+x)*4
            different:=plain[offset]!=grid[offset] || plain[offset+1]!=grid[offset+1] || plain[offset+2]!=grid[offset+2]
            if different {changed+=1}
            if plain[offset]==0 && plain[offset+1]==0 && plain[offset+2]==0 {opaque+=1;if different {covered_changes+=1}}
        }}
        testing.expectf(t,changed>500,"Grid/axes/quadrants are visible on the background (%d pixels)",changed)
        testing.expectf(t,opaque>100 && covered_changes==0,"The grid stays off opaque geometry at Y=%g (%d covered pixels changed)",elevation+1,covered_changes)
        testing.expect_value(t,len(r.scene.instances),1)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

@(private="file")
grid_read_hdr :: proc(t:^testing.T,r:^Renderer,target:rhi.Texture)->[]f16 {
    rhi.device_wait_idle(r.device)
    pixels:=make([]f16,int(r.targets.width*r.targets.height)*4)
    testing.expect(t,golden_read_texture(r.device,target,mem.slice_data_cast([]u8,pixels)))
    return pixels
}

// The background of the sky is what the view and a mirror see, while the sky
// keeps lighting a diffuse surface as without it: a color, an image times its
// color, a studio's that shows only behind, and the editor's, which shows only
// behind and leaves the environment alone. Without one the view is as before.
@(test)
the_background_is_what_the_view_and_a_mirror_see_while_the_sky_lights :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.taa=false
    f:Fixture
    if !fixture_init(t,&f,96,64,settings) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    quad::proc(r:^Renderer,x0,x1:f32,material:Material_Handle) -> (Mesh_Handle,bool) {
        vertices:=[4]Mesh_Vertex{{position={x0,-0.8,0},normal={0,0,1},color={1,1,1},material=material},{position={x1,-0.8,0},normal={0,0,1},color={1,1,1},material=material},{position={x1,0.8,0},normal={0,0,1},color={1,1,1},material=material},{position={x0,0.8,0},normal={0,0,1},color={1,1,1},material=material}}
        indices:=[6]u32{0,1,2,0,2,3}
        return mesh_add(r,vertices[:],indices[:])
    }
    diffuse,mirror:=DEFAULT_MATERIAL,DEFAULT_MATERIAL
    diffuse.base_color,diffuse.roughness=0.8,1
    mirror.base_color,mirror.metallic,mirror.roughness=1,1,0
    materials_set(r,{diffuse,mirror})
    left,made:=quad(r,-2,-0.4,1);testing.expect(t,made,r.error);if !made {return}
    right,added:=quad(r,0.4,2,2);testing.expect(t,added,r.error);if !added {return}
    red:[8*4*4]u8
    for i in 0..<8*4 {red[i*4],red[i*4+3]=255,255}
    image,loaded:=texture_add(r,{pixels=red[:],width=8,height=4,srgb=true,name="red background"});testing.expect(t,loaded,r.error);if !loaded {return}
    scene_given(r,{{object_id=1,mesh=left,transform=Mat4(1),material=1,tint={1,1,1}},{object_id=2,mesh=right,transform=Mat4(1),material=2,tint={1,1,1}}},nil,{},{})
    camera:=Camera{position={0,0,5},forward={0,0,-1},up={0,1,0},fov_y=50,near=0.05,far=100,exposure=UNIT_EXPOSURE}
    at::proc(pixels:[]f16,width,x,y:int) -> Vec3 {i:=(y*width+x)*4;return {f32(pixels[i]),f32(pixels[i+1]),f32(pixels[i+2])}}
    sky:=Vec3{0.5,0.5,0.5}
    blue:=Vec3{0.05,0.05,0.5}
    Case::struct {name:string,environment:Environment,editor:bool,shown,mirrored:Vec3}
    cases:=[]Case{
        {name="no background",environment={sky=sky}},
        {name="a color",environment={sky=sky,background=blue,use_background=true},shown={0,0,1},mirrored={0,0,1}},
        {name="an image",environment={sky=sky,background={0.5,0.5,0.5},background_texture=image,use_background=true},shown={1,0,0},mirrored={1,0,0}},
        {name="a studio's",environment={sky=sky,background=blue,use_background=true,background_behind=true},shown={0,0,1}},
        {name="the editor's",environment={sky=sky},editor=true,shown={0,0,1}},
        {name="none again",environment={sky=sky}},
    }
    width:=int(r.targets.width)
    first:[3]Vec3 // sky, diffuse and mirror without a background
    for c,index in cases {
        scene_set_environment(r,{},c.environment)
        renderer_set_backdrop(r,blue,c.editor)
        for _ in 0..<2 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
        pixels:=grid_read_hdr(t,r,r.targets.image);defer delete(pixels)
        seen:=[3]Vec3{at(pixels,width,48,3),at(pixels,width,31,32),at(pixels,width,64,32)}
        if index==0 {first=seen}
        testing.expectf(t,seen[1]==first[1],"%s: the sky lights the diffuse surface as without a background: %v, %v",c.name,seen[1],first[1])
        for which in 0..<2 {
            pixel,hue:=seen[which*2],which==0?c.shown:c.mirrored
            if hue=={} {
                testing.expectf(t,pixel==first[which*2],"%s: %s the sky as without a background: %v, %v",c.name,which==0?"the view shows":"the mirror shows",pixel,first[which*2])
                continue
            }
            other:=Vec3{1,1,1}-hue
            testing.expectf(t,linalg.dot(pixel,hue)>2*linalg.dot(pixel,other) && linalg.dot(pixel,hue)>0.05,"%s: %s the background: %v",c.name,which==0?"the view shows":"the mirror shows",pixel)
        }
        if c.editor {testing.expect(t,r.scene.environment==c.environment,"the editor's background leaves the environment alone")}
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}

// A Sky program (testdata/bands.slang) draws the sky the camera sees and the
// light of a surface, as an image of the sky would: its image is drawn again
// when its parameters or the sun change, turns with the sky without being
// drawn again, and blends with the one a change comes from. The sun it sees
// is the one of the scene, in the space of the sky: a spot it draws there
// stays at the sun however the sky turns.
@(test)
a_sky_program_draws_the_sky_seen_and_the_light_of_a_surface :: proc(t:^testing.T) {
    settings:=DEFAULT_SETTINGS;settings.taa=false
    f:Fixture
    if !fixture_init(t,&f,96,64,settings,programs=true) {return}
    defer fixture_destroy(&f)
    r,device:=f.renderer,f.device
    program:=program_find(r,"Bands",.Sky)
    if !testing.expect(t,program!=nil,"the generation of testdata has the Sky program Bands") {return}
    bands:=Sky_Program{program=program.id,params=program_defaults(program)}
    floor:=DEFAULT_MATERIAL
    floor.base_color,floor.roughness=0.8,1
    materials_set(r,{floor})
    corners:=[4]Vec3{{-50,-1,-50},{-50,-1,50},{50,-1,50},{50,-1,-50}}
    vertices:[4]Mesh_Vertex
    for corner,i in corners {vertices[i]={position=corner,normal={0,1,0},color={1,1,1},material=1}}
    quad,made:=mesh_add(r,vertices[:],[]u32{0,1,2,0,2,3});testing.expect(t,made,r.error);if !made {return}
    camera:=Camera{position={0,0,5},forward={0,0,-1},up={0,1,0},fov_y=50,near=0.05,far=200,exposure=UNIT_EXPOSURE}
    width,height:=int(r.targets.width),int(r.targets.height)
    at::proc(pixels:[]f16,width,x,y:int) -> Vec3 {i:=(y*width+x)*4;return {f32(pixels[i]),f32(pixels[i+1]),f32(pixels[i+2])}}
    dominant::proc(pixel,hue:Vec3) -> bool {return linalg.dot(pixel,hue)>4*linalg.dot(pixel,Vec3{1,1,1}-hue) && linalg.dot(pixel,hue)>0.01}
    red,green,blue:=Vec3{1,0,0},Vec3{0,1,0},Vec3{0,0,1}
    shown::proc(t:^testing.T,r:^Renderer,camera:Camera) -> []f16 {
        for _ in 0..<2 {testing.expect(t,renderer_frame(r,{camera=camera}),r.error)}
        return grid_read_hdr(t,r,r.targets.image)
    }

    // The camera sees the image of the program: red above the horizon, blue below.
    scene_given(r,nil,nil,{},{sky={1,1,1},sky_program=bands})
    pixels:=shown(t,r,camera)
    top,bottom:=at(pixels,width,width/2,2),at(pixels,width,width/2,height-3)
    delete(pixels)
    testing.expectf(t,dominant(top,red) && dominant(bottom,blue),"the camera sees the bands: %v above, %v below",top,bottom)
    drawn:=r.sky_bakes.bakes[0].key
    testing.expect(t,r.sky_bakes.bakes[0].held && drawn.sky==bands,"the image of the program is drawn")

    // A floor under the eye takes the light of the red half above it.
    scene_given(r,{{object_id=1,mesh=quad,transform=Mat4(1),material=1,tint={1,1,1}}},nil,{},{sky={1,1,1},sky_program=bands})
    pixels=shown(t,r,camera)
    lit:=at(pixels,width,width/2,height-3)
    delete(pixels)
    testing.expectf(t,dominant(lit,red),"the floor is lit by the sky above it: %v",lit)

    // Upside down the sky shows blue above, and its image is not drawn again.
    flipped:=quaternion128(quaternion(w=0,x=0,y=0,z=1))
    scene_given(r,nil,nil,{},{sky={1,1,1},sky_program=bands,sky_orientation=flipped})
    pixels=shown(t,r,camera)
    top,bottom=at(pixels,width,width/2,2),at(pixels,width,width/2,height-3)
    delete(pixels)
    testing.expectf(t,dominant(top,blue) && dominant(bottom,red),"the image turns with the sky: %v above, %v below",top,bottom)
    testing.expect(t,r.sky_bakes.bakes[0].key==drawn,"turning the sky draws nothing again")
    testing.expect(t,r.sky_bakes.staging==0,"the texels of a bake go once a frame draws none")

    // Other parameters draw it again; a change from the first sky shows both.
    greener:=bands
    testing.expect(t,program_parameter_set(&greener.params,program_parameter(program,"above"),{0,1,0,0}))
    scene_given(r,nil,nil,{},{sky={1,1,1},sky_program=greener})
    pixels=shown(t,r,camera)
    top=at(pixels,width,width/2,2)
    delete(pixels)
    testing.expectf(t,dominant(top,green),"other parameters draw the sky again: %v",top)
    scene_given(r,nil,nil,{},{sky={1,1,1},sky_program=greener,sky_from={1,1,1},sky_from_program=bands,sky_from_weight=0.5})
    pixels=shown(t,r,camera)
    top=at(pixels,width,width/2,2)
    delete(pixels)
    testing.expectf(t,top.x>0.4*top.y && top.y>0.4*top.x && top.z<0.25*top.x,"half of each sky while it changes: %v",top)

    // The spot the program draws at the sun stays at the sun as the sky turns, and follows it.
    brightest::proc(pixels:[]f16,width,height:int) -> (x,y:int) {
        most:=f32(-1)
        for py in 0..<height/2 {for px in 0..<width {
            if v:=f32(pixels[(py*width+px)*4+1]);v>most {most,x,y=v,px,py}
        }}
        return
    }
    glowing:=bands
    testing.expect(t,program_parameter_set(&glowing.params,program_parameter(program,"sun_glow"),{50,0,0,0}))
    Sun_Case::struct {name:string,toward:Vec3,turn:quaternion128,x,y:int}
    turned:=quaternion128(quaternion(w=math.SQRT_TWO/2,x=0,y=math.SQRT_TWO/2,z=0))
    for c in ([]Sun_Case{{"ahead",{0,0.2,-1},1,48,18},{"ahead, the sky turned",{0,0.2,-1},turned,48,18},{"to the right",{0.2,0.2,-1},turned,62,18}}) {
        sun:=Sun_Desc{direction=linalg.normalize(c.toward),color={1,1,1},illuminance=1,enabled=true}
        scene_given(r,nil,nil,sun,{sky={1,1,1},sky_program=glowing,sky_orientation=c.turn})
        pixels=shown(t,r,camera)
        x,y:=brightest(pixels,width,height)
        delete(pixels)
        testing.expectf(t,abs(x-c.x)<=2 && abs(y-c.y)<=2,"%s: the spot is at the sun, near (%d, %d): (%d, %d)",c.name,c.x,c.y,x,y)
    }
    testing.expectf(t,rhi.device_validation_errors(device)==0,"validation: %s",rhi.device_validation_message(device))
}
