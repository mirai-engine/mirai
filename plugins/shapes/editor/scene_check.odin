package shapes_editor

import "core:fmt"
import "core:strings"
import "mirai:asset"
import "mirai:cook/author"
import "mirai:project"
import "mirai:std/serial"
import shapes "plugins:shapes/runtime"

@(storage)
Shapes_Check :: struct {provider:author.Scene_Check_Provider}
SHAPES_CHECK_DEFAULT :: Shapes_Check{provider={check=check_shapes}}

check_shapes :: proc(scene:^asset.Scene,settings:[]project.Setting,path:string,out:^strings.Builder) -> (count:int) {
    if _,ok:=asset.scene_component(scene,"Shape");!ok {return}
    g:shapes.Shape_Geometry
    shapes.shape_geometry_init(&g)
    defer shapes.shape_geometry_destroy(&g)
    for id,i in asset.scene_ids(scene) {
        s,has:=asset.scene_get(scene,id,"Shape",shapes.Shape)
        if !has || s.point_count==0 {continue}
        if error:=shapes.shape_geometry_build(&s,nil,false,&g);error!=.None {
            fmt.sbprintfln(out,"%s: %s: shapes.%s: %s",path,serial.text_field(asset.scene_names(scene)[i][:]),
                strings.to_lower(fmt.tprintf("%v",error),context.temp_allocator),shapes.shape_error_text(error))
            count+=1
        }
    }
    return
}
