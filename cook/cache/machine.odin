package cache

import "core:time"
import "mirai:asset"
import "mirai:project"
import "mirai:store"

// What the sweep of the machine's store keeps of its caches: a section of the
// file of the engine on this machine (project.settings_file of the Engine
// layer), as {"Cache_Settings": {"unused_days": 30, "budget_gib": 50}}.
Cache_Settings :: struct {
    unused_days:int, // a result neither built nor read this long goes; 0: none goes by age
    budget_gib:int,  // GiB the store may use before the results read longest ago go; 0: no budget
}

CACHE_SETTINGS_DEFAULT :: Cache_Settings{
    unused_days=int(store.CACHE_TTL/(24*time.Hour)),
    budget_gib=int(asset.MACHINE_CACHE_BUDGET>>30),
}

// The policy of the caches of the machine's store, as the file of the engine
// at engine_root sets it over CACHE_SETTINGS_DEFAULT; the default when it
// says nothing, does not read or the process reads no file of the machine.
machine_policy :: proc(engine_root:string) -> store.Cache_Policy {
    settings:=CACHE_SETTINGS_DEFAULT
    list:=[]project.Setting{{name="Cache_Settings",info=type_info_of(Cache_Settings),value=&settings,machine=true,
        default=proc(dst:rawptr) {(^Cache_Settings)(dst)^=CACHE_SETTINGS_DEFAULT}}}
    if .Engine in project.settings_layers_of_process() {
        if error,_:=project.settings_load(list,"",engine_root,{.Engine});error.code!=.None {settings=CACHE_SETTINGS_DEFAULT}
    }
    return policy_of(settings)
}

// The policy settings say.
policy_of :: proc(settings:Cache_Settings) -> store.Cache_Policy {
    return {ttl=time.Duration(max(settings.unused_days,0))*24*time.Hour,budget=u64(max(settings.budget_gib,0))<<30}
}
