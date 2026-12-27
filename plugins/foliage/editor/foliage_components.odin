package foliage_editor

import "mirai:core"
import "mirai:editor"
import foliage "plugins:foliage/runtime"
import pcg "plugins:pcg/runtime"

@(storage)
Foliage_Components :: struct {provider:editor.Component_Provider}
FOLIAGE_COMPONENTS_DEFAULT :: Foliage_Components{provider={added=foliage_companion}}

// A Foliage draws what a Pcg_Graph places: one given to an entity without a
// graph takes one, whose source is made or chosen in its rows.
@(private)
foliage_companion :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info) {
    if t==nil || t.type!=foliage.Foliage || editor.entity_has(editor.edited_world(s),e,pcg.Pcg_Graph) {return}
    if graphs:=editor.component_table(s,"Pcg_Graph");graphs!=nil {editor.component_add(s,e,graphs)}
}
