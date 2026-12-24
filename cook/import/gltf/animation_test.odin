package gltf

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import anim "mirai:std/anim"
import "mirai:std/base"
import importer "mirai:cook/import"

@(test)
gltf_animation_import_preserves_tangents_and_unambiguous_targets :: proc(t:^testing.T) {
    model,ok:=import_ok(t,FIXTURES+"animation.gltf")
    if !ok {return}
    defer importer.model_destroy(&model)
    testing.expect_value(t,len(model.meshes),0)
    testing.expect_value(t,len(model.animations),2)
    testing.expect(t,model.nodes[0].name==model.nodes[1].name && model.nodes[0].target!=model.nodes[1].target)
    testing.expect_value(t,model.nodes[0].target,base.name_hash("Bone"))
    testing.expect(t,model.animations[0].name=="move" && model.animations[1].name=="move (1)")
    tracks:=model.animations[0].tracks
    testing.expect(t,len(tracks)==3 && tracks[0].target=="Bone" && tracks[2].target=="Bone/Bone")
    testing.expect(t,tracks[0].keys[0].tangents && tracks[0].keys[0].out_slope.x==-2)
    position:=anim.track_evaluate(tracks[0].keys,.Position,1)
    rotation:=anim.track_evaluate(tracks[1].keys,.Rotation,1)
    scale:=anim.track_evaluate(tracks[2].keys,.Scale,1)
    testing.expect(t,abs(position.x+1.5)<1e-6,"cubic tangents scale by the two-second interval")
    testing.expect(t,abs(rotation.z+0.8944272)<1e-6 && abs(rotation.w-0.4472136)<1e-6,"cubic quaternion uses component Hermite and normalization")
    testing.expect_value(t,scale,[4]f32{1,1,1,0})
    testing.expect_value(t,anim.track_evaluate(tracks[2].keys,.Scale,2),[4]f32{3,3,3,0})
    testing.expect_value(t,anim.track_evaluate(model.animations[1].tracks[0].keys,.Position,1),[4]f32{-2,2,-2,0})

    report,error,folder:=write_model(t,&model,"write-animation")
    if folder=="" {return}
    defer importer.report_destroy(&report)
    if !testing.expect_value(t,error.code,importer.Error_Code.None) {return}
    testing.expect(t,report.animation_id!={} && len(report.assets)==1 && report.assets[0].id==report.animation_id)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_load(&a,report.assets[0].path),asset.Error.None) {return}
    defer asset.asset_close(&a)
    view,view_error:=asset.animation_view(&a,&types)
    if !testing.expect_value(t,view_error,asset.Error.None) {return}
    library:anim.Library
    testing.expect(t,anim.library_init(&library,asset.animation_library_desc(view)))
    defer anim.library_destroy(&library)
    testing.expect_value(t,asset.animation_clips_add(view,&library),anim.Clip(1))
    bound:=anim.clip_tracks(&library,1)
    testing.expect_value(t,bound[0].target,model.nodes[0].target)
    testing.expect_value(t,bound[2].target,model.nodes[1].target)
    testing.expect_value(t,anim.clip_evaluate(&library,bound[0],1),position)
    testing.expect_value(t,anim.clip_evaluate(&library,bound[1],1),rotation)
    // Imported again over its files, it keeps their ids.
    again,again_error:=write_again(t,&model,filepath.dir(folder))
    defer importer.report_destroy(&again)
    if !testing.expect_value(t,again_error.code,importer.Error_Code.None) {return}
    testing.expect_value(t,again.animation_id,report.animation_id)
    bytes,read_error:=os.read_entire_file(again.assets[0].path,context.temp_allocator)
    testing.expect(t,read_error==nil && mem.compare(a.file,bytes)==0,"reimport writes identical animation bytes")
}

@(test)
gltf_animation_rejects_inconsistent_channels :: proc(t:^testing.T) {
    source,error:=os.read_entire_file(FIXTURES+"animation.gltf",context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return}
    folder:=base.test_folder(t,"invalid-animation")
    if folder=="" {return}
    cases:=[?]struct {from,to:string}{
        {`"path":"scale"`,`"path":"weights"`},
        {`"path":"scale"`,`"path":"rotation"`},
        {`"path":"rotation"`,`"path":"translation"`},
        {`"interpolation":"CUBICSPLINE"`,`"interpolation":"LINEAR"`},
    }
    for test,i in cases {
        changed,_:=strings.replace_all(string(source),test.from,test.to,context.temp_allocator)
        model,import_error:=importer.import_model(write_text(folder,fmt.tprintf("bad-%d.gltf",i),changed),FORMATS[:])
        defer importer.model_destroy(&model)
        testing.expectf(t,import_error.code!=.None,"invalid channel accepted: %s",test.to)
    }
}

