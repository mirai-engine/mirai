//! mirai frame Water_Media_Frame water_media
// In priority order, including the air that displaces water.
#ifndef WATER_MEDIA_FRAME_SLANG
#define WATER_MEDIA_FRAME_SLANG
struct Water_Medium {
    float4 to_box[3];
    float4 loss; // rgb attenuation per metre, w the diffuse share
    float4 surface; // height, planar, sky transmittance, zero
};
struct Water_Media_Frame {
    uint count;
    uint pad0, pad1, pad2;
    Water_Medium volumes[8]; // water.CAPACITY
};
#endif
