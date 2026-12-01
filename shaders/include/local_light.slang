// What a local light gives a place with nothing in its way. Lighting terms are
// "Lambert-normalized": the irradiance D of a light is its intensity times the
// cosine over the square of the distance, and a surface sends D *
// shading_response towards the viewer (D * albedo for a diffuse one).
#ifndef MIRAI_LOCAL_LIGHT_SLANG
#define MIRAI_LOCAL_LIGHT_SLANG
#include "scene.slang"

// The irradiance a sphere of light of unit intensity gives a surface, with
// its center `distance` away towards a direction at `cosine` of the normal:
// the cosine over the square of the distance while all of it is above the
// horizon, and what of it is as it sets (Snyder 1996, in the form of Lagarde
// and de Rousiers 2014). Inside the sphere, the light of its surface. No
// light or group of them is narrower than LIGHT_RADIUS_MIN.
float sphere_irradiance(float cosine, float distance, float r) {
    float d2 = max(distance * distance, r * r);
    float sin2 = r * r / d2;
    if (cosine * cosine > sin2) return max(cosine, 0.0) / d2;
    float sine = sqrt(max(1.0 - cosine * cosine, 1e-8));
    float x = sqrt(max(1.0 / sin2 - 1.0, 1e-8));
    float y = clamp(-x * cosine / sine, -1.0, 1.0);
    float s = sine * sqrt(1.0 - y * y);
    float seen = (cosine * acos(y) - x * s) * sin2 + atan(s / x);
    return max(seen, 0.0) / (PI * r * r);
}

// Smooth window so a light's influence ends exactly at its range.
float light_window(float distance, float range) {
    float r = max(distance, 0.0) / max(range, 0.001);
    float r2 = r * r;
    float x = saturate(1.0 - r2 * r2);
    return x * x;
}

// A local light is a sphere, a capsule (a sphere drawn along a segment:
// size.y is half of it, along axis) or a rectangle that glows on the side its
// direction_cone faces (size.y and size.z half its width, along axis, and
// height). Its intensity is what it gives a point far along its axis.
bool light_is_rect(Light light) { return light.direction_cone.w < 0.5 * (LIGHT_POINT + LIGHT_RECT); }
bool light_is_capsule(Light light) { return !light_is_rect(light) && light.size.y > 0.0; }

// The radius of the sphere around its center that holds a light.
float light_extent(Light light) {
    if (light_is_rect(light)) return length(light.size.yz);
    return light.size.x + light.size.y;
}

// The irradiance of a rectangle of unit intensity: what of its area the
// surface sees above its horizon, weighed by the cosines of both (the
// integral along the edges of the part above the horizon, as in Arvo 1995),
// over that area. Far away, the cosines over the square of the distance.
float rect_irradiance(Light light, float3 position, float3 normal) {
    float3 facing = light.direction_cone.xyz;
    float3 center = light.position_range.xyz - position;
    float behind = dot(center, facing);
    if (behind >= 0.0) return 0.0;
    float3 width = light.axis.xyz * light.size.y;
    float3 height = cross(facing, light.axis.xyz) * light.size.z;
    float area = 4.0 * light.size.y * light.size.z;
    float distance2 = dot(center, center);
    if (dot(normal, normal) < 0.5) return -behind * rsqrt(distance2) / max(distance2, area);
    if (area < 1e-4 * distance2) return saturate(dot(normal, center) * rsqrt(distance2)) * (-behind * rsqrt(distance2)) / distance2;
    float3 corners[4] = {center - width - height, center + width - height, center + width + height, center - width + height};
    return polygon_projected_angle(corners, normal) / area;
}

