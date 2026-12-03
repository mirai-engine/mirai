// The Fresnel reflectance of a smooth face between two dielectrics, for the
// lighting (brdf.slang) and for material programs, which import this alone.
module fresnel;

// The share of unpolarized light a smooth face between two dielectrics reflects: the mean of its two
// polarizations, (1/2) [sin^2(t - i) / sin^2(t + i) + tan^2(t - i) / tan^2(t + i)] (Fresnel; Tessendorf eq. 62),
// written by cosines so it holds at normal incidence. cos_i: of the incoming ray with the normal on its
// side; eta: the index of the far side over that of the near one. 1 past the critical angle. Its edges, the
// same as its twin's (std/math/fresnel.odin): eta 1 is no face (0, grazing included); an eta not over 0 (or
// NaN) is its limit from above, every ray reflected (1); a cos_i not over 0 (or NaN) is grazing.
public float fresnel_dielectric(float cos_i, float eta) {
    if (eta == 1.0) return 0.0;
    if (!(eta > 0.0)) return 1.0;
    cos_i = cos_i > 0.0 ? min(cos_i, 1.0) : 0.0;
    float sin2_t = (1.0 - cos_i * cos_i) / (eta * eta);
    if (sin2_t >= 1.0) return 1.0;
    float cos_t = sqrt(1.0 - sin2_t);
    float s = (cos_i - eta * cos_t) / (cos_i + eta * cos_t);
    float p = (eta * cos_i - cos_t) / (eta * cos_i + cos_t);
    return 0.5 * (s * s + p * p);
}
