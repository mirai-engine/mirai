package fluid_media

import "core:math"

// What the surface of a melt radiates at its temperature, as the color the
// renderer takes for an emission in nits (linear sRGB, luminance in cd/m2):
// the black body of Planck's law times the medium's normal spectral emissivity,
// seen by the CIE 1931 standard observer. Opaque, it reflects at normal
// incidence what it does not emit (Kirchhoff's law): its reflectance is
// 1 - emissivity (the Fresnel reflectance of its optical constants, where the
// emissivity came from them: fits/fit_media.py). Evaluated when the substance changes, never per frame.

PLANCK_C1L :: 1.191042972e-16 // 2 h c^2, W m2/sr (CODATA 2018)
PLANCK_C2 :: 1.438776877e-2   // h c / k, m K (CODATA 2018)
LUMINOUS_EFFICACY :: 683.002  // lm/W, K_m at 555 nm, where y-bar is 1 (the candela fixes 683 exactly at 540 THz)

// The wavelengths (nm) Fluid_Medium.emissivity, refractive_index and absorption are given at.
MEDIUM_WAVELENGTHS :: [3]f64{650,550,450}

// The spectral radiance (W/(m2 sr m)) of a black body at a wavelength (nm) and temperature (K).
planck :: proc "contextless" (nanometres,T:f64) -> f64 {
    if !(T>0) {return 0}
    l:=nanometres*1e-9
    x:=PLANCK_C2/(l*T)
    if x>700 {return 0}
    return PLANCK_C1L/(l*l*l*l*l*(math.exp(x)-1))
}

// The CIE 1931 2 degree color matching functions, the multi-lobe piecewise Gaussian fit of Wyman, Sloan
// and Shirley 2013 (JCGT 2(2), eq. 4 and table 1). Their table 2, the row of the multi-lobe fit: the largest
// squared error against the CIE tables is 2.0e-4, 6.4e-5 and 4.9e-4 for x-bar, y-bar and z-bar, the mean squared
// error 3.1e-5, 7.1e-6 and 1.6e-5.
cie_1931 :: proc "contextless" (nanometres:f64) -> (xyz:[3]f64) {
    lobe :: proc "contextless" (l,weight,mean,below,above:f64) -> f64 {
        t:=(l-mean)*(below if l<mean else above)
        return weight*math.exp(-0.5*t*t)
    }
    l:=nanometres
    xyz.x=lobe(l,0.362,442.0,0.0624,0.0374)+lobe(l,1.056,599.8,0.0264,0.0323)+lobe(l,-0.065,501.1,0.0490,0.0382)
    xyz.y=lobe(l,0.821,568.8,0.0213,0.0247)+lobe(l,0.286,530.9,0.0613,0.0322)
    xyz.z=lobe(l,1.217,437.0,0.0845,0.0278)+lobe(l,0.681,459.0,0.0385,0.0725)
    return
}

// The emissivity of the medium at a wavelength: linear between its three, flat past them.
@(private)
emissivity_at :: proc "contextless" (e:[3]f32,nanometres:f64) -> f64 {
    l:=MEDIUM_WAVELENGTHS
    if nanometres>=l[0] {return f64(e[0])}
    if nanometres<=l[2] {return f64(e[2])}
    if nanometres>=l[1] {return f64(e[1])+(f64(e[0])-f64(e[1]))*(nanometres-l[1])/(l[0]-l[1])}
    return f64(e[2])+(f64(e[1])-f64(e[2]))*(nanometres-l[2])/(l[1]-l[2])
}

// The emission (nits, linear sRGB) of a surface of that normal spectral emissivity at T: the integral of
// emissivity x Planck x the color matching functions from 380 to 780 nm every 5 nm (trapezoids), times the
// luminous efficacy, to linear sRGB by the matrix derived from the primaries and D65 white of IEC 61966-2-1 (to 7
// digits; the standard prints it to 4).
thermal_emission :: proc "contextless" (emissivity:[3]f32,T:f64) -> (nits:[3]f32) {
    if emissivity=={} || !(T>0) {return}
    XYZ:[3]f64
    for step in 0..=80 {
        l:=380+5*f64(step)
        w:=0.5 if step==0 || step==80 else 1
        XYZ+=w*emissivity_at(emissivity,l)*planck(l,T)*cie_1931(l)
    }
    XYZ*=LUMINOUS_EFFICACY*5e-9 // dl in m
    rgb:=[3]f64{
         3.2404542*XYZ.x-1.5371385*XYZ.y-0.4985314*XYZ.z,
        -0.9692660*XYZ.x+1.8760108*XYZ.y+0.0415560*XYZ.z,
         0.0556434*XYZ.x-0.2040259*XYZ.y+1.0572252*XYZ.z,
    }
    for c,i in rgb {nits[i]=f32(max(c,0))}
    return
}

// What an opaque surface of that emissivity reflects at normal incidence, by Kirchhoff's law.
opaque_reflectance :: proc "contextless" (emissivity:[3]f32) -> (r:[3]f32) {
    for e,i in emissivity {r[i]=clamp(1-e,0,1)}
    return
}
