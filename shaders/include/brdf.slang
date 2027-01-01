// The reflectance of a point (OpenPBR): a metallic-roughness base, Lambert
// diffuse plus a GGX specular lobe that may be anisotropic, under a coat and
// a fuzz, and the light a thin base lets through from its other side.
// Lighting stays in "Lambert-normalized" units (see lighting.slang): the
// irradiance terms are already divided by pi, so the specular lobe is
// multiplied by pi instead of the diffuse lobe being divided by it.
// The texture table holds the split-sum table of the lobe. A module that
// scene.slang imports.
module brdf;
import base;
import texture_table;
#include <material_schema.slang>
#include <shared_constants.slang>

// Below this the highlight of a point light is smaller than a pixel and the
// lobe overflows half floats.
public static const float MIN_ROUGHNESS = 0.045;
public static const float MIN_DIRECT_ROUGHNESS = 0.08;
// Below this glass shows the scene behind it sharp without blurring.
public static const float MIRROR_ROUGHNESS = 0.06;

// A lobe narrower than the spread of the normal over what one value of the
// light stands for (a pixel, or a point of the direct light) flickers as the
// jitter moves it: that spread, the variance of the normal over it, widens the
// lobe (Tokuyoshi and Kaplanyan 2019).
public float roughness_widened(float roughness, float variance) {
    float alpha = roughness * roughness;
    return sqrt(sqrt(clamp(alpha * alpha + min(2.0 * variance, 0.18), 0.0, 1.0)));
}

// What a point holds besides its base (asset.Material_Layers), as its
// material gives it there; zero weights where it holds none.
public struct Material_Layers {
    public uint bits;             // MATERIAL_LAYER_*
    public float coat;            // the share of the surface the coat covers
    public float coat_roughness;
    public float coat_ior;
    public float3 coat_color;     // what of white light the coat leaves crossing it in and out at normal incidence
    public float3 coat_normal;
    public float fuzz;
    public float3 fuzz_color;
    public float fuzz_roughness;
    public float anisotropy;
    public float3 tangent;        // the direction the specular lobe of the base stretches along, across its normal
    public float diffuse_transmission;          // of the light the base scatters, the share that leaves through the other side
    public float3 diffuse_transmission_color;
    public float subsurface;                    // of the light the base scatters, the share that spreads under it (subsurface.comp)
    public float3 subsurface_color;             // the share of subsurface_radius each channel spreads over
    public float subsurface_radius;             // metres
    public float hair_scatter, hair_backlit;
    public float stylized_softness;             // a stylized point: the width of its terminator in the cosine
    public float3 stylized_shade;               // a stylized point: what it takes of the light around
};
public Material_Layers material_layers_none() {
    Material_Layers l = (Material_Layers)0;
    l.coat_ior = MATERIAL_DEFAULT_COAT_IOR;
    l.coat_color = float3(1.0);
    l.fuzz_color = float3(1.0);
    l.fuzz_roughness = MATERIAL_DEFAULT_FUZZ_ROUGHNESS;
    l.diffuse_transmission_color = float3(1.0);
    l.subsurface_color = float3(1.0);
    l.stylized_softness = MATERIAL_DEFAULT_STYLIZED_SOFTNESS;
    l.stylized_shade = MATERIAL_DEFAULT_STYLIZED_SHADE;
    return l;
}

// A surface point as the lights see it. shading_make fills the fields below
// roughness, which every light it adds shares; shading_layers the ones of
// the layers over the base (OpenPBR), which a point without them leaves zero.
// Its colors, directions and terms are mhalf (base.slang); its position, the
// alphas a lobe squares, the indices and the anisotropy of a medium stay float.
public struct Shading {
    public float3 position;
    public mhalf3 normal;    // zero: a point lit from every side alike, which only has a diffuse reflectance
    public mhalf3 view;      // towards the eye or the origin of the ray
    public mhalf3 diffuse;   // diffuse reflectance
    public mhalf3 f0;        // specular reflectance at normal incidence; zero for a diffuse-only point
    public mhalf3 f90;       // grazing reflectance; specular factor can remove the lobe
    public float eta;         // over 0: its index over that of the side of the view, and the base reflects as Fresnel
                              // says for it (fresnel_dielectric) times f0 over the F0 of that index, at most 1; 0:
                              // Schlick from f0
    public mhalf roughness; // perceptual
    public bool glossy;       // it has a specular lobe
    public float alpha;       // of the lobe for direct light
    public mhalf nov;
    public mhalf2 dfg;       // the split sum of the lobe (dfg_lookup); zero without a specular lobe
    public mhalf3 energy;    // what the light that bounces between microfacets adds to the lobe
    public mhalf3 mirror;    // the view reflected about the normal, bent along an anisotropic lobe
    public uint layers;       // MATERIAL_LAYER_*
    // The anisotropic lobe of the base: its alphas along the tangent and the bitangent.
    public mhalf3 tangent;
    public mhalf3 bitangent;
    public float alpha_t;
    public float alpha_b;
    // The coat.
    public mhalf coat;          // the share of the surface it covers
    public mhalf3 coat_normal;
    public mhalf coat_roughness;
    public float coat_alpha;     // of its lobe for direct light
    public mhalf coat_nov;
    public mhalf coat_f0;
    public float coat_eta;
    public mhalf2 coat_dfg;
    public mhalf coat_energy;
    public mhalf3 coat_mirror;
    public mhalf3 coat_color;
    public mhalf3 below_coat;   // weight * (1 - E) * darkening * transmission towards the view: what the base under it sends out
    public mhalf3 coat_through; // its mean transmission towards the light around (indirect_compose)
    // The fuzz.
    public mhalf fuzz;          // weight * its albedo at the view: the share of the light under it it takes
    public mhalf3 fuzz_color;   // weight * color * that albedo: what it reflects of light from everywhere
    public mhalf3 fuzz_normal;
    public mhalf3 fuzz_x;       // the frame of its lobe: in the plane of the view and its normal
    public float2 fuzz_ltc;      // the inverse transform of its lobe (aInv, bInv)
    // The diffuse transmission: what it sends towards its viewer of light
    // that reaches its other side, as a Lambert reflector facing that side
    // would (shading_back), the layers over it included.
    public mhalf3 transmit;
    public mhalf4 wrap; // RGB cosine widths and diffuse share outside screen-space diffusion
    // A stylized point (MATERIAL_LAYER_STYLIZED), diffuse alone: the width of
    // its terminator in the cosine, and what it takes of the light around.
    public mhalf softness;
    public mhalf3 shade;
    public mhalf hair_scatter, hair_backlit;
    // A point of a medium (shading_medium), whose normal is zero: it sends
    // towards view what the phase function of its anisotropy (media_phase)
    // gives of the light from each direction, and nothing of a lobe.
    public bool medium;
    // The other side of a thin transmitting surface (shading_back): its
    // diffuse holds what it transmits and its response uses wrapped diffuse
    // with a view-dependent forward-scattering lobe.
    public bool transmission;
    public float anisotropy;
    public float across;      // how wide the place of the medium it stands for is, metres: the maps of the shadows read a texel about as wide
    public float footprint;   // a surface of a view: how wide its pixel is there, metres
};

