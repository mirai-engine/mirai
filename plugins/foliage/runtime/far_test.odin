package foliage

import "core:testing"

// A layer casts swaying shadows by its size, not by its wind: one standing
// lower than SHADOW_SWAY_HEIGHT casts at rest however much it sways, one
// over it follows the wind if it sways at all, as far as its farthest point
// moves in the strongest wind; one that casts no shadow, or does not sway, none.
@(test)
a_type_casts_swaying_shadows_by_its_size :: proc(t:^testing.T) {
    cases:=[?]struct{name:string,size,wind:f32,shadow,sways:bool}{
        {"grass",0.5,1,true,false},{"flowers",0.4,16,true,false},{"wheat",1.2,49,true,false},
        {"tall grass of wind 30",0.3,30,true,false},{"bush",1.5,1,true,true},{"hazel",3,1,true,true},
        {"tree",12,1,true,true},{"tree without shadow",12,1,false,false},{"tree without wind",12,0,true,false},
    }
    for c in cases {
        k:=Look{wind=c.wind,casts_shadow=c.shadow,scale={1,1},height={1,1}}
        sway:=shadow_sway(k,c.size,c.size)
        testing.expectf(t,(sway>0)==c.sways,"%s of %v m: its shadow sways %v m",c.name,c.size,sway)
        lean:=sway_amount(k)*WIND_SPEED_MAX
        if c.sways {testing.expectf(t,abs(sway-(c.size*lean+turbulence_reach(lean,c.size)))<1e-4,"%s sways %v m at its tip",c.name,sway)}
    }
}

// What stirs on its own in a plant moves no farther than its lean and its
// height allow, both held to their limits, and the box the views cull a
// layer by holds it on top of its sway.
@(test)
what_stirs_in_a_plant_stays_within_its_reach :: proc(t:^testing.T) {
    cases:=[?]struct{lean,height,reach:f32}{
        {0,1,0},{0.2,0,0},{-1,1,0},{0.2,-1,0},
        {0.2,0.3,SWAY_TURBULENCE*0.2*0.3},
        {0.2,10,SWAY_TURBULENCE*0.2*SWAY_TURBULENCE_HEIGHT},
        {3,0.3,SWAY_TURBULENCE*SWAY_TURBULENCE_LEAN*0.3},
        {3,10,SWAY_TURBULENCE*SWAY_TURBULENCE_LEAN*SWAY_TURBULENCE_HEIGHT},
    }
    for c in cases {testing.expectf(t,abs(turbulence_reach(c.lean,c.height)-c.reach)<1e-6,"a lean of %v rad %v m up stirs %v m",c.lean,c.height,turbulence_reach(c.lean,c.height))}
    grass:=Look{wind=5,flutter=2}
    lean:=WIND_SPEED_MAX*sway_amount(grass)+BEND_LEAN_MAX
    testing.expect(t,abs(hook_reach(grass,0.4)-(0.4*lean+turbulence_reach(lean,0.4)+WIND_SPEED_MAX*flutter_amount(grass)))<1e-5)
    testing.expect(t,hook_reach(grass,0.4)>0.4*lean+WIND_SPEED_MAX*flutter_amount(grass))
}
