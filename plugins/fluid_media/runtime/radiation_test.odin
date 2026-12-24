package fluid_media

import "core:math"
import "core:testing"
import mm "mirai:std/math"

// The candela of 1948: a black body at the freezing point of platinum (2042 K on the scale of 1948, 2041.3
// K on ITS-90) has a luminance of 60 cd/cm2. The emission of an emissivity of 1 there gives it, to the
// accuracy of the color matching fit and the 5 nm sum.
@(test)
a_black_body_at_the_freezing_point_of_platinum_shines_at_sixty_candela_a_square_centimetre :: proc(t:^testing.T) {
    nits:=thermal_emission({1,1,1},2041.3)
    luminance:=0.2126729*nits.r+0.7151522*nits.g+0.0721750*nits.b // Y of linear sRGB
    testing.expectf(t,math.abs(luminance/6.0e5-1)<0.02,"%v cd/m2",luminance)
}

// Its color is that of the Planckian locus at that temperature (std/math blackbody_linear, luminance 1).
@(test)
a_black_body_has_the_color_of_the_planckian_locus :: proc(t:^testing.T) {
    for T in ([3]f32{1200,1811,2500}) {
        nits:=thermal_emission({1,1,1},f64(T))
        locus:=mm.blackbody_linear(T)
        a:=nits/(nits.r+nits.g+nits.b)
        b:=locus/(locus.r+locus.g+locus.b)
        for i in 0..<3 {testing.expectf(t,math.abs(a[i]-b[i])<0.02,"%v K: %v against the locus %v",T,a,b)}
    }
}

// A grey body radiates its share, and reflects the rest; an emissivity unknown (zero) does neither.
@(test)
a_grey_body_radiates_its_share_and_reflects_the_rest :: proc(t:^testing.T) {
    black:=thermal_emission({1,1,1},1811)
    grey:=thermal_emission({0.3,0.3,0.3},1811)
    for i in 0..<3 {testing.expectf(t,math.abs(grey[i]-0.3*black[i])<=1e-4*black[i],"%v against %v",grey,black)}
    testing.expect_value(t,opaque_reflectance({0.3,0.35,0.4}),[3]f32{0.7,0.65,0.6})
    testing.expect_value(t,thermal_emission({},1811),[3]f32{})
    testing.expect_value(t,thermal_emission({1,1,1},0),[3]f32{})
}

// Room-temperature bodies do not glow, and the glow grows steeply with temperature: by Planck's law at 1500 K,
// d ln B / d ln T = x / (1 - e^-x), x = c2 / (lambda T), about the 15th power at 650 nm and the 17th at 550 nm.
@(test)
the_glow_of_a_melt_grows_steeply_with_its_temperature :: proc(t:^testing.T) {
    cold:=thermal_emission({1,1,1},300)
    testing.expect(t,cold.r+cold.g+cold.b<1e-12)
    a:=thermal_emission({1,1,1},1500)
    b:=thermal_emission({1,1,1},1650)
    testing.expectf(t,b.g>2*a.g,"%v at 1500 K, %v at 1650 K",a,b)
}

// The color matching fit at its peaks: y-bar is 1 at 555 nm (within the fit), x-bar 1.06 near 600 nm.
@(test)
the_color_matching_fit_holds_at_its_peaks :: proc(t:^testing.T) {
    testing.expectf(t,math.abs(cie_1931(555).y-1)<0.01,"%v",cie_1931(555))
    testing.expectf(t,math.abs(cie_1931(600).x-1.0622)<0.01,"%v",cie_1931(600))
}