// The irradiance of a capsule of unit intensity: that of its segment, cut
// where it goes under the horizon (Picott 1992), with the falloff of a point
// no closer than its radius. A normal of zero, from every side alike.
float capsule_irradiance(Light light, float3 position, float3 normal) {
    float radius = light.size.x;
    float3 center = light.position_range.xyz - position;
    float3 half_segment = light.axis.xyz * light.size.y;
    float3 l0 = center - half_segment;
    float3 l1 = center + half_segment;
    if (dot(normal, normal) < 0.5) return 2.0 / max(length(l0) * length(l1) + dot(l0, l1), 2.0 * radius * radius);
    float above0 = dot(normal, l0);
    float above1 = dot(normal, l1);
    if (above0 < 0.0 && above1 < 0.0) return 0.0;
    if (above0 < 0.0) l0 = l0 + (l1 - l0) * (above0 / (above0 - above1));
    else if (above1 < 0.0) l1 = l1 + (l0 - l1) * (above1 / (above1 - above0));
    float length0 = max(length(l0), radius);
    float length1 = max(length(l1), radius);
    float along = (dot(normal, l0) / length0 + dot(normal, l1) / length1) / max(length0 * length1 + dot(l0, l1), 2.0 * radius * radius);
    return along * length(l1 - l0) / (2.0 * light.size.y);
}

// Where on a rectangle a point of the plane of the rectangle lies, from -1 to 1 across its width and height.
float2 rect_place(Light light, float3 offset) {
    float3 height = cross(light.direction_cone.xyz, light.axis.xyz);
    return float2(dot(offset, light.axis.xyz) / light.size.y, dot(offset, height) / light.size.z);
}

// Whether a light projects a texture (LIGHT_TEXTURE in its image word).
bool light_projects(Light light) { return (asuint(light.size.w) & LIGHT_TEXTURE) != 0u; }

// The bits of size.z of a spot (light_spot_bits of render/scene.odin): the
// right of the texture it projects, octahedral in 12 bits an axis, and in the
// top byte the share of its half-angle it shines whole within.
float3 light_spot_right(Light light) {
    uint bits = asuint(light.size.z);
    return oct_decode(float2(bits & 0xFFFu, (bits >> 12u) & 0xFFFu) * (2.0 / 4095.0) - 1.0);
}
// The cosine of the angle from its axis where a spot starts to fade.
float light_spot_inner(Light light) {
    return cos(acos(clamp(light.direction_cone.w, -1.0, 1.0)) * (float(asuint(light.size.z) >> 24u) / 255.0));
}
// What of a spot falls along a way at that cosine from its axis: whole
// within the cosine inner, none past outer, smoothly between them, and at
// once where they meet (a hard edge).
float spot_fade(float outer, float inner, float along) {
    float t = saturate((along - outer) / max(inner - outer, 1e-7));
    return t * t * (3.0 - 2.0 * t);
}

// The color of a texture of the table at uv, from 0 to 1 across it, blurred
// over `blur` of its width.
float3 light_texture(uint entry, float2 uv, float blur) {
    float2 texels = float2(texture_size(material_textures[mirai_nonuniform(entry)], 0));
    float level = max(log2(max(blur, 1e-6) * max(texels.x, texels.y)), 0.0);
    // The sampler of materials repeats: the edge of the level sampled stays its own.
    float2 shown = max(texels / exp2(ceil(level)), float2(1.0));
    uv = clamp(uv, 0.5 / shown, 1.0 - 0.5 / shown);
    return material_textures[mirai_nonuniform(entry)].SampleLevel(material_sampler, uv, level).rgb;
}

// The color a rectangle shows at a place of it, blurred over `blur` metres of
// it, its image lying across it as across a quad from (0, 1) to (1, 0): the
// texture it projects; or the emission of its material, with its texture,
// over the luminance of the emission without it (the intensity of the light
// gives how bright); or white.
float3 rect_emission(Light light, float2 place, float blur) {
    uint image = asuint(light.size.w);
    if (image == 0u) return float3(1.0);
    float2 uv = 0.5 + 0.5 * float2(place.x, -place.y);
    float spread = blur / (2.0 * max(light.size.y, light.size.z));
    if (light_projects(light)) return light_texture(image & ~LIGHT_TEXTURE, uv, spread);
    Material m = material_row(image);
    float3 emission = m.emission / max(luminance(m.emission), 1e-6);
    if (!material_has(m.textures[MATERIAL_MAP_EMISSION])) return emission;
    return emission * light_texture(m.textures[MATERIAL_MAP_EMISSION], material_map_uv(m, MATERIAL_MAP_EMISSION, uv, uv), spread);
}