// How wide the place a point stands for is, metres: what the image a light
// shows is blurred over there (0: as sharp as its texture).
public float shading_footprint(Shading s) { return max(s.footprint, s.across); }

// 1 - noh^2 is taken as |n x h|^2: near the peak of a sharp lobe, 1 - noh^2
// rounds away what the lobe is made of, and a highlight of glass bands.
public float ggx_distribution(float3 n, float3 h, float alpha) {
    float a2 = alpha * alpha;
    float noh = saturate(dot(n, h));
    float3 across = cross(n, h);
    float d = dot(across, across) + noh * noh * a2;
    return a2 / (PI * d * d);
}

// Height-correlated Smith visibility (Heitz 2014); includes 1 / (4 NoL NoV).
public float ggx_visibility(float nol, float nov, float alpha) {
    float a2 = alpha * alpha;
    float gv = nol * sqrt(nov * nov * (1.0 - a2) + a2);
    float gl = nov * sqrt(nol * nol * (1.0 - a2) + a2);
    return 0.5 / max(gv + gl, 1e-5);
}

// A microfacet normal of the GGX lobe among those the viewer can see
// (Heitz 2018), in the frame whose z is the surface normal. view points
// towards the viewer; u are two random numbers. alpha: along x and y of the
// frame, which an anisotropic lobe stretches differently.
public float3 sample_visible_normal(float3 view, float2 alpha, float2 u) {
    float3 vh = normalize(float3(alpha.x * view.x, alpha.y * view.y, view.z));
    float length2 = vh.x * vh.x + vh.y * vh.y;
    float3 t1 = length2 > 0.0 ? float3(-vh.y, vh.x, 0.0) * rsqrt(length2) : float3(1.0, 0.0, 0.0);
    float3 t2 = cross(vh, t1);
    float r = sqrt(u.x);
    float phi = 2.0 * PI * u.y;
    float p1 = r * cos(phi);
    float p2 = r * sin(phi);
    float s = 0.5 * (1.0 + vh.z);
    p2 = (1.0 - s) * sqrt(max(1.0 - p1 * p1, 0.0)) + s * p2;
    float3 nh = p1 * t1 + p2 * t2 + sqrt(max(1.0 - p1 * p1 - p2 * p2, 0.0)) * vh;
    return normalize(float3(alpha.x * nh.x, alpha.y * nh.y, max(nh.z, 0.0)));
}
public float3 sample_visible_normal(float3 view, float alpha, float2 u) { return sample_visible_normal(view, float2(alpha), u); }

public float3 fresnel_schlick(float3 f0, float3 f90, float voh) {
    float x = clamp(1.0 - voh, 0.0, 1.0);
    float x2 = x * x;
    return f0 + (f90 - f0) * (x2 * x2 * x);
}

public float3 fresnel_schlick(float3 f0, float f90, float voh) { return fresnel_schlick(f0, float3(f90), voh); }

__exported import fresnel;

// Of light that comes evenly from the whole hemisphere over a smooth face (as a sky), the share the face
// lets through: 1 - R over the hemisphere weighed by the cosine, 2 int (1 - R(mu)) mu dmu (Tessendorf eq.
// 61-62), by the midpoints of 16 steps of mu: within 4e-4 of the integral for water and glass.
public float fresnel_diffuse_transmittance(float eta) {
    float sum = 0.0;
    for (uint i = 0u; i < 16u; i++) {
        float mu = (float(i) + 0.5) / 16.0;
        sum += (1.0 - fresnel_dielectric(mu, eta)) * mu;
    }
    return sum * (2.0 / 16.0);
}

public float diffuse_remaining(float3 reflectance) { return 1.0 - saturate(max(reflectance.r, max(reflectance.g, reflectance.b))); }

// Smith's masking of the GGX lobe: the share of its microfacets a direction
// at cosine `cosine` of the normal sees.
public float smith_masking(float cosine, float alpha) {
    float a2 = alpha * alpha;
    return 2.0 * cosine / max(cosine + sqrt(a2 + (1.0 - a2) * cosine * cosine), 1e-6);
}

// The split-sum table of the specular lobe (Karis 2013): for a view at cosine
// nov of the normal and a perceptual roughness, x is the share of F0 and y
// that of F90 the lobe reflects, with Schlick's Fresnel, of light that comes
// evenly from the whole hemisphere. x + y is its directional albedo with a
// Fresnel of one: what it keeps without the light that bounces between
// microfacets. render builds it once (dfg.comp) into the entry DFG_TEXTURE of
// the texture table, DFG_SIZE texels a side from 0 to 1 on each axis.
#define DFG_SAMPLES 512u

// The integral of the table at one texel, over directions of the visible
// normals of the lobe (Heitz 2018), whose estimate of the lobe with its
// cosine is the masking of the light over that of the view.
public float2 dfg_integrate(float nov, float roughness) {
    float alpha = roughness * roughness;
    float3 view = float3(sqrt(saturate(1.0 - nov * nov)), 0.0, nov);
    float2 sum = float2(0.0);
    for (uint i = 0u; i < DFG_SAMPLES; i++) {
        float2 u = float2((float(i) + 0.5) / float(DFG_SAMPLES), float(reversebits(i)) * 2.3283064365386963e-10);
        float3 h = sample_visible_normal(view, alpha, u);
        float voh = saturate(dot(view, h));
        float nol = 2.0 * voh * h.z - view.z;
        if (nol <= 0.0) continue;
        float weight = ggx_visibility(nol, nov, alpha) * 4.0 * nol * nov / smith_masking(nov, alpha);
        float x = 1.0 - voh;
        float schlick = x * x * x * x * x;
        sum += float2(1.0 - schlick, schlick) * weight;
    }
    return sum / float(DFG_SAMPLES);
}

public float2 dfg_lookup(float nov, float roughness) {
    float2 uv = (saturate(float2(nov, roughness)) * (DFG_SIZE - 1.0) + 0.5) / DFG_SIZE;
    return material_textures[DFG_TEXTURE].SampleLevel(linear_sampler, uv, 0.0).rg;
}

