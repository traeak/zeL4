// SPDX-License-Identifier: BSD-2-Clause
//
// M17: a triangle whose corners are given with the call, the first red, the second
// green, the third blue, for user/vulkan, which checks the picture (triangle.zig).
// triangle.spv is made of it (zig build test-shaders compares them).

// Not an array: Vulkan allows one here only if every corner that is placed at the same
// time takes the same element (its index has to be "dynamically uniform"). With AMD's
// driver nothing is drawn otherwise.
struct Root
{
    float2 red;
    float2 green;
    float2 blue;
};

[[vk::push_constant]] Root root;

struct Corner
{
    float4 at : SV_Position;
    float3 color : COLOR0;
};

static const float3 colors[3] = { float3(1, 0, 0), float3(0, 1, 0), float3(0, 0, 1) };

// Vulkan's number of the corner. That of Direct3D (SV_VertexID) would need a feature
// of the device.
[shader("vertex")]
Corner corner(uint i : SV_VulkanVertexID)
{
    const float2 corners[3] = { root.red, root.green, root.blue };
    Corner c;
    c.at = float4(corners[i], 0.0, 1.0);
    c.color = colors[i];
    return c;
}

[shader("fragment")]
float4 pixel(Corner c) : SV_Target0
{
    return float4(c.color, 1.0);
}
