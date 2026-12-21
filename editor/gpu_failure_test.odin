package editor

import "core:log"
import "core:testing"
import "mirai:host"
import gpu "mirai:render"

// A headless editor ends with EDITOR_SHADERS while the shaders it started with
// failed or lack a stage a pass asks for: it would measure frames without them.
// One whose session published shaders since, or one with a window, goes on and
// shows them.
@(test)
a_headless_editor_ends_when_its_shaders_failed :: proc(t:^testing.T) {
    Case :: struct {headless:bool,reloads:u64,failed,missing:string,ends:bool}
    cases:=[]Case{
        {headless=true},
        {headless=true,failed="fog.comp",ends=true},
        {headless=true,missing="fog.comp",ends=true},
        {headless=true,reloads=1,failed="fog.comp"},
        {failed="fog.comp",missing="sparks.frag"},
    }
    context.logger=log.nil_logger()
    for c in cases {
        r:=new(gpu.Renderer)
        defer free(r)
        r.shader_assets.failed,r.stages_missing=c.failed,c.missing
        app:=new(host.App)
        defer free(app)
        app.renderer,app.shaders.reloads=r,c.reloads
        s:=new(Session)
        defer free(s)
        s.headless,s.app=c.headless,app
        ended:=shaders_failure_react(s)
        testing.expectf(t,ended==c.ends && s.quit==c.ends && s.shaders_failed==c.ends,"%v",c)
        testing.expectf(t,(host.app_shaders_problem(app)=="")==(c.failed=="" && c.missing==""),"%v: the problem names them",c)
    }
}