// The Fresnel reflectance of the base at cosine voh of the half vector: Schlick from f0, or with an index
// (Shading.eta) the exact one of Tessendorf eq. 62 scaled to f0 at normal incidence.
public float3 shading_fresnel(Shading s, float voh) {
    if (!(s.eta > 0.0)) return fresnel_schlick(s.f0, s.f90, voh);
    float r = (s.eta - 1.0) / (s.eta + 1.0);
    return saturate(float3(s.f0) * (fresnel_dielectric(voh, s.eta) / max(float(mhalf(r * r)), 1e-6)));
}

// What the specular lobe reflects of light that comes evenly from around it,
// the light that bounces between its microfacets included. With an index, the
// exact Fresnel at the view times the albedo of the lobe (x + y of the table):
// exact as the lobe narrows to a mirror. A rough lobe reflects by its microfacets,
// at the angles of their half vectors, not of the view: the Fresnel at the view
// alone would reach 1 at grazing where the facets' mean stays lower (a rim that
// glows). The split sum already holds that mean for Schlick's curve, so the lobe
// goes over to it as it roughens, fully by a perceptual roughness of 0.5, where
// the two curves differ least on what the lobe averages; no table more.
public float3 environment_reflectance(Shading s) {
    float3 split = s.f0 * s.dfg.x + s.f90 * s.dfg.y;
    if (s.eta > 0.0) {
        float3 exact = shading_fresnel(s, s.nov) * (s.dfg.x + s.dfg.y);
        return lerp(exact, split, smoothstep(0.0, 0.5, s.roughness)) * s.energy;
    }
    return split * s.energy;
}
// What the specular lobe of the base leaves to what it covers, the diffuse
// lobe and the diffuse transmission, for every light alike: one minus its
// directional albedo at the view (the albedo scaling of OpenPBR).
public float base_diffuse_share(Shading s) { return diffuse_remaining(environment_reflectance(s)); }

public float3 diffuse_reflectance(float3 base_color, float metallic) { return base_color * (1.0 - metallic); }
// The F0 of the default dielectric: the specular color and factor of the
// default material at its IOR.
public float3 default_dielectric_f0() {
    float ratio = (MATERIAL_DEFAULT_IOR - 1.0) / (MATERIAL_DEFAULT_IOR + 1.0);
    return MATERIAL_DEFAULT_SPECULAR_COLOR * (MATERIAL_DEFAULT_SPECULAR_FACTOR * ratio * ratio);
}
public float3 specular_f0(float3 base_color, float metallic) { return lerp(default_dielectric_f0(), base_color, metallic); }

// Reflectance of a surface seen as a diffuse reflector, for the bounces
// behind the first hit: its specular lobe is folded into its albedo so the
// energy it reflects is not lost.
public float3 bounce_albedo(float3 base_color, float metallic) {
    return min(diffuse_reflectance(base_color, metallic) + specular_f0(base_color, metallic), float3(1.0));
}

public Shading shading_make(float3 position, float3 normal, float3 view, float3 diffuse, float3 f0, float3 f90, float roughness) {
    Shading s = (Shading)0;
    s.position = position;
    s.normal = mhalf3(normal);
    s.view = mhalf3(view);
    s.diffuse = mhalf3(diffuse);
    s.f0 = mhalf3(f0);
    s.f90 = mhalf3(f90);
    s.roughness = mhalf(roughness);
    s.glossy = max(max(f0.r, max(f0.g, f0.b)), max(f90.r, max(f90.g, f90.b))) > 0.0 && dot(normal, normal) > 0.5;
    float lobe = max(roughness, MIN_DIRECT_ROUGHNESS);
    s.alpha = lobe * lobe;
    s.nov = mhalf(max(dot(normal, view), 1e-4));
    s.dfg = mhalf2(s.glossy ? dfg_lookup(s.nov, roughness) : float2(0.0));
    // A single-scattering lobe loses the light that bounces between
    // microfacets; rough metals get it back (Kulla and Conty, as in Filament).
    s.energy = mhalf3(s.glossy ? 1.0 + f0 * (1.0 / max(s.dfg.x + s.dfg.y, 1e-3) - 1.0) : float3(1.0));
    s.mirror = mhalf3(reflect(-view, normal));
    s.coat_color = mhalf3(1.0);
    s.coat_through = mhalf3(1.0);
    return s;
}

// Henyey-Greenstein times pi: what a point of a medium sends towards the eye
// of Lambert-normalized light. cosine: between where the light goes and where
// the eye looks; g, the anisotropy of the medium, forward above 0. Its mean
// over every direction is a quarter.
public float media_phase(float cosine, float g) {
    float g2 = g * g;
    return 0.25 * (1.0 - g2) / pow(max(1.0 + g2 - 2.0 * g * cosine, 1e-4), 1.5);
}

// A point of a medium seen from `view`, of anisotropy g, standing for a
// place `across` metres wide: its diffuse reflectance is what it sends of
// light that comes evenly from around.
public Shading shading_medium(float3 position, float3 view, float g, float across) {
    Shading s = shading_make(position, float3(0.0), view, float3(0.25), float3(0.0), float3(0.0), 1.0);
    s.medium = true;
    s.anisotropy = g;
    s.across = across;
    return s;
}

public Shading shading_diffuse(float3 position, float3 normal, float3 albedo) {
    return shading_make(position, normal, normal, albedo, float3(0.0), float3(0.0), 1.0);
}

public Shading shading_surface(float3 position, float3 normal, float3 view, float3 base_color, float metallic, float roughness, float3 f0, float f90) {
    return shading_make(position, normal, view, diffuse_reflectance(base_color, metallic), f0, float3(f90), roughness);
}

public Shading shading_surface(float3 position, float3 normal, float3 view, float3 base_color, float metallic, float roughness) {
    return shading_surface(position, normal, view, base_color, metallic, roughness, specular_f0(base_color, metallic), 1.0);
}

// ---------------------------------------------------------------- layers (OpenPBR)

// The directional albedo of the internal reflection of a smooth dielectric
// of relative index eta for light from everywhere (the fit of the OpenPBR
// specification, for eta from 1 to 3).
public float dielectric_internal_albedo(float eta) {
    return log((10893.0 * eta - 1438.2) / (-774.4 * eta * eta + 10212.0 * eta + 1.0));
}

// What the coat leaves of light that crosses it once at cosine `mu` of its
// normal outside it: its color is the transmittance in and out at normal
// incidence, and the path inside grows as the refracted ray tilts.
public float3 coat_transmission(float3 color, float mu, float eta) {
    float inside = sqrt(max(1.0 - (1.0 - mu * mu) / (eta * eta), 1e-4));
    return pow(max(color, float3(1e-4)), float3(0.5 / inside));
}

