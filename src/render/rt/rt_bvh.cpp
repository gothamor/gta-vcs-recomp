// See rt_bvh.h.
#include "render/rt/rt_bvh.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace rtl
{
    namespace
    {
        constexpr int kBins = 12;

        struct Work
        {
            uint32_t node, first, count;
        };

        float centroid(const Aabb &b, int axis) { return 0.5f * (b.lo[axis] + b.hi[axis]); }
    }

    void buildBvh(const std::vector<Aabb> &boxes, uint32_t maxLeaf, Bvh &out)
    {
        out.nodes.clear();
        out.order.resize(boxes.size());
        out.bounds = Aabb{};
        for (uint32_t i = 0; i < boxes.size(); ++i)
        {
            out.order[i] = i;
            out.bounds.grow(boxes[i]);
        }
        if (boxes.empty())
            return;
        maxLeaf = std::max(1u, maxLeaf);
        out.nodes.reserve(boxes.size() * 2);
        out.nodes.push_back({});
        std::vector<Work> stack;
        stack.push_back({0, 0, static_cast<uint32_t>(boxes.size())});
        while (!stack.empty())
        {
            const Work w = stack.back();
            stack.pop_back();
            Aabb nb, cb; // node bounds, centroid bounds
            for (uint32_t i = w.first; i < w.first + w.count; ++i)
            {
                const Aabb &b = boxes[out.order[i]];
                nb.grow(b);
                const float c[3] = {centroid(b, 0), centroid(b, 1), centroid(b, 2)};
                cb.grow(c);
            }
            BvhNode &n = out.nodes[w.node];
            std::memcpy(n.bmin, nb.lo, 12);
            std::memcpy(n.bmax, nb.hi, 12);
            auto makeLeaf = [&] {
                BvhNode &leaf = out.nodes[w.node];
                leaf.a = w.first;
                leaf.b = kLeaf | w.count;
            };
            if (w.count <= 1)
            {
                makeLeaf();
                continue;
            }
            // binned SAH on the widest centroid axis (and the other two when the widest gives nothing)
            float bestCost = 1e30f;
            int bestAxis = -1, bestSplit = 0;
            for (int axis = 0; axis < 3; ++axis)
            {
                const float extent = cb.hi[axis] - cb.lo[axis];
                if (!(extent > 1e-7f))
                    continue;
                Aabb bins[kBins];
                uint32_t counts[kBins] = {};
                const float scale = kBins / extent;
                for (uint32_t i = w.first; i < w.first + w.count; ++i)
                {
                    const Aabb &b = boxes[out.order[i]];
                    const int k = std::min(kBins - 1, static_cast<int>((centroid(b, axis) - cb.lo[axis]) * scale));
                    bins[k].grow(b);
                    ++counts[k];
                }
                float leftArea[kBins - 1];
                uint32_t leftCount[kBins - 1];
                Aabb acc;
                uint32_t n0 = 0;
                for (int k = 0; k < kBins - 1; ++k)
                {
                    acc.grow(bins[k]);
                    n0 += counts[k];
                    leftArea[k] = acc.area();
                    leftCount[k] = n0;
                }
                acc = Aabb{};
                uint32_t n1 = 0;
                for (int k = kBins - 1; k > 0; --k)
                {
                    acc.grow(bins[k]);
                    n1 += counts[k];
                    const float cost = leftArea[k - 1] * leftCount[k - 1] + acc.area() * n1;
                    if (leftCount[k - 1] && n1 && cost < bestCost)
                    {
                        bestCost = cost;
                        bestAxis = axis;
                        bestSplit = k;
                    }
                }
            }
            // a split costs one more box test (1) per ray reaching the node, an item test 1 each
            const float leafCost = nb.area() * static_cast<float>(w.count);
            if (w.count <= maxLeaf && (bestAxis < 0 || bestCost + nb.area() >= leafCost))
            {
                makeLeaf();
                continue;
            }
            uint32_t mid; // (no axis: identical centroids, split in the middle of the list)
            if (bestAxis >= 0)
            {
                const float extent = cb.hi[bestAxis] - cb.lo[bestAxis];
                const float scale = kBins / extent;
                const auto it = std::partition(out.order.begin() + w.first, out.order.begin() + w.first + w.count, [&](uint32_t id) {
                    const int k = std::min(kBins - 1, static_cast<int>((centroid(boxes[id], bestAxis) - cb.lo[bestAxis]) * scale));
                    return k < bestSplit;
                });
                mid = static_cast<uint32_t>(it - out.order.begin());
                if (mid == w.first || mid == w.first + w.count)
                    mid = w.first + w.count / 2;
            }
            else
                mid = w.first + w.count / 2;
            const uint32_t left = static_cast<uint32_t>(out.nodes.size());
            out.nodes.push_back({});
            out.nodes.push_back({});
            out.nodes[w.node].a = left;
            out.nodes[w.node].b = left + 1;
            stack.push_back({left + 1, mid, w.first + w.count - mid});
            stack.push_back({left, w.first, mid - w.first});
        }
    }

    namespace
    {
        uint16_t toHalf(float f)
        {
            uint32_t x;
            std::memcpy(&x, &f, 4);
            const uint32_t sign = (x >> 16) & 0x8000u;
            const int32_t e = static_cast<int32_t>((x >> 23) & 0xFFu) - 127 + 15;
            uint32_t m = x & 0x7FFFFFu;
            if (e <= 0) // tiny: zero (the coordinates are moved near 0 first, nothing below 2^-14 matters)
                return static_cast<uint16_t>(sign);
            if (e >= 31)
                return static_cast<uint16_t>(sign | 0x7BFFu); // the largest finite
            m += 0x1000u; // round to nearest
            if (m & 0x800000u)
            {
                m = 0;
                if (e + 1 >= 31)
                    return static_cast<uint16_t>(sign | 0x7BFFu);
                return static_cast<uint16_t>(sign | (static_cast<uint32_t>(e + 1) << 10));
            }
            return static_cast<uint16_t>(sign | (static_cast<uint32_t>(e) << 10) | (m >> 13));
        }

        float bitsOf(uint32_t v)
        {
            float f;
            std::memcpy(&f, &v, 4);
            return f;
        }

        // one triangle of kTriFloats into the BLAS's layout
        void writeTri(const float *t, BvhTri &o)
        {
            for (int k = 0; k < 3; ++k)
            {
                o.v0[k] = t[k];
                o.e1[k] = t[3 + k] - t[k];
                o.e2[k] = t[6 + k] - t[k];
            }
            o.v0[3] = t[9]; // the colour's bits
            o.e1[3] = t[16]; // the alpha mask word's bits
            o.e2[3] = 0.0f;
            // the corners' texture coordinates, moved by whole textures to near 0 (half floats keep their precision)
            const float du = std::floor(std::min({t[10], t[12], t[14]})), dv = std::floor(std::min({t[11], t[13], t[15]}));
            for (int c = 0; c < 3; ++c)
                o.uv[c] = static_cast<uint32_t>(toHalf(t[10 + 2 * c] - du)) | (static_cast<uint32_t>(toHalf(t[11 + 2 * c] - dv)) << 16);
            o.uv[3] = 0;
        }
    }

    void stripTriangles(const uint8_t *vertices, uint32_t stride, uint32_t drawCount, std::vector<float> &tris, const uint32_t *colours,
                        const float *uvs, uint32_t cutout)
    {
        tris.clear();
        if (!vertices || drawCount < 3)
            return;
        auto at = [&](uint32_t i, float p[3]) { std::memcpy(p, vertices + static_cast<size_t>(i) * stride, 12); };
        auto colourOf = [&](uint32_t i) -> float {
            if (!colours)
                return 0.0f;
            uint32_t sum[4] = {};
            for (uint32_t v = i - 2; v <= i; ++v)
                for (int k = 0; k < 4; ++k)
                    sum[k] += (colours[v] >> (8 * k)) & 0xFFu;
            uint32_t packed = 0;
            for (int k = 0; k < 4; ++k)
                packed |= std::min(255u, (sum[k] + 1u) / 3u) << (8 * k);
            packed |= 0x01000000u; // never 0 (none): alpha at least 1
            float f;
            std::memcpy(&f, &packed, 4);
            return f;
        };
        float a[3], b[3], c[3];
        at(0, a);
        at(1, b);
        for (uint32_t i = 2; i < drawCount; ++i)
        {
            at(i, c);
            const float e1[3] = {b[0] - a[0], b[1] - a[1], b[2] - a[2]}, e2[3] = {c[0] - a[0], c[1] - a[1], c[2] - a[2]};
            const float nx = e1[1] * e2[2] - e1[2] * e2[1], ny = e1[2] * e2[0] - e1[0] * e2[2], nz = e1[0] * e2[1] - e1[1] * e2[0];
            const bool finite = std::isfinite(a[0] + a[1] + a[2] + b[0] + b[1] + b[2] + c[0] + c[1] + c[2]);
            if (finite && nx * nx + ny * ny + nz * nz > 1e-12f)
            {
                tris.insert(tris.end(), a, a + 3);
                tris.insert(tris.end(), b, b + 3);
                tris.insert(tris.end(), c, c + 3);
                tris.push_back(colourOf(i));
                for (uint32_t v = i - 2; v <= i; ++v)
                {
                    tris.push_back(uvs ? uvs[v * 2u] : 0.0f);
                    tris.push_back(uvs ? uvs[v * 2u + 1u] : 0.0f);
                }
                tris.push_back(bitsOf(uvs ? cutout : 0u));
            }
            std::memcpy(a, b, 12);
            std::memcpy(b, c, 12);
        }
    }

    bool buildBlas(const std::vector<float> &tris, Blas &out)
    {
        const uint32_t n = static_cast<uint32_t>(tris.size() / kTriFloats);
        out.nodes.clear();
        out.tris.clear();
        out.bounds = Aabb{};
        if (!n)
            return false;
        std::vector<Aabb> boxes(n);
        for (uint32_t i = 0; i < n; ++i)
            for (int v = 0; v < 3; ++v)
                boxes[i].grow(&tris[i * kTriFloats + v * 3]);
        Bvh bvh;
        buildBvh(boxes, 4, bvh);
        out.nodes = std::move(bvh.nodes);
        out.bounds = bvh.bounds;
        out.tris.resize(n);
        for (uint32_t i = 0; i < n; ++i)
        {
            writeTri(&tris[bvh.order[i] * kTriFloats], out.tris[i]);
        }
        return true;
    }

    namespace
    {
        // 10 bits spread to every third bit
        uint32_t spread3(uint32_t v)
        {
            v &= 0x3FFu;
            v = (v | (v << 16)) & 0x030000FFu;
            v = (v | (v << 8)) & 0x0300F00Fu;
            v = (v | (v << 4)) & 0x030C30C3u;
            v = (v | (v << 2)) & 0x09249249u;
            return v;
        }

        struct FastBuild
        {
            const std::vector<Aabb> &boxes;
            const std::vector<uint32_t> &order;
            std::vector<BvhNode> &nodes;
            // the node for order[first .. first + count): a leaf of up to 4, else halves; returns its bounds
            Aabb build(uint32_t at, uint32_t first, uint32_t count)
            {
                Aabb b;
                if (count <= 4)
                {
                    for (uint32_t i = first; i < first + count; ++i)
                        b.grow(boxes[order[i]]);
                    nodes[at].a = first;
                    nodes[at].b = kLeaf | count;
                }
                else
                {
                    const uint32_t left = static_cast<uint32_t>(nodes.size());
                    nodes.push_back({});
                    nodes.push_back({});
                    nodes[at].a = left;
                    nodes[at].b = left + 1;
                    const uint32_t half = count / 2;
                    b.grow(build(left, first, half));
                    b.grow(build(left + 1, first + half, count - half));
                }
                std::memcpy(nodes[at].bmin, b.lo, 12);
                std::memcpy(nodes[at].bmax, b.hi, 12);
                return b;
            }
        };
    }

    bool buildBlasFast(const std::vector<float> &tris, Blas &out)
    {
        const uint32_t n = static_cast<uint32_t>(tris.size() / kTriFloats);
        out.nodes.clear();
        out.tris.clear();
        out.bounds = Aabb{};
        if (!n)
            return false;
        std::vector<Aabb> boxes(n);
        Aabb centres;
        for (uint32_t i = 0; i < n; ++i)
        {
            for (int v = 0; v < 3; ++v)
                boxes[i].grow(&tris[i * kTriFloats + v * 3]);
            const float c[3] = {centroid(boxes[i], 0), centroid(boxes[i], 1), centroid(boxes[i], 2)};
            centres.grow(c);
        }
        // triangles along a Morton curve over their centres: neighbours in the list are neighbours in space
        std::vector<uint64_t> keyed(n);
        for (uint32_t i = 0; i < n; ++i)
        {
            uint32_t code = 0;
            for (int k = 0; k < 3; ++k)
            {
                const float extent = centres.hi[k] - centres.lo[k];
                const float t = extent > 1e-6f ? (centroid(boxes[i], k) - centres.lo[k]) / extent : 0.0f;
                code |= spread3(static_cast<uint32_t>(std::clamp(t, 0.0f, 1.0f) * 1023.0f)) << k;
            }
            keyed[i] = (static_cast<uint64_t>(code) << 32) | i;
        }
        std::sort(keyed.begin(), keyed.end());
        std::vector<uint32_t> order(n);
        for (uint32_t i = 0; i < n; ++i)
            order[i] = static_cast<uint32_t>(keyed[i]);
        out.nodes.reserve(n / 2 + 2);
        out.nodes.push_back({});
        FastBuild fb{boxes, order, out.nodes};
        out.bounds = fb.build(0, 0, n);
        out.tris.resize(n);
        for (uint32_t i = 0; i < n; ++i)
        {
            writeTri(&tris[order[i] * kTriFloats], out.tris[i]);
        }
        return true;
    }

    void relocate(std::vector<BvhNode> &nodes, uint32_t nodeBase, uint32_t itemBase)
    {
        for (BvhNode &n : nodes)
        {
            if (n.b & kLeaf)
                n.a += itemBase;
            else
            {
                n.a += nodeBase;
                n.b += nodeBase;
            }
        }
    }

    namespace
    {
        bool slab(const BvhNode &n, const float o[3], const float inv[3], float tmax, float &tnear)
        {
            float t0 = 0.0f, t1 = tmax;
            for (int k = 0; k < 3; ++k)
            {
                float a = (n.bmin[k] - o[k]) * inv[k], b = (n.bmax[k] - o[k]) * inv[k];
                if (a > b)
                    std::swap(a, b);
                t0 = std::max(t0, a);
                t1 = std::min(t1, b);
            }
            tnear = t0;
            return t0 <= t1;
        }

        float hitTri(const BvhTri &t, const float o[3], const float d[3])
        {
            const float p[3] = {d[1] * t.e2[2] - d[2] * t.e2[1], d[2] * t.e2[0] - d[0] * t.e2[2], d[0] * t.e2[1] - d[1] * t.e2[0]};
            const float det = t.e1[0] * p[0] + t.e1[1] * p[1] + t.e1[2] * p[2];
            if (std::fabs(det) < 1e-12f)
                return -1.0f;
            const float inv = 1.0f / det;
            const float s[3] = {o[0] - t.v0[0], o[1] - t.v0[1], o[2] - t.v0[2]};
            const float u = (s[0] * p[0] + s[1] * p[1] + s[2] * p[2]) * inv;
            if (u < 0.0f || u > 1.0f)
                return -1.0f;
            const float q[3] = {s[1] * t.e1[2] - s[2] * t.e1[1], s[2] * t.e1[0] - s[0] * t.e1[2], s[0] * t.e1[1] - s[1] * t.e1[0]};
            const float v = (d[0] * q[0] + d[1] * q[1] + d[2] * q[2]) * inv;
            if (v < 0.0f || u + v > 1.0f)
                return -1.0f;
            return (t.e2[0] * q[0] + t.e2[1] * q[1] + t.e2[2] * q[2]) * inv;
        }
    }

    float castBlas(const Blas &b, const float o[3], const float d[3], float tmax)
    {
        if (b.nodes.empty())
            return -1.0f;
        const float inv[3] = {1.0f / d[0], 1.0f / d[1], 1.0f / d[2]};
        float best = -1.0f;
        uint32_t stack[64];
        int sp = 0;
        stack[sp++] = 0;
        while (sp)
        {
            const BvhNode &n = b.nodes[stack[--sp]];
            float tn;
            if (!slab(n, o, inv, best >= 0.0f ? best : tmax, tn))
                continue;
            if (n.b & kLeaf)
            {
                for (uint32_t i = n.a; i < n.a + (n.b & ~kLeaf); ++i)
                {
                    const float t = hitTri(b.tris[i], o, d);
                    if (t > 1e-6f && t < (best >= 0.0f ? best : tmax))
                        best = t;
                }
            }
            else if (sp < 62)
            {
                stack[sp++] = n.a;
                stack[sp++] = n.b;
            }
        }
        return best;
    }
}
