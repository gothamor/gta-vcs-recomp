#pragma clang diagnostic ignored "-Wmissing-prototypes"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct VSOut
{
    float4 pos;
    float3 stq;
    float4 col;
    float4 colFlat;
    float fog;
    float depth;
    float2 clip;
    float3 wpos;
    float3 wnrm;
    float psize;
};

struct LitIn
{
    float3 pos;
    float3 uv;
    float3 nrm;
};

struct RtDraw
{
    float4 rtWorld[4];
    float4 rtCamera;
};

struct Native
{
    float4 nat[32];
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
};

struct vcs_main_out
{
    float3 _entryPointOutput_stq [[user(locn0)]];
    float4 _entryPointOutput_col [[user(locn1)]];
    float4 _entryPointOutput_colFlat [[user(locn2)]];
    float _entryPointOutput_fog [[user(locn3)]];
    float _entryPointOutput_depth [[user(locn4)]];
    float3 _entryPointOutput_wpos [[user(locn5)]];
    float3 _entryPointOutput_wnrm [[user(locn6)]];
    float4 gl_Position [[position]];
    float gl_PointSize [[point_size]];
    float gl_ClipDistance [[clip_distance]] [2];
    float gl_ClipDistance_0 [[user(clip0)]];
    float gl_ClipDistance_1 [[user(clip1)]];
};

struct vcs_main_in
{
    float3 i_pos [[attribute(0)]];
    float3 i_uv [[attribute(1)]];
    float3 i_nrm [[attribute(2)]];
};

static inline __attribute__((always_inline))
void nativePosition(thread const float4& S, thread const float4& C, thread const float3& st, thread VSOut& o, constant Native& _110, constant Draw& _135)
{
    float q = 1.0 / S.w;
    float3 s = S.xyz * q;
    float2 xy = (trunc(s.xy * 16.0) / float2(16.0)) - _110.nat[31].xy;
    float z = floor(trunc(s.z * 16.0) / 16.0);
    float depth = fast::min(z * _110.nat[31].z, 1.0);
    float2 p = (xy + float2(_135.rtOrigin.z)) / _135.targetRtFix.xy;
    o.pos = float4(((p.x * 2.0) - 1.0) * S.w, (1.0 - (p.y * 2.0)) * S.w, depth * S.w, S.w);
    o.depth = depth;
    o.clip = float2(C.z + C.w, C.w - C.z);
    o.stq = st * q;
    o.psize = 1.0;
}

static inline __attribute__((always_inline))
float nativeFog(thread const float4& fog, thread const float& w)
{
    float f = 0.0;
    if (fog.x > 0.5)
    {
        f = fast::clamp((fog.z * w) + fog.y, 0.0, 255.0);
    }
    return floor(trunc(f * 16.0) / 16.0) / 255.0;
}

static inline __attribute__((always_inline))
float3 rtWorldPos(thread const float3& p, constant RtDraw& _49)
{
    return (((_49.rtWorld[0].xyz * p.x) + (_49.rtWorld[1].xyz * p.y)) + (_49.rtWorld[2].xyz * p.z)) + (_49.rtWorld[3].xyz - _49.rtCamera.xyz);
}

static inline __attribute__((always_inline))
VSOut _main(thread const LitIn& i, constant RtDraw& _49, constant Native& _110, constant Draw& _135)
{
    VSOut o = VSOut{ float4(0.0), float3(0.0), float4(0.0), float4(0.0), 0.0, 0.0, float2(0.0), float3(0.0), float3(0.0), 0.0 };
    float4 S = (((_110.nat[0] * i.pos.x) + (_110.nat[1] * i.pos.y)) + (_110.nat[2] * i.pos.z)) + _110.nat[3];
    float4 C = (((_110.nat[8] * i.pos.x) + (_110.nat[9] * i.pos.y)) + (_110.nat[10] * i.pos.z)) + _110.nat[11];
    float4 param = S;
    float4 param_1 = C;
    float3 param_2 = ((_110.nat[4].xyz * i.uv.x) + (_110.nat[5].xyz * i.uv.y)) + (_110.nat[6].xyz * i.uv.z);
    VSOut param_3 = o;
    nativePosition(param, param_1, param_2, param_3, _110, _135);
    o = param_3;
    float4 d = fast::max(((_110.nat[12] * i.nrm.x) + (_110.nat[13] * i.nrm.y)) + (_110.nat[14] * i.nrm.z), float4(0.0));
    float4 c = trunc(fast::min(_110.nat[20], ((((_110.nat[15] * d.x) + (_110.nat[16] * d.y)) + (_110.nat[17] * d.z)) + (_110.nat[18] * d.w)) + _110.nat[19]));
    o.col = float4(c.xyz, _110.nat[21].x) / float4(255.0);
    o.colFlat = o.col;
    float4 param_4 = _110.nat[7];
    float param_5 = S.w;
    o.fog = nativeFog(param_4, param_5);
    float3 param_6 = i.pos;
    o.wpos = rtWorldPos(param_6, _49);
    o.pos.z += (_49.rtCamera.w * o.pos.w);
    o.wnrm = ((fast::normalize(_49.rtWorld[0].xyz) * i.nrm.x) + (fast::normalize(_49.rtWorld[1].xyz) * i.nrm.y)) + (fast::normalize(_49.rtWorld[2].xyz) * i.nrm.z);
    return o;
}

vertex vcs_main_out vcs_main(vcs_main_in in [[stage_in]], constant Draw& _135 [[buffer(0)]], constant Native& _110 [[buffer(1)]], constant RtDraw& _49 [[buffer(2)]])
{
    vcs_main_out out = {};
    bool g_gatherMismatch = false;
    LitIn i;
    i.pos = in.i_pos;
    i.uv = in.i_uv;
    i.nrm = in.i_nrm;
    LitIn param = i;
    VSOut flattenTemp = _main(param, _49, _110, _135);
    out.gl_Position = flattenTemp.pos;
    out._entryPointOutput_stq = flattenTemp.stq;
    out._entryPointOutput_col = flattenTemp.col;
    out._entryPointOutput_colFlat = flattenTemp.colFlat;
    out._entryPointOutput_fog = flattenTemp.fog;
    out._entryPointOutput_depth = flattenTemp.depth;
    out.gl_ClipDistance[0] = flattenTemp.clip.x;
    out.gl_ClipDistance[1] = flattenTemp.clip.y;
    out._entryPointOutput_wpos = flattenTemp.wpos;
    out._entryPointOutput_wnrm = flattenTemp.wnrm;
    out.gl_PointSize = flattenTemp.psize;
    float2 g_pixel;
    out.gl_ClipDistance_0 = out.gl_ClipDistance[0];
    out.gl_ClipDistance_1 = out.gl_ClipDistance[1];
    return out;
}

