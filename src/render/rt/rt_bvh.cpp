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

    void stripTriangles(const uint8_t *vertices, uint32_t stride, uint32_t drawCount, std::vector<float> &tris)
    {
        tris.clear();
        if (!vertices || drawCount < 3)
            return;
        auto at = [&](uint32_t i, float p[3]) { std::memcpy(p, vertices + static_cast<size_t>(i) * stride, 12); };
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
            }
            std::memcpy(a, b, 12);
            std::memcpy(b, c, 12);
        }
    }

    bool buildBlas(const std::vector<float> &tris9, Blas &out)
    {
        const uint32_t n = static_cast<uint32_t>(tris9.size() / 9);
        out.nodes.clear();
        out.tris.clear();
        out.bounds = Aabb{};
        if (!n)
            return false;
        std::vector<Aabb> boxes(n);
        for (uint32_t i = 0; i < n; ++i)
            for (int v = 0; v < 3; ++v)
                boxes[i].grow(&tris9[i * 9 + v * 3]);
        Bvh bvh;
        buildBvh(boxes, 4, bvh);
        out.nodes = std::move(bvh.nodes);
        out.bounds = bvh.bounds;
        out.tris.resize(n);
        for (uint32_t i = 0; i < n; ++i)
        {
            const float *t = &tris9[bvh.order[i] * 9];
            BvhTri &o = out.tris[i];
            for (int k = 0; k < 3; ++k)
            {
                o.v0[k] = t[k];
                o.e1[k] = t[3 + k] - t[k];
                o.e2[k] = t[6 + k] - t[k];
            }
            o.v0[3] = o.e1[3] = o.e2[3] = 0.0f;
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
