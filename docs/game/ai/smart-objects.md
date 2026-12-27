# Smart objects, fences and place queries

A fixed step binds `behavior.Smart_Offers` and combines it with a reference to `Claims` in
`Smart_View{offers=offers, claims=core.ref(claims)}`. Minds use `behavior.mind_smart_view`.
Bind `^behavior.Smart_Uses` to spend an offer.

## An object that offers a use

```odin
USE_AMMO :: behavior.Smart_Use(1) // the game's ids; 0 is none
ours := behavior.Teams(1 << u32(TEAM_ENEMY))
core.commands_add(c, crate, behavior.Smart_Object{offers = {
    0 = {use=USE_AMMO, at={0,0,1.1}, users=1, uses=4, cooldown=8, teams=ours},
}})
```

`at` is where the user stands, in the object's frame; `yaw` is which way it faces there, from the
object's front; `enter` is where it comes to `at` from, relative to `at` (zero: straight to it);
`uses` 0 is unlimited; `teams` none is open to anyone. `Smart_Object` is also a component to add
to an entity in a scene. Give each independently reservable position its own offer.

The Smart Objects overlay shows the stand point, facing and approach. Green means free,
amber claimed, blue occupied and red spent or cooling down. Mind targets draws arrows to
targets and reservations for selected minds, or all minds if none are selected.

## Going to use it

In the [mind step](mind.md), put `world:behavior.Mind_World` first in `Agent_World`. Add
`uses:^behavior.Smart_Uses` for consumables and `places:behavior.Place_World` for cover.

`offer_act` claims an offer, follows it through `enter` and `at`, faces `yaw` and waits. If a path
fails, it releases the claim and tries the next farther open offer within range. It fails
when none remain or the offer closes or disappears. Higher `Smart_User.priority` can take
the claim until the user faces the object or calls `ai.claim_use`.

```odin
user := behavior.Smart_User{entity=behavior.agent(t), team=TEAM_ENEMY}
if _, open := behavior.smart_nearest(behavior.mind_smart_view(t), USE_AMMO, here, 60, user); open {
    ai.propose(t, .Get_Ammo, 0.85)
}

get_ammo :: proc(w:^Agent_World, a:^ai.Act(Act)) -> ai.Status {
    user := behavior.Smart_User{entity=behavior.agent(a), team=TEAM_ENEMY}
    status, found := behavior.offer_act(a, USE_AMMO, user, 60, 1) // radius, wait s
    if a.phase == .Enter {ai.commit(a, 0.8)} // a trip is not left half done
    if a.phase == .Exit || status != .Success {return status}
    behavior.smart_used(w.uses, found) // counts the use and starts the cooldown
    return .Success
}
```

Read `behavior.act_entity(a, "object")`. The frame words hold the offer index, approach flag
and retry distance. Use another name for a second entity or a separate step for memory.

## A fence or door the game crosses

Put a `Smart_Object` on a `nav.Nav_Link` with a kind like `LINK_VAULT :: nav.Nav_Link_Kind(7)`.
List it in `Nav_Agent.manual`. At the link, `Nav_Path` enters `Crossing` and names the link.
Its `capacity` limits concurrent users. `cross_act` waits for an open offer, then calls
`nav.nav_crossing_skip` after its duration to move to the end or leave the agent where a clip
warped onto `nav.nav_crossing_target` (`anim.motion_target`). A `passthrough` link crosses geometry
that still blocks rays. For pose targets call `nav.nav_crossing_done` at the end.

```odin
if p, ok := behavior.agent_path(t); ok && p.state == .Crossing && p.manual && p.kind == LINK_VAULT {
    ai.propose(t, .Vault, 1)
}
vault :: proc(w:^Agent_World, a:^ai.Act(Act)) -> ai.Status {
    if ai.entering(a) {ai.commit(a, 1)}
    user := behavior.Smart_User{entity=behavior.agent(a), team=TEAM_ENEMY}
    return behavior.cross_act(a, USE_VAULT, user, 0.6)
}
```

## Choosing a place (cover, flank)

`place_pick` returns `Waiting` while the navmesh builds or the tick has spent its budget. Retry.
Immediate and queued queries share the per-tick budget. Rollback restores the queue, budget
and mesh requests together. A fixed step submits `place_query` through `^behavior.Place_Requests`
and reads the answer from `^core.Table(behavior.Place_Result,.Read)`. Try layouts and tests with
`behavior.query`. `Remembered` uses last known positions of enemies of the chosen teams and
anonymous noises. `arc` limits `Rings` to a span in radians around the center's facing direction.
Order tests freely. Rays and path searches run only where they can change the answer. Set
`Place_Test.sight_layers` to choose the blockers for a visibility test. The first test of
`Influence` or `Cover` starts the influence maps, over where the navmesh is made and up to 512 m a
side; they fill over the next ticks. A game that calls `influence_at` or `cover_at` without queries
sets `Behavior_Settings.influence_maps` to `On` in project settings, and `Off` makes none. In a
larger world, give `influence_center` and `influence_size` (cells of `influence_cell` meters).
Cover needs room for nine rays per cell. World snapshots keep the spread and cover progress.

```odin
cover :: proc(w:^Agent_World, a:^ai.Act(Act)) -> ai.Status {
    if ai.stage(a) == 0 {
        q := behavior.Place_Query{center=.Querier, layout=.Offers, use=USE_COVER, outer=14, keep=1}
        falling := ai.Response{kind=.Linear, slope=-1, shift_y=1}
        q.tests[0] = {measure=.Visible, from=.Target, target=enemy, min=0, max=1, response=falling}
        q.tests[1] = {measure=.Path, from=.Querier, min=0, max=30, response=falling}
        q.test_count = 2
        r := behavior.place_pick(a, w.places, q) // the querier is the agent
        if r.status == .Waiting {return .Running}
        if r.status != .Found {return .Failure}
        // r.points[0] is the best place; r.entities[0] and r.offers[0] name its object and offer
    }
}
```

Set `priority` to `Smart_User.priority`. Recheck the returned entity and offer index with
`smart_offer_at`, then call `smart_claim`. Check `ai.claim_held(a)` while walking and call
`ai.claim_use(a)` when use begins.

## Perception and reservations from a step

Give observers a `behavior.Perceiver` and subjects a `behavior.Perceivable`. Set
`Perceiver.sight_layers` for blockers. Read senses and decaying confidence with
`behavior.perceived` or `behavior.perception_best`.

Bind `^behavior.Claims` on the server. Call `claim_take` with `attack_token(target)` or
`smart_key(found)`. Check `claim_open` or `claim_held`. Renew each tick, call `claim_use` on use
and `claim_release` when done. Use `ai.reserve_count(&claims.reservations, key, time.tick)` for
all holders and `ai.reserve_used_count(&claims.reservations, key, time.tick)` for active users.
