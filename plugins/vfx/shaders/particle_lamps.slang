// With only shadowless lights the tree still starts with LIGHT_NODE_NONE.
// A single shadowed leaf occupies the same space, but counts one light.
bool particle_shadowed_lamps() {
    if (frame.light_nodes == 0u) return false;
    if (frame.shadowless_lights != 1u) return true;
    return (light_nodes[0].flags >> LIGHT_NODE_COUNT_SHIFT) != 0u;
}

// Both trees start with zero known light. Keep a single walk in the shader
// and apply the particle's visibility only to the first tree.
float3 particle_local_lighting(Shading s, bool shadowed, float seen) {
    uint first = shadowed && seen > 0.0 ? 0u : 1u;
    uint end = frame.shadowless_lights != 0u ? 2u : 1u;
    float3 visible = float3(0.0), open = float3(0.0);
    [loop]
    for (uint tree = first; tree < end; tree++) {
        float3 light = local_lighting(s, 0.0, tree == 0u ? 0u : frame.shadowless_lights);
        if (tree == 0u) visible = light * seen;
        else open = light;
    }
    return visible + (dynamic_lights_lighting(s, LIGHT_SHARE_ALL) + open);
}
