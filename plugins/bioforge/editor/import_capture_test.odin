package bioforge_editor

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"

@(test)
capture_filter_response :: proc(t:^testing.T) {
    for fps in ([]f32{30,60}) {
        filter:One_Euro
        raw,filtered,peak,prev,last:f32
        for i in 0..<int(fps*2) {
            x:=f32(.1)+.009*math.sin(f32(i)*2.4)+.004*math.cos(f32(i)*1.7)
            if i>=int(fps) {
                z:=(f32(i)/fps-1.5)/.04
                x=.1+.9*math.exp(-.5*z*z)
            }
            y:=one_euro_smooth(&filter,x,i==0?0:1/fps)
            if i>0 && i<int(fps) {
                raw+=abs(x-prev)
                filtered+=abs(y-last)
            }
            peak=max(peak,(y-.1)/.9)
            prev,last=x,y
        }
        fmt.printf("%.0f fps jitter reduction %.2f%% blink retained %.2f%%\n",
                   fps,100*(1-filtered/raw),100*peak)
        testing.expect(t,filtered<.4*raw && peak>.85)
    }
}

@(test)
capture_rejects_invalid :: proc(t:^testing.T) {
    header :: `{"bfcap_version":1,"source":"android_mediapipe","fps":30,`+
              `"neutral_frame":0,"frames":[`
    row :: `{"time":0,"head_rot_deg":[0,0,0],"jaw_open":0,"eye_look_l":[0,0],`+
           `"eye_look_r":[0,0],"blendshapes":{"eyeBlinkLeft":0}}`
    for item in ([]struct {text:string,expected:Capture_Error}{
        {"",.Invalid},
        {`{"bfcap_version":2}`,.Version},
        {`{"bfcap_version":1,"bfcap_version":1}`,.Invalid},
        {`{"fps":1e999}`,.Invalid},
        {header+`{"time":NaN}]}`,.Invalid},
        {header+`{"time":-1}]}`,.Invalid},
        {header+`{"time":01}]}`,.Invalid},
        {header+`{"extra":0}]}`,.Unknown},
        {header+`{"head_rot_deg":[0,0,0,0]}]}`,.Invalid},
        {header+`{"body_rotations":{"calf_l":[0,0,0,0]}}]}`,.Invalid},
        {header+`{"blendshapes":{"jawOpen":1.2}}]}`,.Invalid},
        {header+`{"blendshapes":{"bogus":0}}]}`,.Unknown},
        {header+row+","+row+"]}",.Time},
        {header+row+"]}",.Invalid},
    }) {
        c,e:=bfcap_parse(item.text)
        testing.expect(t,e==item.expected,item.text)
        delete(c.frames)
    }
    b:=strings.builder_make(context.temp_allocator)
    strings.write_string(&b,header)
    for i in 0..<CAPTURE_MAX_FRAMES {
        fmt.sbprintf(&b,`{{"time":%d,%s,`,i,row[len(`{"time":0,`):])
    }
    strings.write_string(&b,row+"]}")
    c,e:=bfcap_parse(strings.to_string(b))
    defer delete(c.frames)
    testing.expect_value(t,e,.Too_Large)
}

@(test)
capture_native_animation :: proc(t:^testing.T) {
    root:=base.test_folder(t,"android-capture")
    if root=="" {return}
    input:=fmt.tprintf("%s/phone.bfcap.json",root)
    output:=fmt.tprintf("%s/phone.anim",root)
    b:=strings.builder_make(context.temp_allocator)
    strings.write_string(&b,`{"bfcap_version":1,"source":"android_mediapipe","fps":30,`+
                    `"neutral_frame":3,"frames":[`)
    for i in 0..<60 {
        t0:=f32(i)/30
        turn:=math.sin(t0*1.57)
        noise:=.007*math.sin(f32(i)*2.3)
        blink:=max(0,1-abs(t0-.8)*15)
        if i>0 {strings.write_string(&b,",")}
        fmt.sbprintf(&b,`{{"time":%f,"head_rot_deg":[2,%f,-1],"jaw_open":%f,`+
            `"eye_look_l":[0,%f],"eye_look_r":[0,%f],"blendshapes":{{`+
            `"eyeBlinkLeft":%f,"mouthSmileLeft":%f,"mouthUpperUpLeft":%f}},`+
            `"body_rotations":{{"upperarm_l":[0,%f,0,%f]}}}}`,
            t0,25*turn+noise,.03+.5*turn,10*turn,10*turn,
            .03+.94*blink+noise,.1+.75*turn+noise,.2*turn,math.sin(turn),math.cos(turn))
    }
    strings.write_string(&b,"]}")
    if !testing.expect_value(t,base.file_write_atomic(input,transmute([]u8)strings.to_string(b)),
                             .None) {return}
    for path in ([]string{input,os.get_env("BIOFORGE_TEST_CAPTURE",context.temp_allocator)}) {
        if path=="" {continue}
        fmt.println("Checking",path)
        if !testing.expect_value(t,import_android_capture_anim(path,output,{1,2}),.None) {return}
        bytes,read:=os.read_entire_file(output,context.temp_allocator)
        if !testing.expect(t,read==nil) {return}
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&a,bytes),.None) {return}
        defer asset.asset_close(&a)
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        testing.expect_value(t,asset.verify(&a,&types,output),"")
        view,e:=asset.animation_view(&a,&types)
        if !testing.expect_value(t,e,.None) {return}
        neutral:=path==input?3:0
        required:=[]string{"/@morph/eyeBlinkLeft","/@morph/mouthSmileLeft","/@morph/jawOpen",
                           "/@morph/lipUpperUp","/@morph/mouthUpperUpLeft",
                           "head","jaw","eye_l","eye_r","upperarm_l"}
        for target,j in required {
            if path!=input && target=="upperarm_l" {continue}
            found:=false
            for &track in view.tracks {
                if base.text_get(track.target[:])!=target {continue}
                found=true
                testing.expect(t,track.property==(j<5?.Float:.Rotation))
                if !testing.expect_value(t,track.key_count,u32(60)) {return}
                keys:=view.keys[track.first_key:][:track.key_count]
                peak:f32
                for key,k in keys {
                    if j<5 {
                        testing.expect(t,key.value.x>=0 && key.value.x<=1)
                        peak=max(peak,key.value.x)
                    } else {
                        testing.expect(t,abs(linalg.length(key.value)-1)<.0001)
                        peak=max(peak,linalg.length(key.value.xyz))
                    }
                    if k==neutral {testing.expect(t,linalg.length(key.value.xyz)<.00001)}
                }
                testing.expect(t,peak>(j==0?.8:.02),target)
            }
            testing.expect(t,found,target)
        }
    }
}
