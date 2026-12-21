#ifndef MIRAI_BSPLINE_SLANG
#define MIRAI_BSPLINE_SLANG

// Combine adjacent weights of a cubic B-spline into one linear sample per pair.
void bspline_taps(float2 uv, float2 size, out float2 near, out float2 far,
                  out float2 g0, out float2 g1) {
    float2 st = uv * size - 0.5;
    float2 cell = floor(st);
    float2 f = st - cell;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
    float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    float2 w2 = (1.0 + 3.0 * f + 3.0 * f2 - 3.0 * f3) / 6.0;
    float2 w3 = f3 / 6.0;
    g0 = w0 + w1;
    g1 = w2 + w3;
    near = (cell - 0.5 + w1 / g0) / size;
    far = (cell + 1.5 + w3 / g1) / size;
}
#endif
