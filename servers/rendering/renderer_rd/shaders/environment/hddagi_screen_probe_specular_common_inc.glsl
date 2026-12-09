const float SPECULAR_BROAD_ROUGHNESS = 0.32;

// A negative raw hit distance stores the quad phase for pixels without their own ray.
ivec2 specular_quad_source(ivec2 pixel, uint phase, ivec2 size) {
	if (phase >= 4u) {
		return min(ivec2((pixel.x & ~1) + int((phase ^ uint(pixel.y)) & 1u), pixel.y), size - 1);
	}
	return min((pixel & ~1) + ivec2(phase & 1u, phase >> 1u), size - 1);
}
