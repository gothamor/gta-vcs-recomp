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
    float4 blend;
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
    float4 _entryPointOutput_blend [[color(0), index(1)]];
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
float2 overScale(thread const float2& a, constant Draw& _66)
{
    float2 q = a * _66.fastRead.xy;
    return fma(fma(-q, _66.fastUv.zw, a), _66.fastRead.xy, q);
}

static inline __attribute__((always_inline))
float2 fastWrap(thread const float2& c, constant Draw& _66)
{
    return fast::clamp(c - (_66.fastSize.xy * floor((c + float2(0.5)) * _66.fastSize.zw)), _66.fastRange.xy, _66.fastRange.zw);
}

static inline __attribute__((always_inline))
float2 fastEdge(thread const float2& c, constant Draw& _66)
{
    float2 param = c + float2(0.5);
    float2 param_1 = floor(overScale(param, _66) - _66.fastUv.xy);
    float2 w = fastWrap(param_1, _66) + _66.fastUv.xy;
    float2 lo = ceil((w * _66.fastUv.zw) - float2(0.5));
    return fast::clamp(c, lo, fast::max(lo, ceil(((w + float2(1.0)) * _66.fastUv.zw) - float2(0.5)) - float2(1.0)));
}

static inline __attribute__((always_inline))
float4 fastLoad(thread const float2& t, texture2d<float> tex)
{
    return tex.read(uint2(int3(int2(t), 0).xy), int3(int2(t), 0).z) * 255.0;
}

static inline __attribute__((always_inline))
float4 fastTexture(thread const VSOut& i, constant Draw& _66, texture2d<float> tex)
{
    float2 h = (i.stq.xy + _66.fastUv.xy) * _66.fastUv.zw;
    float2 param = floor(h);
    float2 param_1 = fastEdge(param, _66);
    return fastLoad(param_1, tex);
}

static inline __attribute__((always_inline))
float4 over255(thread const float4& v)
{
    float4 q = v * 0.0039215688593685626983642578125;
    return fma(fma(-q, float4(255.0), v), float4(0.0039215688593685626983642578125), q);
}

static inline __attribute__((always_inline))
PSOut _main(thread const VSOut& i, constant Draw& _66, texture2d<float> tex)
{
    float4 vc = floor((i.col * 255.0) + float4(0.5));
    VSOut param = i;
    float4 t = fastTexture(param, _66, tex);
    float3 _235 = t.xyz * (float3(_66.fastColour.x) + (vc.xyz * _66.fastColour.y));
    float4 c;
    c.x = _235.x;
    c.y = _235.y;
    c.z = _235.z;
    c.w = vc.w;
    c = floor(c);
    c = fast::min(c, float4(255.0));
    float cf = (c.w * _66.fastBlend.x) + _66.fastBlend.y;
    float4 param_1 = float4(c.xyz * (_66.fastBlend.z + (cf * _66.fastBlend.w)), c.w);
    PSOut o;
    o.color = over255(param_1);
    o.blend = float4(fast::min(cf, 1.0));
    return o;
}

fragment vcs_main_out vcs_main(vcs_main_in in [[stage_in]], constant Draw& _66 [[buffer(0)]], texture2d<float> tex [[texture(0)]], float4 gl_FragCoord [[position]])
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
    PSOut flattenTemp = _main(param, _66, tex);
    out._entryPointOutput_color = flattenTemp.color;
    out._entryPointOutput_blend = flattenTemp.blend;
    float2 g_pixel;
    return out;
}