// The fuzz lobe of Zeltner, Burley and Chiang (2022, "Practical Multiple-
// Scattering Sheen Using Linearly Transformed Cosines"), as OpenPBR takes it:
// its directional albedo and the inverse transform of its LTC, fits in the
// cosine of the view and the roughness (MaterialX, Apache-2.0).
public float fuzz_albedo(float x, float y) {
    float s = y * (0.0206607 + 1.58491 * y) / (0.0379424 + y * (1.32227 + y));
    float m = y * (-0.193854 + y * (-1.14885 + y * (1.7932 - 0.95943 * y * y))) / (0.046391 + y);
    float o = y * (0.000654023 + (-0.0207818 + 0.119681 * y) * y) / (1.26264 + y * (-1.92021 + y));
    float d = (x - m) / s;
    return exp(-0.5 * d * d) / (s * sqrt(2.0 * PI)) + o;
}
public float2 fuzz_ltc(float x, float y) {
    float a = (2.58126 * x + 0.813703 * y) * y / (1.0 + 0.310327 * x * x + 2.60994 * x * y);
    float b = sqrt(1.0 - x) * (y - 1.0) * y * y * y / (0.0000254053 + 1.71228 * x - 1.71506 * x * y + 1.34174 * y * y);
    return float2(a, b);
}