// The metals look like metal: mercury, cold, a mirror of 0.78 (Inagaki et al. 1981) that does not glow; aluminium
// one of 0.90 (Krishnan & Nordine 1993); iron at its melting point radiates 0.374 of a black body there (Watanabe et
// al. 2003) at 650 nm, more toward the blue as Miller's liquid does (0.397 at 550, 0.412 at 450 nm), and
// reflects the rest; solder, the mean of its tin and lead by atomic fraction, about 0.21.
@(test)
the_metals_reflect_and_glow_by_their_sources :: proc(t:^testing.T) {
    medium_named :: proc(name:string) -> Fluid_Medium {
        for m in TEST_MEDIA {if m.name==name {return m.medium}}
        return {}
    }
    mercury:=substance_properties(medium_named("mercury"),293.15,101325)
    for r in mercury.reflectance {testing.expectf(t,abs(r-0.78)<0.005,"mercury reflects %v",mercury.reflectance)}
    testing.expectf(t,mercury.emission[0]<1e-6,"cold mercury glows %v nits",mercury.emission)
    aluminium:=substance_properties(medium_named("aluminium"),1000,101325)
    for r in aluminium.reflectance {testing.expectf(t,r>=0.899 && r<=0.911,"aluminium reflects %v",aluminium.reflectance)}
    iron:=substance_properties(medium_named("iron"),1811,101325)
    black:=thermal_emission({1,1,1},1811)
    sourced:=thermal_emission({0.3738,0.3973,0.4122},1811)
    for c in 0..<2 {testing.expectf(t,abs(iron.emission[c]/sourced[c]-1)<1e-3,"iron %v, its sources %v",iron.emission,sourced)}
    // Its red takes some of the 550 nm band too: between the 650 and 550 nm emissivities.
    testing.expectf(t,iron.emission[0]/black[0]>0.3738 && iron.emission[0]/black[0]<0.3973,"iron %v of a black body %v",iron.emission,black)
    testing.expectf(t,abs(iron.reflectance[1]-0.6027)<1e-4 && abs(iron.reflectance[2]-0.5878)<1e-4,"iron reflects %v",iron.reflectance)
    solder:=substance_properties(medium_named("tin_lead_eutectic"),500,101325)
    for r in solder.reflectance {testing.expectf(t,r>0.78 && r<0.80,"solder reflects %v",solder.reflectance)}
    testing.expectf(t,solder.emission[0]>0 && solder.emission[0]<1e-3,"solder at 500 K glows %v nits",solder.emission)
}

// A red wine's base is red: through a wine glass's 7 cm, the median of Fan et al.'s wines lets through e^-26 of the
// red and nothing of the green and blue; through 1 mm it keeps their colour (L* 67 to 76 of their table 1 is a
// light red). Glycerol bends light more than water, more in the blue (Jakubczyk et al. 2023).
@(test)
a_wine_is_red_and_glycerol_bends_light :: proc(t:^testing.T) {
    wine,glycerol:Fluid_Medium
    for m in TEST_MEDIA {
        if m.name=="ethanol_water_12_vol" {wine=m.medium}
        if m.name=="glycerol" {glycerol=m.medium}
    }
    mm_through:=[3]f64{math.exp(-f64(wine.absorption[0])*1e-3),math.exp(-f64(wine.absorption[1])*1e-3),math.exp(-f64(wine.absorption[2])*1e-3)}
    testing.expectf(t,mm_through[0]>0.65 && mm_through[1]<0.4 && mm_through[2]<0.35,"through 1 mm %v",mm_through)
    testing.expect(t,wine.absorption[0]<wine.absorption[1] && wine.absorption[1]<wine.absorption[2])
    testing.expect(t,glycerol.refractive_index[0]>1.47 && glycerol.refractive_index[2]>glycerol.refractive_index[0])
}

// The Al-Si eutectic takes liquid silicon's emissivity by its atoms: Kawamura et al. 2005's 0.230 at 550 nm, and at
// 450 nm 4 % less by the shape of Jellison & Lowndes 1987 (0.289 against 0.302): the row's 0.1051 there, against the
// 0.1062 of silicon held flat. Grey gives every melt its 550 nm emissivity at every wavelength: less blue to the
// eutectic's glow, a flat reflection; Spectral is the row as measured.
@(test)
a_grey_melt_takes_its_550_nm_emissivity_everywhere :: proc(t:^testing.T) {
    alsi:Fluid_Medium
    for m in TEST_MEDIA {if m.name=="aluminium_silicon_eutectic" {alsi=m.medium}}
    testing.expectf(t,abs(alsi.emissivity[2]-0.1051)<1e-4,"Al-Si at 450 nm %v",alsi.emissivity)
    spectral:=substance_properties(alsi,1200,101325)
    grey:=substance_properties(alsi,1200,101325,0,true,.Grey)
    testing.expect_value(t,spectral.reflectance,opaque_reflectance(alsi.emissivity))
    for r in grey.reflectance {testing.expectf(t,abs(r-(1-alsi.emissivity[1]))<1e-6,"grey reflects %v",grey.reflectance)}
    testing.expect_value(t,grey.emission,thermal_emission({alsi.emissivity[1],alsi.emissivity[1],alsi.emissivity[1]},1200))
    testing.expectf(t,spectral.emission[1]<grey.emission[1],"its green, the blue clamped at 1200 K: spectral %v, grey %v",spectral.emission,grey.emission)
    // Liquids and gases have no emissivity: the form changes nothing of them.
    water:Fluid_Medium
    for m in TEST_MEDIA {if m.name=="water" {water=m.medium}}
    testing.expect_value(t,substance_properties(water,300,101325,0,true,.Grey),substance_properties(water,300,101325))
}
