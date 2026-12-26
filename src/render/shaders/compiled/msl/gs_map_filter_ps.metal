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

// Implementation of signed integer mod accurate to SPIR-V specification
template<typename Tx, typename Ty>
inline Tx spvSMod(Tx x, Ty y)
{
    Tx remainder = x - y * (x / y);
    return select(Tx(remainder + y), remainder, remainder == 0 || (x >= 0) == (y >= 0));
}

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
float2 rtScale2(constant Draw& _127)
{
    return float2(_127.targetRtFix.z, _127.rtOrigin.w);
}

static inline __attribute__((always_inline))
float4 fastWeights(thread const int4& x, thread const int& last, thread const float& wy, thread const float& u, thread const float& scale, thread const float& halfSize, constant Draw& _127)
{
    float4 w = fast::max(float4(0.0), float4(1.0) - (abs((((float4(x) + float4(0.5)) / float4(scale)) - float4(_127.rtOrigin.x)) - float4(u)) / float4(halfSize))) * wy;
    return select(float4(0.0), w, x <= int4(last));
}

static inline __attribute__((always_inline))
float4x4 fastFour(thread const int4& x, thread const int& y, texture2d<float> tex)
{
    return float4x4(float4(tex.read(uint2(int3(x.x, y, 0).xy), int3(x.x, y, 0).z)), float4(tex.read(uint2(int3(x.y, y, 0).xy), int3(x.y, y, 0).z)), float4(tex.read(uint2(int3(x.z, y, 0).xy), int3(x.z, y, 0).z)), float4(tex.read(uint2(int3(x.w, y, 0).xy), int3(x.w, y, 0).z)));
}

static inline __attribute__((always_inline))
int wrapc(thread const int& c, thread const int& size, thread const int& mode, thread const int& mn, thread const int& mx)
{
    int r = (c & mn) | mx;
    if (mode == 0)
    {
        if ((size & (size - 1)) == 0)
        {
            r = c & (size - 1);
        }
        else
        {
            r = spvSMod(spvSMod(c, size) + size, size);
        }
    }
    else
    {
        if (mode == 1)
        {
            r = clamp(c, 0, size - 1);
        }
        else
        {
            if (mode == 2)
            {
                r = clamp(c, mn, mx);
            }
        }
    }
    return r;
}

static inline __attribute__((always_inline))
float4 fetchTexel(thread int2& t, constant Draw& _127, texture2d<float> tex)
{
    int param = t.x;
    int param_1 = _127.texSizeWrap.x;
    int param_2 = _127.texSizeWrap.z;
    int param_3 = _127.region.x;
    int param_4 = _127.region.y;
    t.x = wrapc(param, param_1, param_2, param_3, param_4);
    int param_5 = t.y;
    int param_6 = _127.texSizeWrap.y;
    int param_7 = _127.texSizeWrap.w;
    int param_8 = _127.region.z;
    int param_9 = _127.region.w;
    t.y = wrapc(param_5, param_6, param_7, param_8, param_9);
    int2 at = t;
    if (_127.atstArefAfailRt.w == 1)
    {
        at = int2(((float2(t) + _127.rtOrigin.xy) + float2(0.5)) * rtScale2(_127));
    }
    return tex.read(uint2(int3(at, 0).xy), int3(at, 0).z) * 255.0;
}

