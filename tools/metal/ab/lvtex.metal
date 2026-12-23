/* the shaders of lvtex.m */
#include <metal_stdlib>
using namespace metal;

struct Many {
	float4 pos [[position]];
	float4 sum [[flat]];
};

static float4 corner(uint i)
{
	return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);
}

/* eight buffers in each of the two functions: every one adds a number of its own */
vertex Many many_v(uint i [[vertex_id]], constant float &a [[buffer(0)]], constant float &b [[buffer(1)]],
    constant float &c [[buffer(2)]], constant float &d [[buffer(3)]], constant float &e [[buffer(4)]],
    constant float &f [[buffer(5)]], constant float &g [[buffer(6)]], constant float &h [[buffer(7)]])
{
	Many o;
	o.pos = corner(i);
	o.sum = float4(a + b, c + d, e + f, g + h);
	return o;
}
fragment float4 many_f(Many in [[stage_in]], constant float &a [[buffer(0)]], constant float &b [[buffer(1)]],
    constant float &c [[buffer(2)]], constant float &d [[buffer(3)]], constant float &e [[buffer(4)]],
    constant float &f [[buffer(5)]], constant float &g [[buffer(6)]], constant float &h [[buffer(7)]])
{
	return in.sum + float4(a + b, c + d, e + f, g + h);
}

/* a texture read by the vertex function: a cube map, one face for each instance */
vertex Many cube_v(uint i [[vertex_id]], uint n [[instance_id]], texturecube<float> t [[texture(0)]])
{
	constexpr sampler s(filter::nearest);
	const float3 dir[6] = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } };
	const float2 at[3] = { { 0, 0 }, { 2, 0 }, { 0, 2 } };
	Many o;
	const float x0 = -1 + n / 3.0;
	o.pos = float4(x0 + at[i].x / 3, -1 + at[i].y * 2, 0, 1);
	o.sum = t.sample(s, dir[n], level(0));
	return o;
}
fragment float4 sum_f(Many in [[stage_in]])
{
	return in.sum;
}

/* which side of a triangle is seen; its corners as they are (clip space) */
struct Side {
	float4 pos [[position]];
};
vertex Side side_v(uint i [[vertex_id]], constant float4 *p [[buffer(0)]])
{
	return Side{ p[i] };
}
fragment float4 side_f(Side in [[stage_in]], bool front [[front_facing]])
{
	return front ? float4(1, 0, 0, 1) : float4(0, 1, 0, 1);
}

/* depth written by position, then read as a texture */
fragment void none_f(Side in [[stage_in]])
{
}
fragment float4 depth_f(Side in [[stage_in]], depth2d<float> t [[texture(0)]])
{
	return float4(t.read(uint2(in.pos.xy)), 0, 0, 1);
}
fragment float4 tex_f(Side in [[stage_in]], texture2d<float> t [[texture(0)]])
{
	return t.read(uint2(in.pos.xy));
}

/* parameters of 252, 256 and 260 bytes: the driver makes constants of the first 256, the last words are what is looked at */
#define WORDS(N) \
struct Words##N { \
	float w[N]; \
}; \
static float4 ends(constant Words##N &p) \
{ \
	return float4(p.w[0], p.w[1], p.w[(N) - 2], p.w[(N) - 1]); \
} \
vertex Many words##N##_v(uint i [[vertex_id]], constant Words##N &p [[buffer(1)]]) \
{ \
	Many o; \
	o.pos = corner(i); \
	o.sum = ends(p); \
	return o; \
} \
fragment float4 words##N##_f(Many in [[stage_in]], constant Words##N &p [[buffer(1)]]) \
{ \
	return in.sum * 1000 + ends(p); \
} \
kernel void words##N##_k(constant Words##N &p [[buffer(1)]], device float4 *to [[buffer(0)]], uint i [[thread_position_in_grid]]) \
{ \
	to[i] = ends(p); \
}
WORDS(63)
WORDS(64)
WORDS(65)