@(test)
gltf_animation_paths_survive_node_reordering :: proc(t:^testing.T) {
    source,error:=os.read_entire_file(FIXTURES+"animation.gltf",context.temp_allocator)
    if !testing.expect_value(t,error,nil) {return}
    original,ok:=import_ok(t,FIXTURES+"animation.gltf")
    if !ok {return}
    defer importer.model_destroy(&original)
    text,_:=strings.replace_all(string(source),`"nodes":[{"name":"Bone","children":[1]},{"name":"Bone"}]`,`"nodes":[{"name":"Bone"},{"name":"Bone","children":[0]}]`,context.temp_allocator)
    text,_=strings.replace_all(text,`"nodes":[0]`,`"nodes":[1]`,context.temp_allocator)
    text,_=strings.replace_all(text,`"node":0`,`"node":999`,context.temp_allocator)
    text,_=strings.replace_all(text,`"node":1`,`"node":0`,context.temp_allocator)
    text,_=strings.replace_all(text,`"node":999`,`"node":1`,context.temp_allocator)
    folder:=base.test_folder(t,"animation-order")
    if folder=="" {return}
    reordered,reorder_error:=importer.import_model(write_text(folder,"reordered.gltf",text),FORMATS[:])
    if !testing.expect_value(t,reorder_error.code,importer.Error_Code.None) {return}
    defer importer.model_destroy(&reordered)
    for clip,i in original.animations {for track,j in clip.tracks {
        testing.expect_value(t,reordered.animations[i].tracks[j].target,track.target)
        testing.expect_value(t,anim.track_evaluate(reordered.animations[i].tracks[j].keys,track.property,1),anim.track_evaluate(track.keys,track.property,1))
    }}
}

// A rig under Body: a root and the chains under it, their joints named by
// name, with a triangle skinned to the last joint of each chain and a clip that
// moves each of those along x by 1 + its chain.
@(private="file")
chains_gltf :: proc(chains,length:int,name:proc(chain,segment:int) -> string) -> string {
    data:=make([dynamic]f32,context.temp_allocator)
    nodes,joints,channels,samplers,accessors,views,primitives:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    accessor :: proc(data:^[dynamic]f32,views,accessors:^strings.Builder,values:[]f32,type:string,components:int,count:^int) -> int {
        comma:="," if count^>0 else ""
        fmt.sbprintf(views,`%s{{"buffer":0,"byteOffset":%d,"byteLength":%d}}`,comma,len(data)*4,len(values)*4)
        fmt.sbprintf(accessors,`%s{{"bufferView":%d,"componentType":5126,"count":%d,"type":"%s","min":[0,0,0],"max":[9,9,9]}}`,comma,count^,len(values)/components,type)
        append(data,..values)
        count^+=1
        return count^-1
    }
    count:=0
    fmt.sbprint(&nodes,`{"name":"Body","children":[1,2]},{"name":"Skin","mesh":0,"skin":0},{"name":"Root","children":[`)
    for c in 0..<chains {fmt.sbprintf(&nodes,"%s%d","," if c>0 else "",3+c*length)}
    fmt.sbprint(&nodes,"]}")
    for c in 0..<chains {
        for s in 0..<length {
            at:=3+c*length+s
            fmt.sbprintf(&nodes,`,{{"name":"%s"`,name(c,s))
            if s+1<length {fmt.sbprintf(&nodes,`,"children":[%d]`,at+1)}
            fmt.sbprint(&nodes,"}")
        }
        comma:="," if c>0 else ""
        fmt.sbprintf(&joints,"%s%d",comma,3+c*length+length-1)
        x:=f32(c)
        position:=accessor(&data,&views,&accessors,{x,0,0,x+1,0,0,x,1,0},"VEC3",3,&count)
        weight:=accessor(&data,&views,&accessors,{1,0,0,0,1,0,0,0,1,0,0,0},"VEC4",4,&count)
        rows:[12]u16
        for v in 0..<3 {rows[v*4]=u16(c)}
        joint:=accessor(&data,&views,&accessors,mem.slice_data_cast([]f32,rows[:]),"VEC4",2,&count)
        text:=strings.to_string(accessors)
        cut:=strings.last_index(text,`"componentType":5126,"count":3`)
        fixed:=fmt.tprintf(`%s"componentType":5123%s`,text[:cut],text[cut+len(`"componentType":5126`):])
        strings.builder_reset(&accessors)
        strings.write_string(&accessors,fixed)
        fmt.sbprintf(&primitives,`%s{{"attributes":{{"POSITION":%d,"WEIGHTS_0":%d,"JOINTS_0":%d}}}}`,comma,position,weight,joint)
        times:=accessor(&data,&views,&accessors,{0,1},"SCALAR",1,&count)
        moves:=accessor(&data,&views,&accessors,{0,0,0,x+1,0,0},"VEC3",3,&count)
        fmt.sbprintf(&samplers,`%s{{"input":%d,"output":%d}}`,comma,times,moves)
        fmt.sbprintf(&channels,`%s{{"sampler":%d,"target":{{"node":%d,"path":"translation"}}}}`,comma,c,3+c*length+length-1)
    }
    encoded,_:=base64.encode(slice.to_bytes(data[:]),allocator=context.temp_allocator)
    return fmt.tprintf(`{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[%s],"skins":[{{"joints":[%s]}}],"meshes":[{{"primitives":[%s]}}],"animations":[{{"name":"move","samplers":[%s],"channels":[%s]}}],"accessors":[%s],"bufferViews":[%s],"buffers":[{{"byteLength":%d,"uri":"data:application/octet-stream;base64,%s"}}]}}`,
        strings.to_string(nodes),strings.to_string(joints),strings.to_string(primitives),strings.to_string(samplers),strings.to_string(channels),strings.to_string(accessors),strings.to_string(views),len(data)*4,encoded)
}