// The color a spot that projects a texture sends along `along`, the unit way
// from its center towards a point `distance` away: its texture lies across
// the cone as a slide across the beam of a projector, the circle of the cone
// inscribed in it and its width along the right the light keeps, blurred over
// `footprint` metres there.
float3 spot_texture(Light light, float3 along, float distance, float footprint) {
    float3 forward = light.direction_cone.xyz;
    float3 right = light_spot_right(light);
    right = normalize(right - forward * dot(right, forward));
    float3 up = cross(right, forward);
    float ahead = max(dot(along, forward), 1e-4);
    float cosine = light.direction_cone.w;
    float width = 2.0 * sqrt(max(1.0 - cosine * cosine, 0.0)) / max(cosine, 1e-4);
    float2 place = float2(dot(along, right), dot(along, up)) * (2.0 / (ahead * width));
    return light_texture(asuint(light.size.w) & ~LIGHT_TEXTURE, 0.5 + 0.5 * float2(place.x, -place.y), footprint / max(width * ahead * distance, 1e-6));
}

// The color a diffuse surface gets from a rectangle: what it shows around the
// point of it nearest the surface, blurred over as much of it as the distance
// spreads the light it sends there.
float3 rect_diffuse_color(Light light, float3 position) {
    if (asuint(light.size.w) == 0u) return float3(1.0);
    float3 offset = position - light.position_range.xyz;
    float apart = dot(offset, light.direction_cone.xyz);
    float2 place = clamp(rect_place(light, offset - light.direction_cone.xyz * apart), -1.0, 1.0);
    float3 nearest = light.axis.xyz * (place.x * light.size.y) + cross(light.direction_cone.xyz, light.axis.xyz) * (place.y * light.size.z);
    // Off its edge, more of it, farther, shares the light.
    float away = length(offset - nearest);
    return rect_emission(light, place * saturate(1.0 - 0.25 * (away - abs(apart)) / max(light.size.y, light.size.z)), away + 0.05 * max(light.size.y, light.size.z));
}

// What a light gives a point whose surface has that normal, with nothing in
// its way, and the direction and distance to its center. A normal of zero
// takes the light from every side alike. The color of a light that shows an
// image is that of its image there (rect_diffuse_color, spot_texture),
// blurred over `footprint` metres, the width of the place the point stands
// for (0: as sharp as its texture): every pass that lights with a light takes
// its color here.
float3 light_contribution(Light light, float3 position, float3 normal, out float3 direction, out float distance, float footprint = 0.0) {
    float3 delta = light.position_range.xyz - position;
    distance = length(delta);
    direction = delta / max(distance, 1e-6);
    if (distance >= light.position_range.w) return float3(0.0);
    if (light_is_rect(light)) {
        float shape = rect_irradiance(light, position, normal);
        if (!(shape > 0.0)) return float3(0.0);
        return light.color_intensity.rgb * rect_diffuse_color(light, position) * (light.color_intensity.w * shape * light_window(distance, light.position_range.w));
    }
    float cone = 1.0;
    float3 color = light.color_intensity.rgb;
    if (light.direction_cone.w > -1.5) {
        cone = spot_fade(light.direction_cone.w, light_spot_inner(light), dot(-direction, light.direction_cone.xyz));
        if (cone <= 0.0) return float3(0.0);
        if (light_projects(light)) color *= spot_texture(light, -direction, distance, footprint);
    }
    if (light_is_capsule(light)) return color * (light.color_intensity.w * cone * capsule_irradiance(light, position, normal) * light_window(distance, light.position_range.w));
    float cosine = dot(normal, normal) > 0.5 ? dot(normal, direction) : 1.0;
    return color * (light.color_intensity.w * cone * sphere_irradiance(cosine, distance, light.size.x) * light_window(distance, light.position_range.w));
}

// The unshadowed radiance a light sends from the point towards its viewer:
// its irradiance by the response of the surface, whose highlights come from
// the point of the light nearest the mirror direction of each lobe (Karis
// 2013): of the disc of a sphere, the segment of a capsule widened by its
// radius, or the rectangle, whose texture colors a highlight where it comes
// from.
float3 light_radiance(Light light, Shading s, out float3 direction, out float distance) {
    float3 diffuse, specular;
    light_lobes(light, s, diffuse, specular, direction, distance);
    return diffuse + specular;
}

