// DXIL library proof: the caller supplies indices into the currently bound
// shader-visible heaps for the experimental resident game-shader variant.
#include <libntc/shaders/Inference.hlsli>

int ntc_address(int p, int size, bool wrap) {
    if (!wrap) return clamp(p, 0, size - 1);
    return ((p % size) + size) % size;
}

// Keep one scalar-argument inference body in the final DXIL. Returning a
// vector from a non-inlined DXIL function is rejected by the validator, so
// the four results are scalar out parameters instead.
[noinline] void ntc_texel_shared(uint latentIndex, uint weightIndex, uint constantIndex, uint samplerIndex,
                                  int x, int y, int mip, uint flags,
                                  out float r, out float g, out float b, out float a) {
    Texture2DArray<float4> latent = ResourceDescriptorHeap[NonUniformResourceIndex(latentIndex)];
    ByteAddressBuffer weights = ResourceDescriptorHeap[NonUniformResourceIndex(weightIndex)];
    ConstantBuffer<NtcTextureSetConstants> set = ResourceDescriptorHeap[NonUniformResourceIndex(constantIndex)];
    SamplerState sampler = SamplerDescriptorHeap[NonUniformResourceIndex(samplerIndex)];
    int2 dims = NtcGetTextureDimensions(set, mip);
    int2 pos = int2(ntc_address(x, dims.x, (flags & 1) != 0), ntc_address(y, dims.y, (flags & 2) != 0));
    float values[NTC_MLP_OUTPUT_CHANNELS];
    bool ok = NtcSampleTextureSet(set, latent, sampler, weights, 0, pos, mip, false, values);
    r = ok ? saturate(values[0]) : 0;
    g = ok ? saturate(values[1]) : 0;
    b = ok ? saturate(values[2]) : 0;
    a = ok ? saturate(values[3]) : 0;
    if ((flags & 4) != 0) { r = NtcSrgbColorSpace::Decode(r); g = NtcSrgbColorSpace::Decode(g); b = NtcSrgbColorSpace::Decode(b); }
}

float4 ntc_texel(uint latentIndex, uint weightIndex, uint constantIndex, uint samplerIndex, int2 pos, int mip, uint flags) {
    float r, g, b, a;
    ntc_texel_shared(latentIndex, weightIndex, constantIndex, samplerIndex, pos.x, pos.y, mip, flags, r, g, b, a);
    return float4(r, g, b, a);
}

float4 ntc_bilinear(NtcTextureSetConstants set, uint latentIndex, uint weightIndex, uint constantIndex,
                    uint samplerIndex, float2 uv, int mip, uint flags) {
    float2 coord = uv * float2(NtcGetTextureDimensions(set, mip)) - 0.5;
    int2 p = int2(floor(coord));
    float2 f = frac(coord);
    float4 a = ntc_texel(latentIndex, weightIndex, constantIndex, samplerIndex, p, mip, flags);
    float4 b = ntc_texel(latentIndex, weightIndex, constantIndex, samplerIndex, p + int2(1, 0), mip, flags);
    float4 c = ntc_texel(latentIndex, weightIndex, constantIndex, samplerIndex, p + int2(0, 1), mip, flags);
    float4 d = ntc_texel(latentIndex, weightIndex, constantIndex, samplerIndex, p + int2(1, 1), mip, flags);
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

float4 vodka_ntc_sample_vector(uint latentIndex, uint weightIndex, uint constantIndex, uint samplerIndex,
                               float u, float v, float gameLod, uint firstGameMip, uint channel, uint flags) {
    ConstantBuffer<NtcTextureSetConstants> set = ResourceDescriptorHeap[NonUniformResourceIndex(constantIndex)];
    int count = NtcGetTextureMipLevels(set);
    float lod = clamp(gameLod - float(firstGameMip), 0.0, float(count - 1));
    if ((flags & 32) != 0) {
        int mip = min(int(floor(lod + 0.5)), count - 1);
        int2 pos = int2(floor(float2(u, v) * float2(NtcGetTextureDimensions(set, mip))));
        return ntc_texel(latentIndex, weightIndex, constantIndex, samplerIndex, pos, mip, flags);
    }
    int lo = int(floor(lod)), hi = min(lo + 1, count - 1);
    float4 a = ntc_bilinear(set, latentIndex, weightIndex, constantIndex, samplerIndex, float2(u, v), lo, flags);
    float4 b = ntc_bilinear(set, latentIndex, weightIndex, constantIndex, samplerIndex, float2(u, v), hi, flags);
    return lerp(a, b, frac(lod));
}

// Keep the scalar entry point for the standalone decode/link fixtures.
export float vodka_ntc_sample(uint latentIndex, uint weightIndex, uint constantIndex, uint samplerIndex,
                              float u, float v, float gameLod, uint firstGameMip, uint channel, uint flags) {
    if (channel >= 4) return 0;
    return vodka_ntc_sample_vector(latentIndex, weightIndex, constantIndex, samplerIndex,
                                   u, v, gameLod, firstGameMip, channel, flags)[channel];
}

// Native results are provided by the translated instruction. An absent
// mapping leaves them untouched. LOD is relative to the game's SRV, while
// each NTC chain starts at its own absolute game mip.
export float4 vodka_ntc_mapped_sample(float nativeValue, uint mapIndex, uint textureIndex,
                                      float u, float v, float viewLod, uint channel, uint flags) {
    ByteAddressBuffer map = ResourceDescriptorHeap[NonUniformResourceIndex(mapIndex)];
    bool probe = (flags & 8) != 0;
    uint sourceSampler = flags >> 8;
    uint mode;
    if ((sourceSampler & 0x800000) != 0) {
        mode = sourceSampler & 0x7f;
    } else {
        uint samplerCount = map.Load(8);
        if (sourceSampler >= samplerCount) return probe ? 0.0 : nativeValue;
        mode = map.Load(map.Load(4) + sourceSampler * 4);
    }
    if ((mode & 16) == 0) return probe ? 0.0 : nativeValue;
    flags = mode & 99;
    uint count = min(map.Load(0), 128u);
    for (uint i = 0; i < count; ++i) {
        uint offset = 16 + i * 32;
        if (map.Load(offset) != textureIndex) continue;
        uint latent = map.Load(offset + 4);
        uint weights = map.Load(offset + 8);
        uint constants = map.Load(offset + 12);
        uint samplerIndex = map.Load(offset + 16);
        uint chainFirst = map.Load(offset + 20);
        uint viewFirst = map.Load(offset + 24);
        uint packed = map.Load(offset + 28);
        uint viewCount = packed & 255;
        flags |= packed >> 8;
        if (viewCount == 0) return probe ? 0.0 : nativeValue;
        if (probe) return 1.0;
        float gameLod = float(viewFirst) + ((flags & 64) != 0 ? 0.0 : clamp(viewLod, 0.0, float(viewCount - 1)));
        return vodka_ntc_sample_vector(latent, weights, constants, samplerIndex,
                                u, v, gameLod, chainFirst, channel, flags);
    }
    return probe ? 0.0 : nativeValue;
}
