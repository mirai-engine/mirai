package editor

import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:cook/movie"
import "mirai:editor/api"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/subprocess"

@(test)
record_options_preserve_defaults_and_bound_warmup :: proc(t:^testing.T) {
    st:=new(Api_State);defer free(st)
    if !testing.expect_value(t,api.server_init(&st.server,{port=0,max_methods=16,
        max_connections=1,max_request=64*1024,max_response=1<<20,scratch=4<<20}),api.Init_Error.None) {return}
    defer api.server_destroy(&st.server)
    api_play_record_register(nil,st)
    method:=api.method_find(&st.server,"play.record")
    if !testing.expectf(t,method!=nil,"%s",st.refusal) {return}
    for c in ([]struct {params:string,ok:bool,warmup:int,mp4:string}{
        {"{}",true,0,""},
        {`{"warmup":300,"mp4":"clip.mp4"}`,true,300,"clip.mp4"},
        {`{"warmup":301}`,false,0,""},
        {`{"warmup":-1}`,false,0,""},
    }) {
        base.arena_reset(&st.server.scratch)
        bytes,_,error,ok:=api.params_read(&st.server,method,c.params)
        if !testing.expectf(t,ok==c.ok,"%s: %v",c.params,error) || !ok {continue}
        p:=cast(^Api_Play_Record_Params)raw_data(bytes)
        testing.expect_value(t,p.warmup,c.warmup)
        testing.expect_value(t,base.text_get(p.mp4[:]),c.mp4)
        testing.expect(t,p.format==.Png16 && p.audio && p.fps==30)
    }
}

@(test)
record_silent_mix_counts_stereo_frames :: proc(t:^testing.T) {
    rec:host.World_Recording
    samples:=[4]f32{1,1,1,1}
    for i in 1..=2 {
        host.app_recording_mix(nil,&rec,samples[:])
        testing.expect(t,samples=={} && rec.mixed==u64(i*2))
    }
}

@(test)
record_mp4_muxes_only_requested_audio :: proc(t:^testing.T) {
    if record_ffmpeg("",{"-version"})!="" {return}
    _,_,_,missing:=subprocess.exec({command={"ffprobe","-version"}},context.temp_allocator)
    if missing!=nil {return}
    folder:=base.test_folder(t,"record")
    pixels:[17*17*4]f32
    wav:movie.Wav_Writer
    samples:[4000]f32
    if !testing.expect(t,movie.wav_open(&wav,fmt.tprintf("%s/audio.wav",folder),48000,2)==.None) {return}
    testing.expect(t,movie.wav_append(&wav,samples[:])==.None)
    testing.expect(t,movie.wav_close(&wav)==.None)
    for audio in ([]bool{false,true}) {
        ext:=audio?"png":"exr"
        frame:=fmt.tprintf("%s/frame_000000.%s",folder,ext)
        if audio {
            testing.expect(t,movie.png16_write(frame,pixels[:],17,17)==.None)
        } else {
            testing.expect(t,movie.exr_write(frame,pixels[:],17,17)==.None)
        }
        video:=fmt.tprintf("%s/clean clip.mp4",folder)
        problem:=record_mp4(folder,ext,video,24,audio)
        if !testing.expect(t,problem=="",problem) {continue}
        state,out,stderr,error:=subprocess.exec({command={"ffprobe","-v","error","-show_streams",video}},context.temp_allocator)
        testing.expectf(t,error==nil && state.exit_code==0,"%v %s",error,string(stderr))
        for field in ([]string{"codec_name=h264","pix_fmt=yuv420p","r_frame_rate=24/1","nb_frames=1"}) {
            testing.expect(t,strings.contains(string(out),field),field)
        }
        testing.expect(t,strings.contains(string(out),"codec_name=aac")==audio)
    }
}
