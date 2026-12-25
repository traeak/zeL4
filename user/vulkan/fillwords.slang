// SPDX-License-Identifier: BSD-2-Clause
//
// M17: writes a number of its own into each word of a part of a buffer, for
// user/vulkan, which computes the same. fillwords.spv is made of it (zig build
// test-shaders compares them).

struct Root
{
    uint* words;
    uint seed;
};

[[vk::push_constant]] Root root;

[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint3 at : SV_DispatchThreadID)
{
    root.words[at.x] = (at.x * 0x9e3779b1u) ^ root.seed;
}
