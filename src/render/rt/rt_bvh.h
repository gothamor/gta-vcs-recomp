// Bounding volume hierarchies for the ray-traced lighting (docs/RAY_TRACED_LIGHTING.md): built on the CPU, traversed by
// the compute shaders in render/shaders/rt.hlsl. The layouts here are the shaders' (rt_common.hlsli).
#pragma once

#include <cstdint>
#include <vector>

namespace rtl
{
    // 32 bytes. An inner node: a / b the two children (indices into the same node array as the node itself is in, i.e.
    // absolute in the pool). A leaf: b = kLeaf | count, a = the first triangle (BLAS) or instance (TLAS).
    struct BvhNode
    {
        float bmin[3];
        uint32_t a;
        float bmax[3];
        uint32_t b;
    };
    static_assert(sizeof(BvhNode) == 32);
    constexpr uint32_t kLeaf = 0x80000000u;

    // 64 bytes: one triangle as Moller-Trumbore takes it (v0, v1 - v0, v2 - v0). v0[3] holds the triangle's colour (the
    // bits of an RGBA8, the mean of its vertices' colours; 0: none - lit models, peds), for the bounce light; e1[3] its
    // alpha mask (the bits of kCutout*: 0 none - solid), for the shadows of fences and leaves; uv the texture
    // coordinates of its corners (0..1 over the texture, moved by whole textures to near 0) as half-float pairs
    struct BvhTri
    {
        float v0[4];
        float e1[4];
        float e2[4];
        uint32_t uv[4]; // corner 0, 1, 2 (u in the low half); [3] unused
    };
    static_assert(sizeof(BvhTri) == 64);
    // the alpha mask word (e1[3]): the mask tile + 1 (render/shaders/rt.hlsl maskOpen), and how the texture wraps
    constexpr uint32_t kCutoutTile = 0x00FFFFFFu, kCutoutClampU = 0x40000000u, kCutoutClampV = 0x80000000u;

    struct Aabb
    {
        float lo[3] = {1e30f, 1e30f, 1e30f};
        float hi[3] = {-1e30f, -1e30f, -1e30f};
        void grow(const float p[3])
        {
            for (int k = 0; k < 3; ++k)
            {
                lo[k] = p[k] < lo[k] ? p[k] : lo[k];
                hi[k] = p[k] > hi[k] ? p[k] : hi[k];
            }
        }
        void grow(const Aabb &b)
        {
            for (int k = 0; k < 3; ++k)
            {
                lo[k] = b.lo[k] < lo[k] ? b.lo[k] : lo[k];
                hi[k] = b.hi[k] > hi[k] ? b.hi[k] : hi[k];
            }
        }
        bool valid() const { return lo[0] <= hi[0]; }
        float area() const
        {
            if (!valid())
                return 0.0f;
            const float x = hi[0] - lo[0], y = hi[1] - lo[1], z = hi[2] - lo[2];
            return 2.0f * (x * y + y * z + z * x);
        }
    };

    // A built hierarchy: nodes[0] is the root; node indices and leaf firsts are relative (0-based) - the caller adds its
    // pool offsets (relocate)
    struct Bvh
    {
        std::vector<BvhNode> nodes;
        std::vector<uint32_t> order; // leaf item order: leaf (first, count) covers items order[first .. first + count)
        Aabb bounds;
    };

    // Binned SAH over item boxes (their centroids split). maxLeaf items at most per leaf.
    void buildBvh(const std::vector<Aabb> &boxes, uint32_t maxLeaf, Bvh &out);

    // A triangle strip (the PS2's: n vertices, n - 2 triangles, alternating winding; degenerate ones dropped) as
    // triangles, from vertices `stride` bytes apart with the position (float3) first: kTriFloats floats each - the three
    // positions, the bits of the triangle's colour (the mean of `colours`, RGBA8 per vertex; 0 without), the corners'
    // texture coordinates (from `uvs`, 2 per vertex; 0 without) and the bits of the alpha mask word (`cutout`)
    constexpr uint32_t kTriFloats = 17;
    void stripTriangles(const uint8_t *vertices, uint32_t stride, uint32_t drawCount, std::vector<float> &tris,
                        const uint32_t *colours = nullptr, const float *uvs = nullptr, uint32_t cutout = 0);

    // A mesh's BLAS: triangles reordered for the leaves, nodes with relative indices
    struct Blas
    {
        std::vector<BvhNode> nodes;
        std::vector<BvhTri> tris;
        Aabb bounds;
    };
    bool buildBlas(const std::vector<float> &tris /* kTriFloats per */, Blas &out);
    // The same, fast and plainer (Morton order, halves; no SAH): for what is built again every frame (the peds)
    bool buildBlasFast(const std::vector<float> &tris /* kTriFloats per */, Blas &out);

    // node / leaf indices moved by the pool offsets
    void relocate(std::vector<BvhNode> &nodes, uint32_t nodeBase, uint32_t itemBase);

    // A CPU ray cast through a BLAS (tests: the shader's traversal against this). t of the nearest hit, or -1.
    float castBlas(const Blas &b, const float o[3], const float d[3], float tmax);
}