// light_radiance in the share of each lobe: what the diffuse responses send
// and what the specular ones do.
void light_lobes(Light light, Shading s, out float3 diffuse, out float3 specular, out float3 direction, out float distance) {
    float3 irradiance = light_contribution(light, s.position, s.normal, direction, distance, shading_footprint(s));
    light_lobes_of(light, s, irradiance, direction, distance, diffuse, specular);
}
// The same from what light_contribution gave the point: the irradiance, the
// direction and the distance.
void light_lobes_of(Light light, Shading s, float3 irradiance, float3 direction, float distance, out float3 diffuse, out float3 specular) {
    diffuse = float3(0.0);
    specular = float3(0.0);
    if (!(luminance(irradiance) > 0.0)) return;
    if (s.medium || (s.layers & MATERIAL_LAYER_STYLIZED) != 0u || (!s.glossy && s.layers == 0u)) {
        diffuse = irradiance * shading_response(s, direction);
        return;
    }
    Highlight base = highlight_at(direction), coat = highlight_at(direction);
    if (light_is_rect(light) || light_is_capsule(light)) {
        base = light_highlight(light, s.position, s.mirror, s.alpha, distance);
        if (s.coat > 0.0) coat = light_highlight(light, s.position, s.coat_mirror, s.coat_alpha, distance);
    } else if (distance > 0.0) {
        sphere_highlights(s, direction * distance, light.size.x, base, coat);
    }
    float3 d, sp;
    shading_lobes(s, direction, base, coat, d, sp);
    diffuse = irradiance * d;
    specular = irradiance * sp;
}
void light_lobes(Light light, Shading s, out float3 diffuse, out float3 specular) {
    float3 direction;
    float distance;
    light_lobes(light, s, diffuse, specular, direction, distance);
}

// Where the highlight of a lobe (its mirror direction and alpha) comes from
// on a capsule or a rectangle, from the point at `position`: the direction
// (unit), what of its energy it keeps, and for a rectangle with an image,
// the color of the image there over the color its diffuse light took.
Highlight light_highlight(Light light, float3 position, float3 mirror, float alpha, float distance) {
    Highlight h = highlight_at(float3(0.0, 1.0, 0.0));
    float3 center = light.position_range.xyz - position;
    if (light_is_rect(light)) {
        float3 facing = light.direction_cone.xyz;
        float into = dot(mirror, facing);
        float3 on_plane = into < -1e-4 ? mirror * (dot(center, facing) / into) : mirror * distance;
        on_plane -= facing * dot(on_plane - center, facing);
        float2 place = clamp(rect_place(light, on_plane - center), -1.0, 1.0);
        float3 height = cross(facing, light.axis.xyz);
        float3 nearest = center + light.axis.xyz * (place.x * light.size.y) + height * (place.y * light.size.z);
        float far = length(nearest);
        h.towards = nearest / max(far, 1e-6);
        float size = 2.0 * sqrt(light.size.y * light.size.z / PI);
        h.keep = highlight_keep(alpha, size, far);
        // The color of the rectangle where the highlight comes from, blurred by the lobe.
        if (asuint(light.size.w) != 0u) h.tint = rect_emission(light, place, far * alpha + 0.05 * size) / max(rect_diffuse_color(light, position), float3(1e-4));
        return h;
    }
    float radius = light.size.x;
    float3 half_segment = light.axis.xyz * light.size.y;
    float3 l0 = center - half_segment;
    float3 segment = 2.0 * half_segment;
    float along = dot(mirror, segment);
    float t = saturate((dot(mirror, l0) * along - dot(l0, segment)) / max(dot(segment, segment) - along * along, 1e-8));
    float3 nearest = l0 + segment * t;
    float far = length(nearest);
    h.towards = sphere_highlight(mirror, nearest, radius);
    h.keep = highlight_keep(alpha, radius, far) * sqrt(highlight_keep(alpha, 2.0 * light.size.y, far));
    return h;
}
#endif