// The layers of a point over its base: fuzz over a coat over the base, each
// reflecting its own lobe and leaving the rest of the light to the one under
// it (albedo scaling, which keeps the energy whatever the light). What a
// layer takes depends on the view alone, but the transmission of the coat
// towards a light: direct and indirect light compose the same way.
// metallic: of the base, which the darkening of the coat depends on.
public void shading_layers(inout Shading s, Material_Layers layers, float metallic) {
    s.layers = layers.bits;
    if ((layers.bits & MATERIAL_LAYER_UNLIT) != 0u) {
        s.diffuse = mhalf3(0.0);
        s.f0 = mhalf3(0.0);
        s.f90 = mhalf3(0.0);
        s.glossy = false;
        s.dfg = mhalf2(0.0);
        s.energy = mhalf3(1.0);
        return;
    }
    if ((layers.bits & MATERIAL_LAYER_HAIR) != 0u) {
        s.tangent = mhalf3(layers.tangent);
        s.hair_scatter = mhalf(layers.hair_scatter);
        s.hair_backlit = mhalf(layers.hair_backlit);
        s.glossy = false;
        s.dfg = mhalf2(0.0);
        return;
    }
    if ((layers.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        s.f0 = mhalf3(0.0);
        s.f90 = mhalf3(0.0);
        s.glossy = false;
        s.dfg = mhalf2(0.0);
        s.energy = mhalf3(1.0);
        s.softness = mhalf(saturate(layers.stylized_softness));
        s.shade = mhalf3(saturate(layers.stylized_shade));
        return;
    }
    if ((layers.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u && layers.diffuse_transmission > 0.0) {
        // Of the light the dielectric base scatters, the weight leaves through
        // the other side of a thin surface filtered by the color, and the rest
        // is reflected (KHR_materials_diffuse_transmission): light from there
        // crosses the specular interface as the diffuse lobe does.
        float weight = saturate(layers.diffuse_transmission);
        s.transmit = mhalf3(weight * saturate(layers.diffuse_transmission_color) * (1.0 - metallic));
        s.diffuse *= mhalf(1.0 - weight);
    } else {
        s.layers &= ~MATERIAL_LAYER_DIFFUSE_TRANSMISSION;
    }
    if ((layers.bits & MATERIAL_LAYER_ANISOTROPY) != 0u && s.glossy && layers.anisotropy > 0.0) {
        // OpenPBR: the mean square of the two alphas is that of the lobe.
        float a = saturate(layers.anisotropy);
        s.tangent = mhalf3(normalize(layers.tangent - s.normal * dot(s.normal, layers.tangent)));
        s.bitangent = cross(s.normal, s.tangent);
        s.alpha_t = s.alpha * sqrt(2.0 / (1.0 + (1.0 - a) * (1.0 - a)));
        s.alpha_b = max((1.0 - a) * s.alpha_t, 1e-4);
        // The lobe the view sees is as wide as its alphas along the view:
        // its albedo is that of an even lobe of that width.
        float2 across = float2(dot(s.view, s.tangent), dot(s.view, s.bitangent));
        float spread = dot(across, across);
        float roughness = s.roughness;
        if (spread > 1e-8) {
            float rough2 = s.roughness * s.roughness;
            float t = rough2 * s.alpha_t / s.alpha, b = rough2 * s.alpha_b / s.alpha;
            roughness = sqrt(sqrt((t * t * across.x * across.x + b * b * across.y * across.y) / spread));
        }
        s.dfg = mhalf2(dfg_lookup(s.nov, saturate(roughness)));
        s.energy = mhalf3(1.0 + s.f0 * (1.0 / max(s.dfg.x + s.dfg.y, 1e-3) - 1.0));
        // The light around it comes from a reflection bent towards the
        // direction it stretches along (Revie 2011, as in Filament).
        float3 grooves = cross(s.bitangent, s.view);
        float3 bent = normalize(lerp(s.normal, cross(grooves, s.bitangent), a * saturate(5.0 * s.roughness)));
        s.mirror = mhalf3(reflect(-s.view, bent));
    } else {
        s.layers &= ~MATERIAL_LAYER_ANISOTROPY;
    }
    if ((layers.bits & MATERIAL_LAYER_COAT) != 0u && layers.coat > 0.0) {
        s.coat = mhalf(saturate(layers.coat));
        s.coat_normal = mhalf3(layers.coat_normal);
        s.coat_roughness = mhalf(clamp(layers.coat_roughness, MIN_ROUGHNESS, 1.0));
        float lobe = max(s.coat_roughness, MIN_DIRECT_ROUGHNESS);
        s.coat_alpha = lobe * lobe;
        s.coat_nov = mhalf(max(dot(s.coat_normal, s.view), 1e-4));
        s.coat_eta = max(layers.coat_ior, 1.0 + 1e-3);
        float ratio = (s.coat_eta - 1.0) / (s.coat_eta + 1.0);
        s.coat_f0 = mhalf(ratio * ratio);
        s.coat_dfg = mhalf2(dfg_lookup(s.coat_nov, s.coat_roughness));
        s.coat_energy = mhalf(1.0 + s.coat_f0 * (1.0 / max(s.coat_dfg.x + s.coat_dfg.y, 1e-3) - 1.0));
        s.coat_mirror = reflect(-s.view, s.coat_normal);
        s.coat_color = mhalf3(saturate(layers.coat_color));
        float albedo = (s.coat_f0 * s.coat_dfg.x + s.coat_dfg.y) * s.coat_energy;
        // Darkening (OpenPBR): light the base sends up is partly reflected
        // back down by the inside of the coat, and the base takes some of it
        // again. Of a base of normal-incidence albedo E, (1 - K) / (1 - E K)
        // gets out, K the internal reflectance of the coat: that of a smooth
        // interface for a smooth base, of light from everywhere for a rough
        // one (a diffuse base is rough).
        float3 base_albedo = s.f0 + s.diffuse * diffuse_remaining(s.f0);
        float rough_base = lerp(lerp(1.0, s.roughness, saturate(max(s.f0.r, max(s.f0.g, s.f0.b)))), s.roughness, metallic);
        float smooth_k = s.coat_f0 + (1.0 - s.coat_f0) * pow(1.0 - s.coat_nov, 5.0);
        float rough_k = 1.0 - (1.0 - dielectric_internal_albedo(s.coat_eta)) / (s.coat_eta * s.coat_eta);
        float k = lerp(smooth_k, saturate(rough_k), rough_base);
        float3 darkening = (1.0 - k) / max(1.0 - base_albedo * k, float3(1e-4));
        s.below_coat = mhalf3(s.coat * (1.0 - albedo) * darkening * coat_transmission(s.coat_color, s.coat_nov, s.coat_eta));
        // The mean of 1 / mu inside the coat over light from everywhere, by
        // the cosine: 2 eta^2 (1 - sqrt(1 - 1 / eta^2)).
        float path = 2.0 * s.coat_eta * s.coat_eta * (1.0 - sqrt(1.0 - 1.0 / (s.coat_eta * s.coat_eta)));
        s.coat_through = mhalf3(pow(max(s.coat_color, float3(1e-4)), float3(0.5 * path)));
    } else {
        s.layers &= ~MATERIAL_LAYER_COAT;
    }
    if ((layers.bits & MATERIAL_LAYER_FUZZ) != 0u && layers.fuzz > 0.0) {
        // Fibers on what is under them: the coat where it covers.
        s.fuzz_normal = s.coat > 0.0 ? normalize(lerp(s.normal, s.coat_normal, s.coat)) : s.normal;
        float mu = clamp(dot(s.fuzz_normal, s.view), 1e-4, 1.0);
        float roughness = clamp(layers.fuzz_roughness, 0.01, 1.0);
        float albedo = saturate(fuzz_albedo(mu, roughness));
        s.fuzz = mhalf(saturate(layers.fuzz) * albedo);
        s.fuzz_color = mhalf3(s.fuzz * saturate(layers.fuzz_color));
        s.fuzz_ltc = fuzz_ltc(mu, roughness);
        float3 x = s.view - s.fuzz_normal * mu;
        float3 y_axis;
        if (dot(x, x) > 1e-10) s.fuzz_x = mhalf3(normalize(x));
        else {float3 x_axis; make_basis(s.fuzz_normal, x_axis, y_axis); s.fuzz_x = mhalf3(x_axis);}
    } else {
        s.layers &= ~MATERIAL_LAYER_FUZZ;
    }
    // What the base lets through reaches the viewer under its specular lobe,
    // the coat and the fuzz.
    if ((s.layers & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
        s.transmit *= mhalf(base_diffuse_share(s));
        if (s.coat > 0.0) s.transmit *= mhalf3((1.0 - s.coat) + s.below_coat * s.coat_through);
        if (s.fuzz > 0.0) s.transmit *= mhalf(1.0 - s.fuzz);
    }
}

// A subsurface (OpenPBR) spreads under the surface a share of the light its
// base scatters: the passes that light the image give the point the rest
// (its diffuse reflectance times 1 - the share), and the subsurface pass
// spreads around it the light a white Lambert reflector there takes
// (shading_lambert), which each point then reflects by its diffuse
// reflectance and what the layers over it leave (subsurface_kept).
public Shading shading_lambert(Shading s) {
    Shading lambert = shading_diffuse(s.position, s.normal, float3(1.0));
    lambert.view = s.view;
    lambert.nov = s.nov;
    lambert.across = s.across;
    lambert.footprint = s.footprint;
    return lambert;
}
// What the specular lobe of the base, the coat and the fuzz leave at the view
// of the diffuse light of the base, light from everywhere alike.
public float3 subsurface_kept(Shading s) {
    float3 kept = float3(s.glossy ? base_diffuse_share(s) : 1.0);
    if (s.coat > 0.0) kept *= (1.0 - s.coat) + s.below_coat * s.coat_through;
    if (s.fuzz > 0.0) kept *= 1.0 - s.fuzz;
    return kept;
}

// Integrating max(cosine + width, 0) over the sphere gives pi * (1 + width)^2.
public float3 subsurface_cosine(Shading s, float cosine) {
    float3 width = float3(s.wrap.xyz);
    float3 inv = rcp(1.0 + width);
    return lerp(float3(max(cosine, 0.0)), max(cosine + width, 0.0) * inv * inv, float(s.wrap.w));
}

// Energy-bounded wrapped cosine and forward-scattering lobe for thin-surface
// transmission (Lambert-normalized units: the GGX distribution is multiplied
// by pi). Wrap 0.5 keeps the spherical integral equal to Lambert's while
// allowing upward-facing foliage and grass normals to transmit low-angle light.
public static const float TRANSMISSION_WRAP = 0.5;
public static const float TRANSMISSION_SCATTER_A2 = 0.36;

public float transmission_wrap(float3 normal, float3 light) {
    float inv = 1.0 / (1.0 + TRANSMISSION_WRAP);
    return saturate((-dot(normal, light) + TRANSMISSION_WRAP) * (inv * inv));
}

public float transmission_scatter(float3 view, float3 light) {
    float c = saturate(-dot(view, light));
    float d = (c * TRANSMISSION_SCATTER_A2 - c) * c + 1.0;
    return TRANSMISSION_SCATTER_A2 / (d * d);
}

// Radiance transmitted towards s.view per unit of Lambert-normalized light
// irradiance (without the surface cosine) from unit direction `light`.
public float3 shading_transmission(Shading s, float3 light) {
    return s.transmit * (transmission_wrap(s.normal, light) * transmission_scatter(s.view, light));
}

// The other side of a thin surface as the lights there see it: keeps s.view
// and marks transmission so shading_response applies wrapped diffuse and
// forward scattering.
public Shading shading_back(Shading s) {
    Shading back = shading_diffuse(s.position, -s.normal, s.transmit);
    back.view = s.view;
    back.transmission = true;
    back.across = s.across;
    back.footprint = s.footprint;
    return back;
}
public bool shading_transmits(Shading s) { return max(s.transmit.r, max(s.transmit.g, s.transmit.b)) > 0.0; }

// What the fuzz reflects towards the viewer of light from `light` (unit), per
// unit of its Lambert-normalized irradiance: the LTC lobe carried back to a
// clamped cosine. It keeps the horizon, so over the hemisphere it adds up to
// the albedo the fit gives.
public float3 fuzz_response(Shading s, float3 light) {
    float3 y_axis = cross(s.fuzz_normal, s.fuzz_x);
    float3 w = float3(dot(light, s.fuzz_x), dot(light, y_axis), dot(light, s.fuzz_normal));
    if (w.z <= 0.0) return float3(0.0);
    float3 back = float3(s.fuzz_ltc.x * w.x + s.fuzz_ltc.y * w.z, s.fuzz_ltc.x * w.y, w.z);
    float jacobian = s.fuzz_ltc.x / dot(back, back);
    return s.fuzz_color * (jacobian * jacobian);
}

// The GGX lobe of the base stretched along its tangent: its distribution and
// its height-correlated Smith visibility.
public float ggx_anisotropic(Shading s, float3 h, float3 light) {
    float3 hn = float3(dot(h, s.tangent), dot(h, s.bitangent), dot(h, s.normal));
    float a2 = s.alpha_t * s.alpha_b;
    float3 stretched = float3(s.alpha_b * hn.x, s.alpha_t * hn.y, a2 * hn.z);
    float w2 = a2 / dot(stretched, stretched);
    float distribution = a2 * w2 * w2 / PI;
    float nol = saturate(dot(s.normal, light));
    float3 v = float3(s.alpha_t * dot(s.view, s.tangent), s.alpha_b * dot(s.view, s.bitangent), s.nov);
    float3 l = float3(s.alpha_t * dot(light, s.tangent), s.alpha_b * dot(light, s.bitangent), nol);
    float visibility = 0.5 / max(nol * length(v) + s.nov * length(l), 1e-5);
    return distribution * visibility;
}

// Where the highlight of a specular lobe comes from for one light, what of
// its energy it keeps there and the color of the light there over the
// color its diffuse light took (a rectangle with an image). For a rectangle
// lit through the transformed cosine of the lobe (ltc_rect), `area` is what
// of the albedo of the lobe its light reflects per unit of its irradiance,
// in place of the lobe at towards; below 0, none.
public struct Highlight {
    public float3 towards;
    public float keep;
    public float3 tint;
    public float area;
};
public Highlight highlight_at(float3 towards) {
    Highlight h;
    h.towards = towards;
    h.keep = 1.0;
    h.tint = float3(1.0);
    h.area = -1.0;
    return h;
}

// The point of a sphere of light at `center`, from the shading point, nearest
// the mirror direction of a lobe: where its highlight comes from (Karis 2013).
public float3 sphere_highlight(float3 mirror, float3 center, float radius) {
    float3 across = dot(center, mirror) * mirror - center;
    return normalize(center + across * saturate(radius / max(length(across), 1e-6)));
}

// What of its energy the highlight of a lobe of `alpha` keeps when a light of
// `size` widens it at `distance`: the lobe of a sphere widens in two
// directions, that of a segment in one (the square root of this).
public float highlight_keep(float alpha, float size, float distance) {
    float wide = alpha / saturate(alpha + 0.5 * size / distance);
    return wide * wide;
}

// The highlights of the lobes of a point for a sphere of light at `center`.
public void sphere_highlights(Shading s, float3 center, float radius, out Highlight base, out Highlight coat) {
    float distance = length(center);
    base = highlight_at(sphere_highlight(s.mirror, center, radius));
    base.keep = highlight_keep(s.alpha, radius, distance);
    coat = base;
    if (s.coat > 0.0) {
        coat.towards = sphere_highlight(s.coat_mirror, center, radius);
        coat.keep = highlight_keep(s.coat_alpha, radius, distance);
    }
}

// What the lobe of the coat reflects of light that comes evenly from around
// it, its weight included.
public float3 coat_reflectance(Shading s) { return float3(s.coat * (s.coat_f0 * s.coat_dfg.x + s.coat_dfg.y) * s.coat_energy); }

// A strand sees emitters on both sides. Its projected width replaces the
// surface cosine, leaving the geometric normal intact for probes and bias.
public float3 light_normal(Shading s) {
    return (s.layers & MATERIAL_LAYER_HAIR) != 0u ? float3(0.0) : float3(s.normal);
}

public float light_cosine(Shading s, float3 direction) {
    return (s.layers & MATERIAL_LAYER_HAIR) != 0u ? 1.0 : saturate(dot(s.normal, direction));
}

public float3 hair_albedo(Shading s) {
    float3 pigment = saturate(float3(s.diffuse));
    return lerp(pigment, sqrt(pigment), float(s.hair_scatter));
}

// Gaussian in the sum of longitudinal sines. Convolve the emitter's
// projected disc (variance r²/4) without changing the integrated energy.
float hair_m(float x, float width, float radius) {
    float variance = max(width * width + 0.25 * radius * radius, 0.0004);
    return 0.39894228 * rsqrt(variance) * exp(-0.5 * x * x / variance);
}

// Marschner reflection, transmission and internal reflection with Karis'
// real-time azimuthal fits. Directions point away from the strand.
void hair_lobes(Shading s, float3 light, float radius, out float3 fill, out float3 single) {
    float3 t = float3(s.tangent), v = float3(s.view);
    float lv = clamp(dot(light, v), -1.0, 1.0);
    float l = clamp(dot(t, light), -1.0, 1.0);
    float e = clamp(dot(t, v), -1.0, 1.0);
    float cl = sqrt(saturate(1.0 - l*l)), ce = sqrt(saturate(1.0 - e*e));
    float phi = clamp((lv - l*e) / max(cl*ce, 1e-4), -1.0, 1.0);
    float halfPhi = sqrt(0.5 + 0.5 * phi);
    float cosD = sqrt(max(0.5 + 0.5 * (cl*ce + l*e), 0.01));
    float eta = 1.19 / cosD + 0.36 * cosD;
    float width = s.alpha;
    float sum = l + e;
    const float shift = -0.05;
    float mr = hair_m(sum - 2.0 * shift * ce * halfPhi, max(0.72 * width, 0.035), min(radius, 0.22));
    float mtt = hair_m(sum + shift, 0.5 * width, radius);
    float mtrt = hair_m(sum + 4.0 * shift, 2.0 * width, radius);

    float fr = fresnel_dielectric(sqrt(0.5 + 0.5 * lv), 1.55);
    float r = mr * (0.25 * halfPhi) * fr * (2.6 * float(s.f90.x));
    float h = halfPhi * (1.0 + (0.6 - 0.8 * phi) / eta);
    float ft = fresnel_dielectric(cosD * sqrt(saturate(1.0 - h*h)), 1.55);
    float path = 2.0 * sqrt(saturate(1.0 - h*h / (eta*eta))) / cosD;
    float3 pigment = clamp(float3(s.diffuse), 1e-5, 1.0);
    // Invert the cards' exp(-sqrt(absorption) * scale) pigment fit.
    float3 root = log(pigment) / 5.969;
    float3 tt = mtt * exp(-3.65 * phi - 3.98) * (1.0-ft)*(1.0-ft)
              * exp(-path * root * root) * float(s.hair_backlit);
    float fi = fresnel_dielectric(0.5 * cosD, 1.55);
    float3 trt = mtrt * exp(17.0 * phi - 16.78) * (1.0-fi)*(1.0-fi)*fi
               * pow(pigment, 0.8 / cosD);
    single = PI * cl * (r + tt + trt);

    // Approximate inter-fiber scattering with a wrapped radial cosine and
    // Kajiya-Kay projected width. The longer path retains the pigment tint.
    float wrap = saturate(0.5 * (1.0 + phi));
    fill = sqrt(pigment) * float(s.hair_scatter) * cl * (0.25 + 0.25 * wrap);
}

// What a stylized point takes of a light from `light` (unit) over what Lambert
// does, whose cosine is part of the irradiance: it rises across the cosine
// from 0 to its softness, and past it the point is lit whole. A softness of 1
// is Lambert's; toward 0, a hard edge.
public float stylized_terminator(Shading s, float3 light) {
    float cosine = dot(s.normal, light);
    if (!(cosine > 0.0)) return 0.0;
    return saturate(cosine / max(s.softness, 1e-3)) / cosine;
}

// The diffuse and the specular radiance a point sends towards its viewer
// per unit of Lambert-normalized irradiance from `light` (unit, towards the
// center of the light): its specular lobes take theirs from where their
// highlights are. The fuzz, a wide lobe, is part of the diffuse one. A
// stylized point has its diffuse lobe alone, across its terminator. AREA
// compiles the lobes lit through `area` (ltc_rect) in, for the stages that
// light rectangles so; the others leave it false and keep the lobe alone.
public void shading_lobes<let AREA : bool>(Shading s, float3 light, Highlight base, Highlight coat,
        out float3 diffuse, out float3 specular, float angularRadius = 0.0) {
    diffuse = s.diffuse;
    specular = float3(0.0);
    if ((s.layers & MATERIAL_LAYER_HAIR) != 0u) {
        hair_lobes(s, light, angularRadius, diffuse, specular);
        return;
    }
    if (s.transmission) {
        float cosine = dot(s.normal, light);
        float wrap = transmission_wrap(-s.normal, light);
        diffuse *= (cosine > 0.0 ? min(wrap / max(cosine, 1e-3), 4.0) : 0.0) * transmission_scatter(s.view, light);
        return;
    }
    if ((s.layers & MATERIAL_LAYER_STYLIZED) != 0u) {
        diffuse *= stylized_terminator(s, light);
        return;
    }
    if (s.wrap.w > 0.0) {
        // Irradiance already integrates the clipped emitter. Estimate the cosine
        // of its lit part by the midpoint of the visible cosine interval. Dividing
        // by the centre cosine would jump at zero while half the light is visible.
        float cosine = dot(s.normal, light);
        cosine = max(cosine, 0.5 * (cosine + angularRadius));
        if (cosine > 0.0) {
            float3 gain = subsurface_cosine(s, cosine) / cosine;
            diffuse *= angularRadius > 0.0 ? min(gain, 4.0) : gain;
        }
    }
    if (s.glossy) {
        diffuse *= base_diffuse_share(s);
        float3 h = normalize(base.towards + s.view);
        float nol = saturate(dot(s.normal, base.towards));
        float3 fresnel = shading_fresnel(s, saturate(dot(s.view, h)));
        float lobe = (s.layers & MATERIAL_LAYER_ANISOTROPY) != 0u ? ggx_anisotropic(s, h, base.towards) : ggx_distribution(s.normal, h, s.alpha) * ggx_visibility(nol, s.nov, s.alpha);
        specular = (AREA && base.area >= 0.0 ? environment_reflectance(s) * base.area : fresnel * (lobe * base.keep * PI) * s.energy) * base.tint;
    }
    if (s.layers == 0u) return;
    if (s.coat > 0.0) {
        float3 below = (1.0 - s.coat) + s.below_coat * coat_transmission(s.coat_color, saturate(dot(s.coat_normal, light)), s.coat_eta);
        diffuse *= below;
        specular *= below;
        float3 h = normalize(coat.towards + s.view);
        float nol = saturate(dot(s.coat_normal, coat.towards));
        float fresnel = s.coat_f0 + (1.0 - s.coat_f0) * pow(1.0 - saturate(dot(s.view, h)), 5.0);
        float lobe = ggx_distribution(s.coat_normal, h, s.coat_alpha) * ggx_visibility(nol, s.coat_nov, s.coat_alpha);
        specular += coat.tint * (AREA && coat.area >= 0.0 ? coat_reflectance(s) * coat.area : float3(s.coat * fresnel * lobe * coat.keep * PI * s.coat_energy));
    }
    if (s.fuzz > 0.0) {
        diffuse = diffuse * (1.0 - s.fuzz) + fuzz_response(s, light);
        specular *= 1.0 - s.fuzz;
    }
}

// Radiance leaving towards s.view per unit of Lambert-normalized irradiance
// from a sphere of light of `radius` whose center lies `distance` along the
// unit `light` (the cosine is part of the irradiance); a radius of zero is a
// direction alone. The highlight of a sphere is that of its point nearest the
// mirror direction, with the lobe widened by its size and lowered to keep its
// energy (Karis 2013).
public float3 shading_response(Shading s, float3 light, float distance = 0.0, float radius = 0.0) {
    if (s.medium) return float3(media_phase(dot(-s.view, light), s.anisotropy));
    if (s.transmission) {
        float cosine = dot(s.normal, light);
        float wrap = transmission_wrap(-s.normal, light);
        return s.diffuse * ((cosine > 0.0 ? min(wrap / max(cosine, 1e-3), 4.0) : 0.0) * transmission_scatter(s.view, light));
    }
    if (!s.glossy && s.layers == 0u) return s.diffuse;
    Highlight base = highlight_at(light), coat = highlight_at(light);
    if (radius > 0.0 && distance > 0.0) sphere_highlights(s, light * distance, radius, base, coat);
    float3 diffuse, specular;
    float angularRadius = s.wrap.w > 0.0 || (s.layers & MATERIAL_LAYER_HAIR) != 0u ? saturate(radius / max(distance, 1e-6)) : 0.0;
    shading_lobes<false>(s, light, base, coat, diffuse, specular, angularRadius);
    return diffuse + specular;
}

// Where the light a lobe reflects mostly comes from: the mirror direction,
// leaning towards the normal as the lobe widens.
public float3 dominant_direction(Shading s) { return normalize(lerp(s.mirror, s.normal, s.roughness * s.roughness)); }
public float3 coat_dominant_direction(Shading s) { return normalize(lerp(s.coat_mirror, s.coat_normal, s.coat_roughness * s.coat_roughness)); }

// What the ambient occlusion of a material leaves of the light around a
// specular lobe (Lagarde and de Rousiers 2014): a smooth lobe seen face on
// gathers from less of the hemisphere than the diffuse one, and keeps more.
public float specular_occlusion(float nov, float roughness, float occlusion) {
    float alpha = roughness * roughness;
    return saturate(pow(nov + occlusion, exp2(-16.0 * alpha - 1.0)) - 1.0 + occlusion);
}

// What of the whole sphere, over 2 pi, two spherical caps of cosines a and b
// share with their axes at cosine `apart`: all of the narrower while it lies
// within the other, none once they part, smoothly between (Oat and Sander
// 2006, as Jimenez et al. 2016 take it).
public float caps_overlap(float a, float b, float apart) {
    float r1 = acos(saturate(a)), r2 = acos(saturate(b)), d = acos(clamp(apart, -1.0, 1.0));
    float delta = abs(r1 - r2);
    float inner = 1.0 - max(a, b);
    if (d <= delta) return inner;
    if (d >= r1 + r2) return 0.0;
    float x = 1.0 - saturate((d - delta) / (r1 + r2 - delta));
    return x * x * (3.0 - 2.0 * x) * inner;
}

// What the light around a specular lobe of a perceptual roughness, about
// `reflected`, keeps where what stands near leaves open only a cone about
// `bent`, as wide as its cosine-weighted `visibility` says: the share of the
// cone of the lobe within it, over its share within the hemisphere of
// `normal`, so that what nothing hides keeps it whole (the cones of Jimenez
// et al. 2016).
public float specular_cone_occlusion(float3 normal, float3 bent, float visibility, float3 reflected, float roughness) {
    float lobe = exp2(-3.321928 * roughness * roughness);
    float open = caps_overlap(0.0, lobe, dot(normal, reflected));
    if (!(open > 0.0)) return 1.0;
    return saturate(caps_overlap(sqrt(saturate(1.0 - visibility)), lobe, dot(bent, reflected)) / open);
}

// What a point reflects of light that comes evenly from around it as its
// specular lobes (the base and the coat), roughly.
public float3 specular_albedo(Shading s) {
    float3 albedo = environment_reflectance(s);
    if (s.coat > 0.0) albedo = albedo * ((1.0 - s.coat) + s.below_coat * s.coat_through) + coat_reflectance(s);
    return s.fuzz > 0.0 ? albedo * (1.0 - s.fuzz) : albedo;
}

// What the layers over the base leave of light that comes from under the base
// and crosses them once towards the viewer, as light through glass does: the
// coat lets through what it does not reflect at the view, by its color, and
// the fuzz what it does not take. The base under it does not send any of it
// back up again, so the coat does not darken it.
public float3 shading_through(Shading s) {
    float3 through = float3(1.0);
    if (s.coat > 0.0) {
        float albedo = (s.coat_f0 * s.coat_dfg.x + s.coat_dfg.y) * s.coat_energy;
        through = (1.0 - s.coat) + s.coat * (1.0 - albedo) * coat_transmission(s.coat_color, s.coat_nov, s.coat_eta);
    }
    return s.fuzz > 0.0 ? through * (1.0 - s.fuzz) : through;
}

// The light that reaches a point from around it, as a pass finds it.
public struct Indirect {
    public float3 irradiance;    // around the normal, in the units of the irradiance of a light
    public float3 radiance;      // around dominant_direction, from what holds the light around (the probes, the sky)
    public float3 coat_radiance; // the same around coat_dominant_direction
    public float occlusion;      // the ambient occlusion of the material
    public float3 back_irradiance; // around the opposite of the normal, for what a thin surface lets through (Shading.transmit)
};

public Indirect indirect_make(float3 irradiance, float3 radiance, float occlusion) {
    Indirect light;
    light.irradiance = irradiance;
    light.radiance = radiance;
    light.coat_radiance = radiance;
    light.occlusion = occlusion;
    light.back_irradiance = float3(0.0);
    return light;
}

// What the ambient occlusion of a material leaves of the light around it,
// with the light that bounces within the crevice: a bright surface lights its
// own crevices, a dark one keeps them as dark as the occlusion says (the fit
// of Jimenez et al. 2016, "Practical Real-Time Strategies for Accurate
// Indirect Occlusion").
public float3 occlusion_bounced(float3 albedo, float occlusion) {
    float3 a = 2.0404 * albedo - 0.3324;
    float3 b = -4.7951 * albedo + 0.6417;
    float3 c = 2.7552 * albedo + 0.6903;
    return max(float3(occlusion), ((occlusion * a + b) * occlusion + c) * occlusion);
}

// What a point sends towards its viewer of the light around it: its diffuse
// lobe reflects the irradiance, with what its specular lobe leaves it
// (base_diffuse_share, as for each light) and the ambient occlusion with its bounces; its specular lobe, the radiance around its dominant
// direction, with the specular occlusion. The layers over the base take
// their share as they do of each light (shading_lobes), the coat the mean
// of its transmission towards the light around. A stylized point takes it by
// its shade.
public float3 indirect_compose(Shading s, Indirect light) {
    if ((s.layers & MATERIAL_LAYER_HAIR) != 0u) {
        float3 albedo = hair_albedo(s);
        return albedo * light.irradiance * occlusion_bounced(albedo, light.occlusion);
    }
    float3 reflectance = environment_reflectance(s);
    float3 diffuse = s.diffuse * base_diffuse_share(s) * light.irradiance * occlusion_bounced(s.diffuse, light.occlusion);
    float3 color = diffuse + reflectance * light.radiance * specular_occlusion(s.nov, s.roughness, light.occlusion);
    if (s.layers == 0u) return color;
    if ((s.layers & MATERIAL_LAYER_STYLIZED) != 0u) return color * s.shade;
    if (s.coat > 0.0) {
        color = color * ((1.0 - s.coat) + s.below_coat * s.coat_through) + coat_reflectance(s) * light.coat_radiance * specular_occlusion(s.coat_nov, s.coat_roughness, light.occlusion);
    }
    if (s.fuzz > 0.0) color = color * (1.0 - s.fuzz) + s.fuzz_color * light.irradiance * light.occlusion;
    return color + s.transmit * light.back_irradiance * light.occlusion;
}
