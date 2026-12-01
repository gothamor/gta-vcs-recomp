// The native world draw (vcs_hle_world.cpp) as the RSL world draws (vcs_rsl_world.cpp) use it: a world packet's mesh -
// its content key and converted vertices - kept with a recorded geometry block so a replay needs neither the hashing nor
// the conversion. Both are per thread and cover one MSCAL.
#pragma once

#include <cstdint>
#include <vector>

namespace vcs::hleworld
{
    struct WorldMesh
    {
        bool valid = false;
        uint64_t key = 0;
        uint32_t count = 0;
        std::vector<uint8_t> vertices; // count x 32 bytes (vs_world's layout)
    };

    // the next world packet the native handler draws stores its mesh here (it is marked valid when it does)
    void setMeshCapture(WorldMesh *capture);
    // the next world packet takes its mesh from here when it has the same vertex count (the replay of the same block)
    void setMeshHint(const WorldMesh *hint);
    // the game's memory: the ray-traced lighting reads the world cell the draws' matrices are relative to
    void setRdram(uint8_t *rdram);

    // For the ray-traced lighting's world feed (vcs_rt_world.cpp), which rebuilds world packets the game did not draw:
    // a world packet's mesh key as the native draw makes it, from its three streams as the VIF leaves them in VU memory
    // (count qwords each: positions, texture coordinates, colours)
    uint64_t worldMeshKey(const int32_t (*pos)[4], const int32_t (*uv)[4], const int32_t (*col)[4], uint32_t count);
    // an object matrix (4 rows of 4 floats, relative to the current world cell) folded with the world program's position
    // scale / offset (VU 42 / 43) and moved to the map's coordinates, as the native draw gives it to the rays (false: no
    // level loaded)
    bool worldMatrix(const float rows[16], const float scale[4], const float offset[4], float out[12]);
}
