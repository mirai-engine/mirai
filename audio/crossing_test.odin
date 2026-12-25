package mirai_audio

import "core:math"
import "core:testing"

@(private="file") AIR_Z :: f32(413)
@(private="file") AIR_C :: f32(343)
@(private="file") WATER_Z :: f32(998.2*1482)
@(private="file") WATER_C :: f32(1482)

// Right above or under the source, a listener at the surface hears what boundary_transmission lets through, from
// either side; deeper, the side of the faster sound spreads as if c_fast / c_slow times longer: (h1 + h2)^2 /
// (h1 + h2 c2 / c1)^2 of it.
@(test)
the_crossing_at_normal_incidence_is_the_boundary_transmission :: proc(t:^testing.T) {
    normal:=boundary_transmission(AIR_Z,WATER_Z)
    for got in ([2]f32{crossing_energy(WATER_Z,WATER_C,AIR_Z,AIR_C,2,0,0),crossing_energy(AIR_Z,AIR_C,WATER_Z,WATER_C,2,0,0)}) {
        testing.expectf(t,abs(got/normal-1)<1e-5,"%v, wants %v",got,normal)
    }
    a,b:=f64(2),f64(1)
    n:=f64(WATER_C)/f64(AIR_C)
    want:=f64(normal)*(a+b)*(a+b)/((a+b*n)*(a+b*n))
    got:=f64(crossing_energy(AIR_Z,AIR_C,WATER_Z,WATER_C,2,1,0))
    testing.expectf(t,abs(got/want-1)<1e-4,"1 m under: %v, wants %v",got,want)
}

// The field of a point source is reciprocal: a source of the same strength (volume velocity Q, whose pressure is
// omega rho Q / (4 pi R) in its own fluid) heard across the surface gives the same pressure either way. Over the free
// field of each side and as p^2 / Z, the crossing from 1 to 2 is (c1 / c2)^2 times that from 2 to 1, at any place: it holds the
// transmission and the spreading of the bent ray together.
@(test)
the_crossing_is_reciprocal :: proc(t:^testing.T) {
    Place :: struct {h1,h2,across:f32}
    for p in ([?]Place{{1,2,0.5},{0.3,1.6,6},{2,0.2,20},{5,5,3},{0.5,3,40}}) {
        there:=f64(crossing_energy(WATER_Z,WATER_C,AIR_Z,AIR_C,p.h1,p.h2,p.across))
        back:=f64(crossing_energy(AIR_Z,AIR_C,WATER_Z,WATER_C,p.h2,p.h1,p.across))
        ratio:=f64(AIR_C)/f64(WATER_C)
        testing.expectf(t,there>0 && abs(back/(there*ratio*ratio)-1)<1e-3,"%v: water to air %v, air to water %v",p,there,back)
    }
}

// Seen from the water, the air shows through a cone of 13.4 degrees about the vertical (Snell's window): a
// listener in the air far off to the side of a source under the water hears it through a ray that leaves the
// water almost flat, far less than from above.
@(test)
a_source_under_the_water_is_heard_through_snells_window :: proc(t:^testing.T) {
    above:=crossing_energy(WATER_Z,WATER_C,AIR_Z,AIR_C,0.5,1.6,0)
    aside:=crossing_energy(WATER_Z,WATER_C,AIR_Z,AIR_C,0.5,1.6,20)
    testing.expectf(t,aside<above*0.1,"above %v, 20 m aside %v",above,aside)
    window:=math.asin(f64(AIR_C)/f64(WATER_C))*180/math.PI
    testing.expectf(t,abs(window-13.38)<0.01,"%v degrees",window)
}

// What is no fluid crosses whole; nothing that is no number comes out.
@(test)
a_crossing_without_fluids_is_whole :: proc(t:^testing.T) {
    testing.expect_value(t,crossing_energy(0,AIR_C,WATER_Z,WATER_C,1,1,1),1)
    testing.expect_value(t,crossing_energy(AIR_Z,0,WATER_Z,WATER_C,1,1,1),1)
    got:=crossing_energy(AIR_Z,AIR_C,WATER_Z,WATER_C,0,0,3)
    testing.expectf(t,got==got && got>0,"%v",got)
    far:=crossing_energy(AIR_Z,AIR_C,WATER_Z,WATER_C,0,1,1e6)
    testing.expectf(t,far==far && far>=0,"%v",far)
}