// Joints whose paths are longer than a field of the engine, and joints that
// share the name of a sibling, are each bound by the skin and moved by the clip.
@(test)
long_and_repeated_joint_paths_bind_their_own_node :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"joint-paths")
    if folder=="" {return}
    Case :: struct {name:string,chains,length:int,label:proc(chain,segment:int) -> string}
    for c in ([]Case{
        {"deep",2,30,proc(chain,segment:int) -> string {return fmt.tprintf("tentacle_%s_segment_%d","backLeft" if chain==0 else "backRight",segment)}},
        {"levers",5,2,proc(chain,segment:int) -> string {return "RocketLever" if segment==0 else "Handle"}},
        // A sibling already has the name the second would take.
        {"named",3,1,proc(chain,segment:int) -> string {return "Lever" if chain<2 else "Lever (2)"}},
    }) {
        model,ok:=import_ok(t,write_text(folder,fmt.tprintf("%s.gltf",c.name),chains_gltf(c.chains,c.length,c.label)))
        if !ok {continue}
        defer importer.model_destroy(&model)
        bones:=model.skeletons[0].bones
        testing.expect_value(t,len(bones),2+c.chains*c.length)
        for &bone,i in bones {
            path:=base.text_get(bone.path[:])
            testing.expect(t,len(path)<asset.NODE_PATH_CAPACITY && bone.target==base.name_hash(path))
            for &other in bones[:i] {testing.expectf(t,other.target!=bone.target,"%s: two bones are %s",c.name,path)}
            if i>0 {testing.expect(t,bone.parent>=0)}
        }
        mesh:=&model.meshes[0]
        testing.expect(t,len(mesh.joints)==c.chains && len(model.animations[0].tracks)==c.chains)
        for joint,i in mesh.joints {
            track:=model.animations[0].tracks[i]
            testing.expect_value(t,base.text_get(bones[joint.node].path[:]),track.target)
            // Its chain, by the bones above it: the joint of the skin is that node, not one named alike.
            testing.expect_value(t,int(joint.node),2+(i+1)*c.length-1)
            testing.expect_value(t,track.keys[1].value.x,f32(i+1)*-1)
            testing.expect(t,find_target(&model,track.target)>=0,"the entity of the node has the same path")
        }
        if c.name=="deep" {
            testing.expect(t,strings.has_suffix(model.animations[0].tracks[0].target,"/tentacle_backLeft_segment_29"))
        }
        if c.name=="levers" {
            testing.expect_value(t,model.animations[0].tracks[0].target,"Body/Root/RocketLever/Handle")
            testing.expect_value(t,model.animations[0].tracks[4].target,"Body/Root/RocketLever (5)/Handle")
        }
        if c.name=="named" {
            testing.expect_value(t,model.animations[0].tracks[1].target,"Body/Root/Lever (3)")
            testing.expect_value(t,model.animations[0].tracks[2].target,"Body/Root/Lever (2)")
        }
        // What is written verifies: the clip binds the skeleton.
        report,error,_:=write_model(t,&model,fmt.tprintf("joint-paths-%s",c.name))
        defer importer.report_destroy(&report)
        testing.expectf(t,error.code==.None,"%s: %s",c.name,error.message)
        again,again_ok:=import_ok(t,fmt.tprintf("%s/%s.gltf",folder,c.name))
        if !again_ok {continue}
        defer importer.model_destroy(&again)
        for track,i in again.animations[0].tracks {testing.expect_value(t,track.target,model.animations[0].tracks[i].target)}
    }
}

@(private="file")
find_target :: proc(model:^importer.Imported_Model,path:string) -> int {
    for node,i in model.nodes {if node.path==path {return i}}
    return -1
}

// The instances of a scene are often named after what they place: siblings
// that share a name each keep theirs.
@(test)
siblings_that_share_a_name_keep_it :: proc(t:^testing.T) {
    text:=`{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],
"nodes":[{"name":"Map","children":[1,2]},{"name":"Crate","mesh":0,"translation":[1,0,0]},{"name":"Crate","mesh":0,"translation":[2,0,0]}],
"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],
"bufferViews":[{"buffer":0,"byteLength":36}],
"buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}]}`
    folder:=base.test_folder(t,"shared-names")
    if folder=="" {return}
    model,error:=importer.import_model(write_text(folder,"shared.gltf",text),FORMATS[:])
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    defer importer.model_destroy(&model)
    testing.expect_value(t,len(model.nodes),3)
    testing.expect_value(t,model.nodes[2].transform.position,[3]f32{-2,0,0})
    testing.expect(t,model.nodes[1].name=="Crate" && model.nodes[2].name=="Crate" && model.nodes[2].path=="Map/Crate (2)")
}
