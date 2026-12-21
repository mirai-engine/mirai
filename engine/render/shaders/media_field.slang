// A world grid in MEDIA_FIELD_BYTES. A cell has layers of float4, with two
// copies of the grid. The first changes as the region moves. phase wraps
// that cell's coordinates in the backing store. All positions use metres
// relative to the origin of the frame.
#ifndef MIRAI_MEDIA_FIELD_SLANG
#define MIRAI_MEDIA_FIELD_SLANG
struct Field_Grid {
    uint3 cells; uint layers;
    int3 first; float cell_size;
    int3 previous; uint parity;
    uint offset; uint splat; uint moved; uint pad;
    uint3 phase;
    float3 corner;
};
// Where a cell of the world is among those of a grid, which wrap in place; false outside
// its region. An axis of one cell takes every index.
bool field_grid_cell(Field_Grid g, int3 index, out uint at) {
    uint3 local = uint3(0u);
    at = 0u;
    for (uint axis = 0u; axis < 3u; axis++) {
        int cells = int(g.cells[axis]);
        if (cells <= 1) continue;
        int along = index[axis] - g.first[axis];
        if (along < 0 || along >= cells) return false;
        // phase < cells (grid_phase): one wrap at most, without the cost of a remainder.
        uint wrapped = uint(along) + g.phase[axis];
        local[axis] = wrapped >= uint(cells) ? wrapped - uint(cells) : wrapped;
    }
    at = local.x + g.cells.x * (local.y + g.cells.y * local.z);
    return true;
}

// The copy of a grid that holds what the stage before left.
uint field_grid_copy(Field_Grid g) { return MEDIA_FIELD_BYTES.Load(g.parity) & 1u; }

uint field_grid_address(Field_Grid g, uint copy, uint at, uint layer) {
    return g.offset + ((copy * g.cells.x * g.cells.y * g.cells.z + at) * g.layers + layer) * 16u;
}

float4 field_grid_read(Field_Grid g, uint copy, int3 index, uint layer) {
    uint at;
    if (layer >= g.layers || !field_grid_cell(g, index, at)) return float4(0.0);
    return asfloat(MEDIA_FIELD_BYTES.Load4(field_grid_address(g, copy, at, layer)));
}

// The cell of the world of a point (relative to the origin of the frame), and how far into
// it the point is, from the middle of the cell before; an axis of one cell takes its cell.
void field_grid_corner(Field_Grid g, float3 position, out int3 low, out float3 along) {
    float3 u = (position - g.corner) / max(g.cell_size, 1e-6) - 0.5;
    float3 below = floor(u);
    low = g.first + int3(below);
    along = u - below;
    for (uint axis = 0u; axis < 3u; axis++) {
        if (g.cells[axis] <= 1u) { low[axis] = g.first[axis]; along[axis] = 0.0; }
    }
}

// A layer of a copy of a grid at a point of the world, between its cells.
// The cells of the world around a point and their trilinear weights, a weight 0 where a cell is
// out of the grid: worked out once for every layer and buffer a point reads.
struct Field_Corners { uint at[8]; float weight[8]; };

Field_Corners field_grid_corners(Field_Grid g, float3 position) {
    Field_Corners c;
    int3 low;
    float3 along;
    field_grid_corner(g, position, low, along);
    for (uint corner = 0u; corner < 8u; corner++) {
        uint3 side = uint3(corner & 1u, (corner >> 1u) & 1u, corner >> 2u);
        float3 weights = lerp(1.0 - along, along, float3(side));
        c.weight[corner] = weights.x * weights.y * weights.z;
        if (!(c.weight[corner] > 0.0) || !field_grid_cell(g, low + int3(side), c.at[corner])) { c.weight[corner] = 0.0; c.at[corner] = 0u; }
    }
    return c;
}

float4 field_grid_sample_corners(Field_Grid g, uint copy, Field_Corners c, uint layer) {
    if (layer >= g.layers) return float4(0.0);
    float4 sum = float4(0.0);
    for (uint corner = 0u; corner < 8u; corner++) {
        if (c.weight[corner] > 0.0) sum += c.weight[corner] * asfloat(MEDIA_FIELD_BYTES.Load4(field_grid_address(g, copy, c.at[corner], layer)));
    }
    return sum;
}

float4 field_grid_sample_row(Field_Grid g, uint copy, float3 position, uint layer) {
    return field_grid_sample_corners(g, copy, field_grid_corners(g, position), layer);
}

// What a density field lets through on its way to the sun, cell by cell.
float field_sun_through(Field_Grid g, uint copy, float3 position, float3 toward, float density) {
    float3 hi = g.corner + float3(g.cells) * g.cell_size;
    float optical = 0.0;
    [loop]
    for (uint i = 1u; i <= 32u; i++) {
        float3 ahead = position + toward * (float(i) * g.cell_size);
        if (any(ahead < g.corner) || any(ahead > hi)) break;
        optical += max(field_grid_sample_row(g, copy, ahead, 0u).x, 0.0) * density * g.cell_size;
    }
    return exp(-optical);
}

#endif