static inline __attribute__((always_inline))
float4 fastFiltered(thread const float2& texel, constant Draw& _127, texture2d<float> tex, texture2d<float> coordinateU, texture2d<float> coordinateV)
{
    int3 P = int3(int2(floor((floor(texel) + float2(0.5)) * fast::max(_127.filterDest.xy, float2(1.0)))), 0);
    float2 uv = float2(coordinateU.read(uint2(P.xy), P.z).x, coordinateV.read(uint2(P.xy), P.z).x);
    float2 s = rtScale2(_127);
    float2 halfSize = fast::max(_127.filterSize.xy, float2(0.5));
    uint2 sizeQueryTemp = uint2(tex.get_width(), tex.get_height());
    uint tw = sizeQueryTemp.x;
    uint th = sizeQueryTemp.y;
    int2 maxPx = min(int2(int(tw), int(th)), int2(ceil(_127.filterSize.zw * s))) - int2(1);
    int2 p0 = clamp(int2(ceil((((uv - halfSize) + _127.rtOrigin.xy) * s) - float2(0.5))), int2(0), maxPx);
    int2 p1 = clamp(int2(floor((((uv + halfSize) + _127.rtOrigin.xy) * s) - float2(0.5))), p0, maxPx);
    int2 _step = max(int2(1), (((p1 - p0) + int2(16)) / int2(16)));
    float4 sum = float4(0.0);
    float weights = 0.0;
    int4 xa = int4(p0.x) + (int4(_step.x) * int4(0, 1, 2, 3));
    int4 xb = xa + int4(_step.x * 4);
    int4 xc = xb + int4(_step.x * 4);
    int4 xd = xc + int4(_step.x * 4);
    for (int y = p0.y; y <= p1.y; y += _step.y)
    {
        float wy = fast::max(0.0, 1.0 - (abs((((float(y) + 0.5) / s.y) - _127.rtOrigin.y) - uv.y) / halfSize.y));
        int4 param = xa;
        int param_1 = p1.x;
        float param_2 = wy;
        float param_3 = uv.x;
        float param_4 = s.x;
        float param_5 = halfSize.x;
        float4 wa = fastWeights(param, param_1, param_2, param_3, param_4, param_5, _127);
        int4 param_6 = xb;
        int param_7 = p1.x;
        float param_8 = wy;
        float param_9 = uv.x;
        float param_10 = s.x;
        float param_11 = halfSize.x;
        float4 wb = fastWeights(param_6, param_7, param_8, param_9, param_10, param_11, _127);
        int4 param_12 = xc;
        int param_13 = p1.x;
        float param_14 = wy;
        float param_15 = uv.x;
        float param_16 = s.x;
        float param_17 = halfSize.x;
        float4 wc = fastWeights(param_12, param_13, param_14, param_15, param_16, param_17, _127);
        int4 param_18 = xd;
        int param_19 = p1.x;
        float param_20 = wy;
        float param_21 = uv.x;
        float param_22 = s.x;
        float param_23 = halfSize.x;
        float4 wd = fastWeights(param_18, param_19, param_20, param_21, param_22, param_23, _127);
        int4 param_24 = min(xa, int4(p1.x));
        int param_25 = y;
        float4x4 ta = fastFour(param_24, param_25, tex);
        int4 param_26 = min(xb, int4(p1.x));
        int param_27 = y;
        float4x4 tb = fastFour(param_26, param_27, tex);
        int4 param_28 = min(xc, int4(p1.x));
        int param_29 = y;
        float4x4 tc = fastFour(param_28, param_29, tex);
        int4 param_30 = min(xd, int4(p1.x));
        int param_31 = y;
        float4x4 td = fastFour(param_30, param_31, tex);
        sum += (ta[0] * wa.x);
        weights += wa.x;
        sum += (ta[1] * wa.y);
        weights += wa.y;
        sum += (ta[2] * wa.z);
        weights += wa.z;
        sum += (ta[3] * wa.w);
        weights += wa.w;
        sum += (tb[0] * wb.x);
        weights += wb.x;
        sum += (tb[1] * wb.y);
        weights += wb.y;
        sum += (tb[2] * wb.z);
        weights += wb.z;
        sum += (tb[3] * wb.w);
        weights += wb.w;
        sum += (tc[0] * wc.x);
        weights += wc.x;
        sum += (tc[1] * wc.y);
        weights += wc.y;
        sum += (tc[2] * wc.z);
        weights += wc.z;
        sum += (tc[3] * wc.w);
        weights += wc.w;
        sum += (td[0] * wd.x);
        weights += wd.x;
        sum += (td[1] * wd.y);
        weights += wd.y;
        sum += (td[2] * wd.z);
        weights += wd.z;
        sum += (td[3] * wd.w);
        weights += wd.w;
    }
    int2 param_32 = int2(floor(uv));
    float4 _826 = fetchTexel(param_32, _127, tex);
    return (weights > 0.0) ? (sum * (255.0 / weights)) : _826;
}

static inline __attribute__((always_inline))
float4 fastTexture(thread const VSOut& i, constant Draw& _127, texture2d<float> tex, texture2d<float> coordinateU, texture2d<float> coordinateV)
{
    float2 param = i.pos.xy;
    return fastFiltered(param, _127, tex, coordinateU, coordinateV);
}

static inline __attribute__((always_inline))
float4 over255(thread const float4& v)
{
    float4 q = v * 0.0039215688593685626983642578125;
    return fma(fma(-q, float4(255.0), v), float4(0.0039215688593685626983642578125), q);
}

static inline __attribute__((always_inline))
PSOut _main(thread const VSOut& i, constant Draw& _127, texture2d<float> tex, texture2d<float> coordinateU, texture2d<float> coordinateV)
{
    float4 vc = floor((i.col * 255.0) + float4(0.5));
    VSOut param = i;
    float4 t = fastTexture(param, _127, tex, coordinateU, coordinateV);
    float3 _861 = t.xyz * (float3(_127.fastColour.x) + (vc.xyz * _127.fastColour.y));
    float4 c;
    c.x = _861.x;
    c.y = _861.y;
    c.z = _861.z;
    c.w = vc.w;
    c = floor(c);
    c = fast::min(c, float4(255.0));
    float cf = (c.w * _127.fastBlend.x) + _127.fastBlend.y;
    float4 param_1 = float4(c.xyz * (_127.fastBlend.z + (cf * _127.fastBlend.w)), c.w);
    PSOut o;
    o.color = over255(param_1);
    return o;
}

fragment vcs_main_out vcs_main(vcs_main_in in [[stage_in]], constant Draw& _127 [[buffer(0)]], texture2d<float> tex [[texture(0)]], texture2d<float> coordinateU [[texture(1)]], texture2d<float> coordinateV [[texture(2)]], float4 gl_FragCoord [[position]])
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
    out._entryPointOutput_color = _main(param, _127, tex, coordinateU, coordinateV).color;
    float2 g_pixel;
    return out;
}

