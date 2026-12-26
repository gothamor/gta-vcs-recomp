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
float2 over(thread const float2& a, thread const float& b)
{
    float r = 1.0 / b;
    float2 q = a * r;
    return fma(fma(-q, float2(b), a), float2(r), q);
}

static inline __attribute__((always_inline))
float2 fastWrap(thread const float2& c, constant Draw& _91)
{
    return fast::clamp(c - (_91.fastSize.xy * floor((c + float2(0.5)) * _91.fastSize.zw)), _91.fastRange.xy, _91.fastRange.zw);
}

static inline __attribute__((always_inline))
float4 fastLoad(thread const float2& t, texture2d<float> tex)
{
    return tex.read(uint2(int3(int2(t), 0).xy), int3(int2(t), 0).z) * 255.0;
}

static inline __attribute__((always_inline))
float4 fastBilinear(thread const float2& a, thread const float2& b, thread const float2& f, texture2d<float> tex)
{
    float2 param = a;
    float4 c00 = fastLoad(param, tex);
    float2 param_1 = float2(b.x, a.y);
    float4 c10 = fastLoad(param_1, tex);
    float2 param_2 = float2(a.x, b.y);
    float4 c01 = fastLoad(param_2, tex);
    float2 param_3 = b;
    float4 c11 = fastLoad(param_3, tex);
    return mix(mix(c00, c10, float4(f.x)), mix(c01, c11, float4(f.x)), float4(f.y));
}

static inline __attribute__((always_inline))
float4 fastTexture(thread const VSOut& i, constant Draw& _91, texture2d<float> tex)
{
    float2 param = i.stq.xy;
    float param_1 = (_91.fastUv.z != 0.0) ? 1.0 : i.stq.z;
    float2 uv = over(param, param_1) * _91.fastUv.xy;
    float2 p = uv - float2(0.5);
    float2 n = floor(p);
    float2 param_2 = n;
    float2 param_3 = n + float2(1.0);
    float2 param_4 = (fastWrap(param_2, _91) + _91.fastRead.xy) * _91.fastRead.zw;
    float2 param_5 = (fastWrap(param_3, _91) + _91.fastRead.xy) * _91.fastRead.zw;
    float2 param_6 = p - n;
    return fastBilinear(param_4, param_5, param_6, tex);
}

static inline __attribute__((always_inline))
float4 over255(thread const float4& v)
{
    float4 q = v * 0.0039215688593685626983642578125;
    return fma(fma(-q, float4(255.0), v), float4(0.0039215688593685626983642578125), q);
}

static inline __attribute__((always_inline))
PSOut _main(thread const VSOut& i, constant Draw& _91, texture2d<float> tex)
{
    float4 vc = floor((i.col * 255.0) + float4(0.5));
    VSOut param = i;
    float4 t = fastTexture(param, _91, tex);
    float3 _275 = t.xyz * (float3(_91.fastColour.x) + (vc.xyz * _91.fastColour.y));
    float4 c;
    c.x = _275.x;
    c.y = _275.y;
    c.z = _275.z;
    c.w = (t.w * (_91.fastColour.z + (vc.w * _91.fastColour.w))) + (vc.w * _91.fastTest.w);
    c = floor(c);
    c = fast::clamp(c, float4(0.0), float4(255.0));
    float f = (_91.fastFog.w != 0.0) ? floor((i.fog * 255.0) + 0.5) : 255.0;
    float4 _319 = c;
    float3 _333 = floor((((_319.xyz - _91.fogColor.xyz) * f) + _91.fastFog.xyz) * 0.0039215688593685626983642578125);
    c.x = _333.x;
    c.y = _333.y;
    c.z = _333.z;
    if (((c.w < _91.fastTest.x) || (c.w > _91.fastTest.y)) != (_91.fastTest.z != 0.0))
    {
        discard_fragment();
    }
    float cf = (c.w * _91.fastBlend.x) + _91.fastBlend.y;
    float4 param_1 = float4(c.xyz * (_91.fastBlend.z + (cf * _91.fastBlend.w)), c.w);
    PSOut o;
    o.color = over255(param_1);
    o.blend = float4(fast::min(cf, 1.0));
    return o;
}

fragment vcs_main_out vcs_main(vcs_main_in in [[stage_in]], constant Draw& _91 [[buffer(0)]], texture2d<float> tex [[texture(0)]], float4 gl_FragCoord [[position]])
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
    PSOut _432 = _main(param, _91, tex);
    PSOut flattenTemp = _432;
    out._entryPointOutput_color = flattenTemp.color;
    out._entryPointOutput_blend = flattenTemp.blend;
    float2 g_pixel;
    return out;
}

