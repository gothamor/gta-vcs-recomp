#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

struct VSOut
{
    float4 pos;
    float3 stq;
    float4 col;
    float4 colFlat;
    float fog;
    float depth;
    float2 clip;
};

struct PSOut
{
    float4 color;
};

struct Draw
{
    float4 targetRtFix;
    int4 tmeTfxTccFst;
    int4 linearIipFgeAte;
    int4 atstArefAfailRt;
    int4 texSizeWrap;
    int4 region;
    float4 rtOrigin;
    int4 blendCPremul;
    float4 fogColor;
    float4 filterSize;
    float4 filterDest;
    float4 fastUv;
    float4 fastSize;
    float4 fastRange;
    float4 fastRead;
    float4 fastColour;
    float4 fastFog;
    float4 fastTest;
    float4 fastBlend;
};

struct Native
{
    float4 nat[32];
};

struct vcs_main_out
{
    float4 _entryPointOutput_color [[color(0)]];
};

struct vcs_main_in
{
    float3 i_stq [[user(locn0), center_no_perspective]];
    float4 i_col [[user(locn1), center_no_perspective]];
    float4 i_colFlat [[user(locn2), flat]];
    float i_fog [[user(locn3), center_no_perspective]];
    float i_depth [[user(locn4), center_no_perspective]];
    float gl_ClipDistance_0 [[user(clip0)]];
    float gl_ClipDistance_1 [[user(clip1)]];
};

static inline __attribute__((always_inline))
float2 over(thread const float2& a, thread const float& b)
{
    float r = 1.0 / b;
    float2 q = a * r;
    return fma(fma(-q, float2(b), a), float2(r), q);
}

static inline __attribute__((always_inline))
float4 fastTexture(thread const VSOut& i, constant Draw& _58, texture2d<float> tex, sampler hwSampler)
{
    float2 param = i.stq.xy;
    float param_1 = (_58.fastUv.z != 0.0) ? 1.0 : i.stq.z;
    float2 uv = over(param, param_1) * _58.fastUv.xy;
    float2 p = uv - float2(0.5);
    float2 n = floor(p);
    float2 f = p - n;
    float2 at = ((n - (_58.fastSize.xy * floor((n + float2(0.5)) * _58.fastSize.zw))) + float2(1.0)) * _58.fastRead.zw;
    float4 gr = tex.gather(hwSampler, at, int2(0), component::x) * 255.0;
    float4 gg = tex.gather(hwSampler, at, int2(0), component::y) * 255.0;
    float4 gb = tex.gather(hwSampler, at, int2(0), component::z) * 255.0;
    return mix(mix(float4(gr.w, gg.w, gb.w, 0.0), float4(gr.z, gg.z, gb.z, 0.0), float4(f.x)), mix(float4(gr.x, gg.x, gb.x, 0.0), float4(gr.y, gg.y, gb.y, 0.0), float4(f.x)), float4(f.y));
}

static inline __attribute__((always_inline))
PSOut _main(thread const VSOut& i, constant Draw& _58, texture2d<float> tex, sampler hwSampler)
{
    float4 vc = floor((i.col * 255.0) + float4(0.5));
    VSOut param = i;
    float4 t = fastTexture(param, _58, tex, hwSampler);
    float3 _218 = t.xyz * (float3(_58.fastColour.x) + (vc.xyz * _58.fastColour.y));
    float4 c;
    c.x = _218.x;
    c.y = _218.y;
    c.z = _218.z;
    c.w = vc.w;
    c = floor(c);
    c = fast::clamp(c, float4(0.0), float4(255.0));
    float f = (_58.fastFog.w != 0.0) ? floor((i.fog * 255.0) + 0.5) : 255.0;
    float4 _246 = c;
    float3 _261 = floor((((_246.xyz - _58.fogColor.xyz) * f) + _58.fastFog.xyz) * 0.0039215688593685626983642578125);
    c.x = _261.x;
    c.y = _261.y;
    c.z = _261.z;
    PSOut o;
    o.color = c * 0.0039215688593685626983642578125;
    return o;
}

fragment vcs_main_out vcs_main(vcs_main_in in [[stage_in]], constant Draw& _58 [[buffer(0)]], texture2d<float> tex [[texture(0)]], sampler hwSampler [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    vcs_main_out out = {};
    spvUnsafeArray<float, 2> gl_ClipDistance = {};
    gl_ClipDistance[0] = in.gl_ClipDistance_0;
    gl_ClipDistance[1] = in.gl_ClipDistance_1;
    bool g_gatherMismatch = false;
    VSOut i;
    i.pos = gl_FragCoord;
    i.stq = in.i_stq;
    i.col = in.i_col;
    i.colFlat = in.i_colFlat;
    i.fog = in.i_fog;
    i.depth = in.i_depth;
    i.clip.x = gl_ClipDistance[0];
    i.clip.y = gl_ClipDistance[1];
    VSOut param = i;
    out._entryPointOutput_color = _main(param, _58, tex, hwSampler).color;
    float2 g_pixel;
    return out;
}

