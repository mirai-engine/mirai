package inventory

import "core:math"
import "mirai:core"
import "mirai:engine/scene"

@(private)
recipe_valid :: proc(r:Craft_Recipe) -> bool {
    if r.output.item=={} || r.output.count<=0 || !(r.seconds>=0) || math.is_inf(r.seconds) {
        return false
    }
    for a in r.ingredients {
        if a!={} && (a.item=={} || a.count<=0) {return false}
    }
    return true
}

// A tool must still be present after taking ingredients. Start runs this as a dry run.
@(private)
craft :: proc(
    bag:^Inventory,tags:^core.Table(scene.Tags,.Read),items:core.Records(Inventory_Item),
    station:core.Entity,recipe:Craft_Recipe,
) -> Error {
    if recipe.station.bits!=0 {
        actual,found:=core.get(tags,station)
        if !found || !scene.tag_has_all(actual,{recipe.station.bits}) {return .Station}
    }
    for a in recipe.ingredients {
        if a!={} {take(bag,items,a,AUTO) or_return}
    }
    for tool in recipe.tools {
        if tool=={} {continue}
        if _,known:=core.record_get(items,tool);!known {return .Invalid}
        present:=false
        for slot in bag.slots {
            if slot.item==tool && slot.count>0 {present=true;break}
        }
        if !present {return .Tool}
    }
    return put(bag,items,recipe.output,AUTO)
}

Dependency_Error :: enum u8 {None,Invalid_Item,Invalid_Recipe,No_Source,Cycle,Out_Of_Memory}
Dependency :: struct {
    error:Dependency_Error,
    item:core.Record(Inventory_Item),
    recipe:core.Record(Craft_Recipe),
}

@(private)
Source :: struct {reachable,produced,required:bool}

@(private)
index :: proc(data:Catalog,item:core.Record(Inventory_Item)) -> int {
    return core.record_index(data.items.set,item.table,item.row,size_of(Inventory_Item))
}

// Seed reachability with external supplies. A second way to make an item can open a cycle.
validate :: proc(data:Catalog) -> Dependency {
    sources,err:=make([]Source,core.records_count(data.items),context.temp_allocator)
    if err!=nil {return {error=.Out_Of_Memory}}
    for &s,i in sources {
        item,ref:=core.records_at(data.items,i)
        if !item_valid(item) {
            return {error=.Invalid_Item,item=ref}
        }
        s.reachable=item.external
    }
    for {
        changed:=false
        for i in 0..<core.records_count(data.recipes) {
            recipe,ref:=core.records_at(data.recipes,i)
            out:=index(data,recipe.output.item)
            if out<0 || !recipe_valid(recipe) {return {error=.Invalid_Recipe,recipe=ref}}
            sources[out].produced=true
            ready:=true
            for j in 0..<len(recipe.ingredients)+len(recipe.tools) {
                item:=recipe.ingredients[j].item if j<len(recipe.ingredients) else
                    recipe.tools[j-len(recipe.ingredients)]
                if item=={} {continue}
                at:=index(data,item)
                if at<0 {return {error=.No_Source,item=item,recipe=ref}}
                sources[at].required=true
                if !sources[at].reachable {ready=false}
            }
            if ready && !sources[out].reachable {sources[out].reachable=true;changed=true}
        }
        if !changed {break}
    }
    problem:Dependency
    for s,i in sources {
        if s.required && !s.reachable {
            _,item:=core.records_at(data.items,i)
            if !s.produced {return {error=.No_Source,item=item}}
            problem={error=.Cycle,item=item}
        }
    }
    return problem
}

@(storage)
Inventory_Check :: struct {generation:[2]u32}

@(step="fixed",loops="editor game")
inventory_check :: proc(data:Catalog,check:^Inventory_Check,problems:^core.Problems) {
    generation:=[2]u32{core.records_generation(data.items),core.records_generation(data.recipes)}
    if check.generation==generation {return}
    check.generation=generation
    if p:=validate(data);p.error!=.None {
        if p.recipe=={} {
            core.report(problems,core.NONE,"inventory.catalog",
                "inventory %v: check item %q (%v) for a valid source",
                p.error,core.record_name(data.items,p.item),p.item)
        } else {
            core.report(problems,core.NONE,"inventory.catalog",
                "inventory %v: check item %q (%v) and recipe %q for a valid source",
                p.error,core.record_name(data.items,p.item),p.item,core.record_name(data.recipes,p.recipe))
        }
    }
}
