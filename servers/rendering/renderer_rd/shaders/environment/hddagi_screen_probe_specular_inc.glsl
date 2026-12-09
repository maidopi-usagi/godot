#include "hddagi_screen_probe_specular_common_inc.glsl"

#ifdef MODE_SPECULAR_TRACE

vec2 sample_spatially_stratified_r2_sequence(uvec2 position, uint frame_index, uint stream, bool cycle_strata) {
	uvec2 cell = position >> 1u;
	uint lane = (position.x & 1u) | ((position.y & 1u) << 1u);
	uint scramble_frame = cycle_strata ? frame_index >> 2u : frame_index;
	uint phase = cycle_strata ? frame_index & 3u : 0u;
	lane ^= (hash_uvec3(uvec3(cell, scramble_frame ^ stream)) ^ phase) & 3u;
	vec2 stratum = vec2(lane & 1u, lane >> 1u);
	vec2 in_stratum = sample_temporally_permuted_r2_sequence(cell, frame_index, stream);
	return (stratum + in_stratum) * 0.5;
}

mat3 specular_tangent_frame(vec3 normal) {
	vec3 up = abs(normal.z) < 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 tangent = normalize(cross(up, normal));
	return mat3(tangent, cross(normal, tangent), normal);
}

float specular_vndf_cap(vec3 view_local, float alpha, float stretched_view_z) {
	float scale = 1.0 + length(view_local.xy);
	float alpha_squared = alpha * alpha;
	float scale_squared = scale * scale;
	float bound = (1.0 - alpha_squared) * scale_squared /
			max(scale_squared + alpha_squared * view_local.z * view_local.z, 1e-8);
	return bound * stretched_view_z;
}

vec3 sample_bounded_ggx_vndf_reflection(vec3 view_local, float alpha, vec3 stretched_view, float cap, vec2 random_sample) {
	float phi = TAU * random_sample.x;
	float reflected_z_stretched = (1.0 - random_sample.y) * (1.0 + cap) - cap;
	float reflected_xy_length = sqrt(clamp(1.0 - reflected_z_stretched * reflected_z_stretched, 0.0, 1.0));
	vec3 reflected_stretched = vec3(
			reflected_xy_length * cos(phi),
			reflected_xy_length * sin(phi),
			reflected_z_stretched);

	vec3 microfacet_stretched = stretched_view + reflected_stretched;
	vec3 microfacet_normal = normalize(vec3(alpha * microfacet_stretched.xy, microfacet_stretched.z));
	return reflect(-view_local, microfacet_normal);
}

const float SPECULAR_INVALID_VIEW_Z = 65505.0;
const float SPECULAR_RADIANCE_MAX = 40.0;
const float SPECULAR_MIN_GGX_ALPHA = 0.001;

#ifdef MODE_SPECULAR_EMITTERS

// Both sampling densities omit the common 1 / (2 * PI) factor.
float specular_vndf_density(vec3 v, vec3 l, float alpha, float stretch, float span) {
	float a2 = alpha * alpha;
	vec3 h = v + l;
	float d = dot(h.xy, h.xy) + a2 * h.z * h.z;
	float cap_z = (2.0 * a2 * dot(v, h) * h.z / max(d, 1e-10) - v.z) / stretch;
	if (l.z <= 1e-5 || cap_z < 1.0 - span) {
		return 0.0;
	}
	float ratio = dot(h, h) / max(d, 1e-10);
	return a2 * ratio * ratio / (span * stretch);
}

float specular_sample_emitters(ivec2 pixel, vec2 previous_pixel, vec3 position, mat3 tangent_frame, vec3 v, float alpha, float stretch, float span, bool retried, inout vec3 ray) {
	ivec2 base = ivec2(floor(previous_pixel / float(SCREEN_PROBE_EMITTER_TILE_SIZE) - 0.5));
	ivec2 limit = imageSize(specular_previous_emitters) - 1;
	mat3 world_to_local = transpose(mat3(scene_data.cam_transform) * tangent_frame);
	vec3 origin = mat3(scene_data.cam_transform) * position;
	vec3 normal = mat3(scene_data.cam_transform) * tangent_frame[2];
	origin.y *= hddagi.y_mult;
	normal.y *= hddagi.y_mult;
	float dominant = max(max(abs(normal.x), abs(normal.y)), abs(normal.z));
	origin += normal * (params.normal_bias / (dominant * hddagi.cascades[0].to_cell));
	vec4 cones[4];
	vec4 weights = vec4(0.0);
	for (int i = 0; i < 4; i++) {
		ivec2 cell = clamp(base + ivec2(i & 1, i >> 1), ivec2(0), limit);
		uint key = imageLoad(specular_previous_emitters, cell).r;
		cones[i] = vec4(0.0);
		if (key == 0u) {
			continue;
		}
		uint cascade = (key >> 21u) & 7u;
		ivec3 wrapped = ivec3((uvec3(key) >> uvec3(0, 7, 14)) & 127u);
		ivec3 hit = (wrapped - hddagi.cascades[cascade].region_world_offset * HDDAGI_REGION_SIZE) & (hddagi.grid_size - 1);
		vec3 face = vec3(hddagi_axis_direction((key >> 24u) & 7u));
		vec3 delta = vec3(hit) + 0.5 + 0.5 * face - (origin - hddagi.cascades[cascade].position) * hddagi.cascades[cascade].to_cell;
		delta.y /= hddagi.y_mult;
		float dist2 = dot(delta, delta);
		if (dist2 < 4.0) {
			continue;
		}
		vec3 axis = world_to_local * (delta * inversesqrt(dist2));
		float cone_height = clamp(1.05 / dist2, 0.00001, 0.16);
		cones[i] = vec4(axis, cone_height);
		float intensity = exp2(float(key >> 27u) * 0.5 - 11.0);
		weights[i] = sqrt(intensity * cone_height * specular_vndf_density(v, axis, alpha, stretch, span));
	}
	vec3 cdf = vec3(weights.x, weights.x + weights.y, weights.x + weights.y + weights.z);
	float total = cdf.z + weights.w;
	if (!(total > 1e-5)) {
		return 1.0;
	}
	float probability = min(0.15, total * 0.66);
	float pick = uint_to_unit_float(hash_uvec3(uvec3(pixel, params.frame_index ^ 0xcf230b6du)));
	if (pick < probability) {
		float threshold = min(pick / probability, 0.9999998) * total;
		int index = int(threshold >= cdf.x) + int(threshold >= cdf.y) + int(threshold >= cdf.z);
		vec4 cone = cones[index];
		vec2 u = sample_temporally_permuted_r2_sequence(uvec2(pixel), params.frame_index, 0x8c836f13u);
		float z = 1.0 - u.y * cone.w;
		float phi = TAU * u.x;
		ray = specular_tangent_frame(cone.xyz) * vec3(vec2(cos(phi), sin(phi)) * sqrt(max(0.0, 1.0 - z * z)), z);
	} else if (retried) {
		// Only the first VNDF draw competes with the emitter proposal.
		return 1.0 / (1.0 - probability);
	}
	float density = 0.0;
	for (int i = 0; i < 4; i++) {
		if (dot(ray, cones[i].xyz) >= 1.0 - cones[i].w) {
			density += weights[i] / max(cones[i].w, 1e-6);
		}
	}
	if (density == 0.0 && pick >= probability) {
		return 1.0 / (1.0 - probability);
	}
	float ggx = specular_vndf_density(v, ray, alpha, stretch, span);
	return ggx / max(mix(ggx, density / total, probability), 1e-10);
}
#endif

bool specular_load_surface(ivec2 screen_position, out float r_depth, out vec3 r_normal, out float r_roughness, out bool r_dynamic) {
	vec4 normal_roughness = texelFetch(sampler2D(detail_normal_roughness_buffer, linear_sampler), screen_position, 0);
	float encoded_roughness = normal_roughness.w > 0.5 ? 1.0 - normal_roughness.w : normal_roughness.w;
	r_roughness = clamp(encoded_roughness * (255.0 / 127.0), 0.0, 1.0);
	r_depth = texelFetch(sampler2D(specular_depth_buffer, linear_sampler), screen_position, 0).r;
	if (r_depth <= 0.0) {
		return false;
	}
	r_dynamic = screen_probe_dynamic_receiver(screen_position, normal_roughness.w);
	return decode_normal(normal_roughness.xyz, r_normal);
}

bool specular_clip_to_uv(vec4 clip_position, out vec2 r_uv) {
	if (!(clip_position.w > 1e-6) || any(isnan(clip_position)) || any(isinf(clip_position))) {
		r_uv = vec2(0.0);
		return false;
	}
	r_uv = clip_position.xy / clip_position.w * 0.5 + 0.5;
	return !any(isnan(r_uv)) && !any(isinf(r_uv));
}

float specular_reconnect_world_hit(vec3 origin, vec3 direction, float hit_distance, float cell_size, out vec3 r_sample_position, out float r_distance, out float r_border_distance) {
	r_border_distance = 0.0;
	mat4 projection = scene_data.projection[params.view_index];
	vec3 estimate = origin + direction * hit_distance;
	vec2 uv;
	if (hit_distance <= 0.0 || !specular_clip_to_uv(projection * vec4(estimate, 1.0), uv)) {
		return 0.0;
	}
	vec2 size = vec2(params.screen_size);
	vec2 margin = min(2.0 / size, vec2(0.5));
	vec2 anchor_uv = clamp(uv, margin, 1.0 - margin);
	float border_width = 0.08 * min(size.x, size.y);
	if (length((uv - anchor_uv) * size) >= border_width) {
		return 0.0;
	}
	ivec2 pixel = ivec2(anchor_uv * size);
	float depth;
	vec3 normal;
	float roughness;
	bool dynamic;
	if (!specular_load_surface(pixel, depth, normal, roughness, dynamic)) {
		return 0.0;
	}
	vec3 surface = compute_view_position(vec3((vec2(pixel) + 0.5) / size, depth));
	float facing = -dot(normal, direction);
	float plane_offset = dot(estimate - surface, normal);
	if (facing <= 0.05 || abs(plane_offset) > 1.5 * cell_size) {
		return 0.0;
	}
	r_distance = hit_distance + plane_offset / facing;
	if (r_distance <= 0.0 || abs(r_distance - hit_distance) > 3.0 * cell_size) {
		return 0.0;
	}
	vec3 endpoint = origin + direction * r_distance;
	if (!specular_clip_to_uv(projection * vec4(endpoint, 1.0), uv)) {
		return 0.0;
	}
	anchor_uv = clamp(uv, margin, 1.0 - margin);
	pixel = ivec2(anchor_uv * size);
	depth = texelFetch(sampler2D(specular_depth_buffer, linear_sampler), pixel, 0).r;
	if (depth <= 0.0) {
		return 0.0;
	}
	vec3 visible = compute_view_position(vec3((vec2(pixel) + 0.5) / size, depth));
	if (all(equal(anchor_uv, uv))) {
		r_sample_position = endpoint;
		return float(abs(visible.z - endpoint.z) <= clamp(abs(endpoint.z) * 0.004, 0.04, 0.25));
	}
	if (dynamic || roughness < 0.6 || abs(dot(visible - endpoint, normal)) > 0.15 * cell_size) {
		return 0.0;
	}

	r_sample_position = visible;
	r_border_distance = length((anchor_uv - uv) * size);
	float offset = max(r_border_distance / border_width, length(visible - endpoint) / (4.0 * cell_size));
	return 1.0 - smoothstep(0.0, 1.0, offset);
}

float specular_contact_confidence(vec3 origin, vec3 direction, vec3 endpoint, vec3 endpoint_normal) {
	mat4 projection = scene_data.projection[params.view_index];
	float pixel_scale = projection[3][3] == 1.0 ? 1.0 : abs(origin.z);
	float pixel_size = 2.0 * pixel_scale / (abs(projection[1][1]) * float(params.screen_size.y));
	float contact_range = max(0.16, 18.0 * pixel_size);
	vec3 hit_offset = endpoint - origin;
	float ray_distance = dot(hit_offset, direction);
	if (ray_distance >= contact_range) {
		return 1.0;
	}

	// The traversal thickness can accept a near hit even when the ray misses its surface.
	float incidence = -dot(direction, endpoint_normal);
	float plane_distance = -dot(hit_offset, endpoint_normal) / incidence;
	float receiver_exclusion = specular_receiver_exclusion(origin.z);
	vec3 screen_intersection;
	vec3 screen_endpoint;
	float confidence = 0.0;
	if (plane_distance > receiver_exclusion && detail_trace_project(origin + direction * plane_distance, screen_intersection) &&
			detail_trace_project(endpoint, screen_endpoint)) {
		float pixel_error = length((screen_intersection.xy - screen_endpoint.xy) * vec2(params.screen_size));
		float coverage = 1.0 - smoothstep(0.75, 1.75, pixel_error);
		float separation = smoothstep(receiver_exclusion, receiver_exclusion + max(0.005, pixel_size), plane_distance);
		confidence = coverage * separation * smoothstep(0.02, 0.15, incidence);
	}
	return mix(confidence, 1.0, smoothstep(contact_range * 0.35, contact_range, ray_distance));
}

float specular_sample_screen_radiance(vec3 current_view, bool reconnected, float border_distance, out vec3 r_radiance) {
	r_radiance = vec3(0.0);
	vec3 endpoint_world = (scene_data.cam_transform * vec4(current_view, 1.0)).xyz;
	vec3 previous_view = (scene_data.previous_cam_inv_transform * vec4(endpoint_world, 1.0)).xyz;
	mat4 previous_projection = scene_data.previous_projection[params.view_index];
	vec4 previous_clip = previous_projection * vec4(previous_view, 1.0);
	vec2 current_raster_uv;
	vec2 previous_raster_uv;
	if (!specular_clip_to_uv(scene_data.projection[params.view_index] * vec4(current_view, 1.0), current_raster_uv) ||
			!specular_clip_to_uv(previous_clip, previous_raster_uv)) {
		return 0.0;
	}
	float expected_previous_depth = previous_clip.z / previous_clip.w;
	if (isnan(expected_previous_depth) || isinf(expected_previous_depth) || expected_previous_depth < 0.0 || expected_previous_depth > 1.0) {
		return 0.0;
	}

	ivec2 history_size = params.screen_size;

	ivec2 endpoint_pixel = clamp(ivec2(floor(current_raster_uv * vec2(params.screen_size))), ivec2(0), params.screen_size - ivec2(1));
	float endpoint_roughness_dynamic = texelFetch(sampler2D(detail_normal_roughness_buffer, linear_sampler), endpoint_pixel, 0).a;
	bool dynamic_endpoint = endpoint_roughness_dynamic > 0.5;
	vec2 history_uv = previous_raster_uv;
	float object_motion_pixels = 0.0;
	if ((params.flags & SCREEN_PROBE_FLAG_DIRECTIONAL_MOTION_VALID) != 0u) {
		vec2 endpoint_velocity = texelFetch(sampler2D(specular_velocity_buffer, linear_sampler), endpoint_pixel, 0).xy;
		if (!any(isnan(endpoint_velocity)) && !any(isinf(endpoint_velocity))) {
			history_uv = current_raster_uv + endpoint_velocity + (scene_data.taa_jitter_uv.zw - scene_data.taa_jitter_uv.xy);
			object_motion_pixels = length((history_uv - previous_raster_uv) * vec2(history_size));
		}
	} else if (dynamic_endpoint) {
		return 0.0;
	}

	vec2 half_texel = 0.5 / vec2(history_size);
	if (any(lessThan(history_uv, half_texel)) || any(greaterThan(history_uv, vec2(1.0) - half_texel))) {
		return 0.0;
	}
	float motion_confidence = mix(1.0, 0.2, smoothstep(1.0, 24.0, object_motion_pixels));
	if (dynamic_endpoint) {
		motion_confidence *= 0.9;
	}
	if (!(motion_confidence >= 0.75)) {
		return 0.0;
	}
	ivec2 previous_depth_position = clamp(ivec2(floor(history_uv * vec2(history_size))), ivec2(0), history_size - ivec2(1));
	float actual_previous_depth = texelFetch(sampler2D(specular_previous_depth_buffer, linear_sampler), previous_depth_position, 0).r;
	// Convert the view-space history tolerance to device depth for this projection.
	float depth_per_meter = abs(previous_projection[2][2] - expected_previous_depth * previous_projection[2][3]) / previous_clip.w;
	float depth_tolerance = max(2e-7, depth_per_meter * max(0.04, abs(previous_view.z) * 0.01));
	if (actual_previous_depth <= 0.0 || !(abs(actual_previous_depth - expected_previous_depth) < depth_tolerance)) {
		return 0.0;
	}

	vec3 screen_radiance = textureLod(sampler2D(specular_screen_radiance_buffer, linear_sampler), history_uv, 0.0).rgb;
	if (any(isnan(screen_radiance)) || any(isinf(screen_radiance)) || any(lessThan(screen_radiance, vec3(0.0)))) {
		return 0.0;
	}
	float exposure_scale = clamp(params.specular_eye_offset_exposure.w, 1.0 / 16.0, 16.0);
	r_radiance = screen_radiance * exposure_scale;
	vec2 edge_texels = min(min(history_uv, 1.0 - history_uv), min(current_raster_uv, 1.0 - current_raster_uv)) * vec2(history_size);
	float edge_weight = smoothstep(0.5, max(2.0, 0.025 * float(min(history_size.x, history_size.y))), min(edge_texels.x, edge_texels.y));
	if (!reconnected || (edge_weight == 1.0 && border_distance == 0.0)) {
		return edge_weight;
	}
	if (dynamic_endpoint || endpoint_roughness_dynamic < 0.6 * (127.0 / 255.0)) {
		return border_distance > 0.0 ? 0.0 : edge_weight;
	}
	// Extend low-frequency lighting across the edge only while the visible patch agrees.
	vec2 span = sign(0.5 - history_uv) * clamp(border_distance, 8.0, 24.0) / vec2(history_size);
	vec3 x_sample = textureLod(sampler2D(specular_screen_radiance_buffer, linear_sampler), history_uv + vec2(span.x, 0.0), 0.0).rgb;
	vec3 y_sample = textureLod(sampler2D(specular_screen_radiance_buffer, linear_sampler), history_uv + vec2(0.0, span.y), 0.0).rgb;
	vec3 diagonal_sample = textureLod(sampler2D(specular_screen_radiance_buffer, linear_sampler), history_uv + span * vec2(0.5, 1.5), 0.0).rgb;
	vec3 lo = min(min(screen_radiance, x_sample), min(y_sample, diagonal_sample));
	vec3 hi = max(max(screen_radiance, x_sample), max(y_sample, diagonal_sample));
	vec3 contrast = (hi - lo) / max(hi, vec3(1e-5));
	float agreement = 1.0 - smoothstep(0.05, 0.2, max(contrast.x, max(contrast.y, contrast.z)));
	return border_distance > 0.0 ? agreement : mix(edge_weight, 1.0, agreement);
}

vec3 specular_view_direction(vec3 view_position) {
	vec3 eye_to_surface = view_position - params.specular_eye_offset_exposure.xyz;
	float eye_distance_squared = dot(eye_to_surface, eye_to_surface);
	return scene_data.projection[params.view_index][3][3] != 1.0 && eye_distance_squared > 1e-10 ? -eye_to_surface * inversesqrt(eye_distance_squared) : vec3(0.0, 0.0, 1.0);
}

vec4 specular_trace_ray(ivec2 screen_position, float origin_depth, vec3 origin_normal, vec3 view_position, vec3 ray_direction, bool dynamic_surface, bool broad, out bool screen_radiance_used) {
	vec3 screen_radiance = vec3(0.0);
	float screen_weight = 0.0;
	float screen_distance = 0.0;
	bool screen_history_valid = (params.flags & SCREEN_PROBE_FLAG_SPECULAR_SCREEN_RADIANCE_VALID) != 0u;
	if (screen_history_valid && !broad) {
		vec3 endpoint;
		vec3 endpoint_normal;
		if (trace_screen_detail(view_position, ray_direction, SCREEN_PROBE_SPECULAR_DETAIL_TRACE_MAX_DISTANCE, endpoint, endpoint_normal)) {
			float confidence = dynamic_surface ? specular_contact_confidence(view_position, ray_direction, endpoint, endpoint_normal) : 1.0;
			if (confidence > 1e-4) {
				screen_weight = confidence * specular_sample_screen_radiance(endpoint, false, 0.0, screen_radiance);
				if (screen_weight > 0.0) {
					screen_distance = length(endpoint - view_position);
				}
			}
		}
	}

	vec3 traced_radiance = screen_radiance;
	float hit_distance = screen_distance;
	if (screen_weight < 1.0) {
		vec3 world_radiance;
		float world_distance;
		float cell_size;
		if (trace_hddagi_radiance(screen_position, origin_depth, origin_normal, ray_direction, world_radiance, world_distance, cell_size)) {
			vec3 sample_position;
			float refined_distance;
			float border_distance;
			float match = screen_history_valid ? specular_reconnect_world_hit(view_position, ray_direction, world_distance, cell_size, sample_position, refined_distance, border_distance) : 0.0;
			if (match > screen_weight && (screen_distance == 0.0 || abs(refined_distance - screen_distance) <= cell_size)) {
				vec3 recovered_radiance;
				float recovered_weight = match * specular_sample_screen_radiance(sample_position, true, border_distance, recovered_radiance);
				if (recovered_weight > screen_weight) {
					screen_weight = recovered_weight;
					screen_radiance = recovered_radiance;
					screen_distance = refined_distance;
				}
			}
		} else {
			world_radiance = sample_environment(ray_direction);
			world_distance = 65504.0;
		}
		traced_radiance = mix(world_radiance * hddagi.energy, screen_radiance, screen_weight);
		hit_distance = screen_weight >= 0.5 ? screen_distance : world_distance;
	}
	screen_radiance_used = screen_weight >= 0.5;

	vec4 radiance_hit_distance = vec4(traced_radiance, hit_distance);
	if (any(isnan(radiance_hit_distance)) || any(isinf(radiance_hit_distance))) {
		radiance_hit_distance = vec4(0.0);
	} else {
		radiance_hit_distance.rgb = max(radiance_hit_distance.rgb, vec3(0.0));
		float maximum_radiance_component = max(radiance_hit_distance.r, max(radiance_hit_distance.g, radiance_hit_distance.b));
		if (maximum_radiance_component > SPECULAR_RADIANCE_MAX) {
			radiance_hit_distance.rgb *= SPECULAR_RADIANCE_MAX / maximum_radiance_component;
		}
		radiance_hit_distance.a = clamp(radiance_hit_distance.a, 0.0, 65504.0);
	}
	return radiance_hit_distance;
}

#ifdef MODE_SPECULAR_RETRACE
void specular_retrace_main() {
	uint group = gl_WorkGroupID.y * gl_NumWorkGroups.x + gl_WorkGroupID.x;
	uint index = group * gl_WorkGroupSize.x * gl_WorkGroupSize.y + gl_LocalInvocationIndex;
	if (index >= imageLoad(specular_retrace_queue, ivec2(0)).x) {
		return;
	}
	uint width = uint(imageSize(specular_retrace_queue).x);
	uint key = imageLoad(specular_retrace_queue, ivec2(index % width, index / width + 1u)).x;
	int address = int(key & 0x7fffffffu);
	ivec2 pixel = ivec2(address % params.screen_size.x, address / params.screen_size.x);
	float depth;
	vec3 normal;
	float roughness;
	bool dynamic_surface;
	if (!specular_load_surface(pixel, depth, normal, roughness, dynamic_surface)) {
		return;
	}
	vec3 position = compute_view_position(vec3((vec2(pixel) + 0.5) / vec2(params.screen_size), depth));
	vec3 view = specular_view_direction(position);
	if (dot(view, normal) <= 1e-5) {
		return;
	}

	bool screen_hit;
	vec3 radiance = specular_trace_ray(pixel, depth, normal, position, reflect(-view, normal), dynamic_surface, roughness >= SPECULAR_BROAD_ROUGHNESS, screen_hit).rgb;
	if (roughness > 0.14) {
		// Only even/even pixels are safe to read because they never enter the retrace queue.
		const vec3 luma = vec3(0.2126, 0.7152, 0.0722);
		vec3 nearby = vec3(0.0);
		for (int i = 0; i < 4; i++) {
			ivec2 tap = min((pixel >> 1) + ivec2(i & 1, i >> 1), (params.screen_size - 1) >> 1);
			nearby += rgbe_decode(imageLoad(reflection_output, tap * 2).r);
		}
		float limit = (0.006 + 0.45 * dot(nearby, luma)) / max(smoothstep(0.14, 0.32, roughness), 0.001);
		radiance *= min(1.0, limit / max(1e-6, dot(radiance, luma)));
	}
	if ((key & 0x80000000u) == 0u) {
		vec3 filtered = rgbe_decode(imageLoad(reflection_output, pixel).r);
		float weight = 1.0 - 0.55 * smoothstep(0.08, 0.26, roughness) - 0.30 * smoothstep(0.26, 0.4, roughness);
		radiance = mix(filtered, radiance, weight);
	} else {
		vec4 blend = imageLoad(reflection_blend, pixel);
		blend.g = 1.0;
		imageStore(reflection_blend, pixel, blend);
	}
	imageStore(reflection_output, pixel, uvec4(rgbe_encode(radiance)));
}
#else
vec4 specular_pack_normal_roughness(vec3 world_normal, float roughness, bool screen_radiance_used) {
	float maximum_component = max(abs(world_normal.x), max(abs(world_normal.y), abs(world_normal.z)));
	world_normal /= max(maximum_component, 1e-6);
	float roughness_bin = floor(clamp(roughness, 0.0, 1.0) * 127.0 + 0.5);
	float packed_roughness_source = (roughness_bin + (screen_radiance_used ? 128.0 : 0.0)) / 255.0;
	return vec4(world_normal * 0.5 + 0.5, packed_roughness_source);
}

void specular_clear_surface(ivec2 pixel) {
	imageStore(raw_radiance_output, pixel, vec4(0.0));
	imageStore(specular_normal_roughness_output, pixel, vec4(0.5, 0.5, 0.5, 0.0));
	imageStore(specular_view_z_output, pixel, vec4(SPECULAR_INVALID_VIEW_Z));
}

void specular_store_guides(ivec2 output_position, bool dynamic_surface, vec3 view_position, vec3 view_normal, float roughness, bool screen_radiance_used) {
	vec3 world_normal = mat3(scene_data.cam_transform) * view_normal;
	bool dynamic = dynamic_surface && (params.flags & SCREEN_PROBE_FLAG_DIRECTIONAL_MOTION_VALID) != 0u;
	float view_z = dynamic ? -abs(view_position.z) : abs(view_position.z);
	imageStore(specular_normal_roughness_output, output_position, specular_pack_normal_roughness(world_normal, roughness, screen_radiance_used));
	imageStore(specular_view_z_output, output_position, vec4(view_z));
}

void specular_trace_main() {
	ivec2 output_position = ivec2(gl_GlobalInvocationID.xy);
	ivec2 output_size = imageSize(raw_radiance_output);
	bool half_size = any(notEqual(output_size, params.screen_size));
	if (!half_size && all(lessThan(gl_WorkGroupID.xy | 1u, gl_NumWorkGroups.xy))) {
		output_position = ivec2((gl_WorkGroupID.xy & ~1u) * gl_WorkGroupSize.xy + gl_LocalInvocationID.xy * 2u + (gl_WorkGroupID.xy & 1u));
	}
	if (any(greaterThanEqual(output_position, output_size))) {
		return;
	}

	float origin_depth;
	vec3 origin_normal;
	float roughness;
	bool dynamic_surface;
	ivec2 screen_position = half_size ? output_position * 2 : output_position;
	bool normal_valid = specular_load_surface(screen_position, origin_depth, origin_normal, roughness, dynamic_surface);
	bool broad = roughness >= SPECULAR_BROAD_ROUGHNESS;
	if (!(origin_depth > 0.0)) {
		specular_clear_surface(output_position);
		return;
	}

	vec2 origin_uv = (vec2(screen_position) + 0.5) / vec2(params.screen_size);
	vec3 view_position = compute_view_position(vec3(origin_uv, origin_depth));
	vec3 view_direction = specular_view_direction(view_position);

	float normal_dot_view = normal_valid ? dot(origin_normal, view_direction) : 0.0;
	if (!(normal_dot_view > 1e-5)) {
		vec3 geometric_normal;
		if (!broad || !(normal_dot_view > -0.5) ||
				!detail_trace_geometric_normal(screen_position, view_position, vec3(0.0), false, geometric_normal) ||
				!(dot(geometric_normal, view_direction) > 1e-5) ||
				(normal_valid && !(dot(geometric_normal, origin_normal) > 0.5))) {
			specular_clear_surface(output_position);
			return;
		}
		origin_normal = normal_valid ? normalize(origin_normal + view_direction * (0.001 - normal_dot_view)) : geometric_normal;
	}

	bool checkerboard = (params.flags & SCREEN_PROBE_FLAG_SPECULAR_CHECKERBOARD) != 0u;
	uint phase = checkerboard ? 4u + (params.frame_index & 1u) : params.frame_index & 3u;
	ivec2 representative = specular_quad_source(output_position, phase, output_size);
	bool interleaved = broad && (params.flags & SCREEN_PROBE_FLAG_INTERLEAVED_SPECULAR) != 0u;
	bool use_emitters = broad && (params.flags & SCREEN_PROBE_FLAG_EMITTER_HISTORY_VALID) != 0u;
	vec2 previous_pixel = vec2(screen_position) + 0.5;
	if ((interleaved || use_emitters) && (params.flags & SCREEN_PROBE_FLAG_DIRECTIONAL_MOTION_VALID) != 0u) {
		vec2 velocity = texelFetch(sampler2D(specular_velocity_buffer, linear_sampler), screen_position, 0).xy;
		previous_pixel += velocity * vec2(params.screen_size);
		vec2 previous = origin_uv + clamp(velocity * 1.5, vec2(-0.05), vec2(0.05));
		bool on_screen = all(greaterThanEqual(previous, vec2(0.0))) && all(lessThan(previous, vec2(1.0)));
		interleaved = interleaved && on_screen;
		use_emitters = use_emitters && on_screen;
	}
	if (interleaved && any(notEqual(output_position, representative))) {
		float sample_depth;
		vec3 sample_normal;
		float sample_roughness;
		bool sample_dynamic;
		if (specular_load_surface(representative, sample_depth, sample_normal, sample_roughness, sample_dynamic) &&
				sample_dynamic == dynamic_surface && sample_roughness >= SPECULAR_BROAD_ROUGHNESS &&
				abs(roughness - sample_roughness) < 0.10 && dot(sample_normal, origin_normal) > 0.92) {
			vec3 sample_position = compute_view_position(vec3((vec2(representative) + 0.5) / vec2(params.screen_size), sample_depth));
			float plane_error = abs(dot(sample_position - view_position, origin_normal));
			vec3 sample_view = scene_data.projection[params.view_index][3][3] != 1.0 ? params.specular_eye_offset_exposure.xyz - sample_position : view_direction;
			if (plane_error <= 0.012 * max(-view_position.z, 1.0) && dot(sample_normal, sample_view) > 0.001 * length(sample_view)) {
				imageStore(raw_radiance_output, output_position, vec4(0.0, 0.0, 0.0, -1.0 - float(phase)));
				specular_store_guides(output_position, dynamic_surface, view_position, origin_normal, roughness, false);
				return;
			}
		}
	}

	vec3 ray_direction = reflect(-view_direction, origin_normal);
	float ray_weight = 1.0;
	if (roughness >= 0.001) {
		mat3 tangent_frame = specular_tangent_frame(origin_normal);
		vec3 view_local = transpose(tangent_frame) * view_direction;
		view_local.z = max(view_local.z, 1e-5);
		view_local = normalize(view_local);
		uint specular_stream = 0x53504543u ^ (params.view_index * 0x9e3779b9u);
		vec3 ray_local = vec3(0.0);
		bool valid_ray = false;
		float alpha = clamp(roughness * roughness, SPECULAR_MIN_GGX_ALPHA, 1.0);
		vec3 stretched = vec3(alpha * view_local.xy, view_local.z);
		vec3 stretched_view = normalize(stretched);
		float cap = specular_vndf_cap(view_local, alpha, stretched_view.z);
		uvec2 sample_pixel = interleaved && all(equal(output_position, representative)) ? uvec2(output_position) >> uvec2(1u, checkerboard ? 0u : 1u) : uvec2(output_position);
		float tail = mix(0.9, 1.0, smoothstep(0.30, 0.60, roughness));
		bool retried = false;
		for (uint attempt = 0u; attempt < 8u; attempt++) {
			uint attempt_stream = specular_stream ^ (attempt * 0x85ebca6bu);
			vec2 random_sample = sample_spatially_stratified_r2_sequence(sample_pixel, params.frame_index, attempt_stream, dynamic_surface || broad);
			random_sample.y *= tail;
			ray_local = sample_bounded_ggx_vndf_reflection(view_local, alpha, stretched_view, cap, random_sample);
			valid_ray = ray_local.z > 1e-5 && !any(isnan(ray_local)) && !any(isinf(ray_local));
			if (valid_ray) {
				break;
			}
			retried = true;
		}
#ifdef MODE_SPECULAR_EMITTERS
		if (use_emitters &&
				all(greaterThanEqual(previous_pixel, vec2(0.0))) && all(lessThan(previous_pixel, vec2(params.screen_size)))) {
			ray_weight = specular_sample_emitters(output_position, previous_pixel, view_position, tangent_frame, view_local, alpha, length(stretched), (1.0 + cap) * tail, retried, ray_local);
		}
#endif
		if (!valid_ray || !(ray_weight > 0.0)) {
			imageStore(raw_radiance_output, output_position, vec4(0.0));
			specular_store_guides(output_position, dynamic_surface, view_position, origin_normal, roughness, false);
			return;
		}
		ray_direction = normalize(tangent_frame * ray_local);
	}

	bool screen_hit;
	vec4 radiance_hit_distance = specular_trace_ray(screen_position, origin_depth, origin_normal, view_position, ray_direction, dynamic_surface, broad, screen_hit);
	specular_store_guides(output_position, dynamic_surface, view_position, origin_normal, roughness, screen_hit);
	radiance_hit_distance.rgb *= ray_weight;
	imageStore(raw_radiance_output, output_position, radiance_hit_distance);
}
#endif

#endif

#ifdef MODE_SPECULAR_APPLY

#ifdef MODE_SPECULAR_UPSCALE
const uint RETRACE_TILE_PIXELS = gl_WorkGroupSize.x * gl_WorkGroupSize.y;
const uint RETRACE_MASK_WORDS = RETRACE_TILE_PIXELS / 32u;
shared uint retrace_masks[2 * RETRACE_MASK_WORDS];
uint retrace_priority = 0u;
bool retrace_missing = false;

bool specular_upsample(ivec2 pixel, out vec3 radiance) {
	float depth = texelFetch(sampler2D(specular_full_depth, specular_nearest_sampler), pixel, 0).r;
	vec4 surface = texelFetch(sampler2D(specular_full_normal_roughness, specular_nearest_sampler), pixel, 0);
	vec3 normal;
	if (depth <= 0.0 || !decode_normal(surface.xyz, normal)) {
		return false;
	}
	bool dynamic = (params.flags & SCREEN_PROBE_FLAG_DIRECTIONAL_MOTION_VALID) != 0u && screen_probe_dynamic_receiver(pixel, surface.a);
	float roughness = min(surface.a, 1.0 - surface.a) * (255.0 / 127.0);
	float broad = smoothstep(0.10, 0.55, roughness);
	vec3 world_normal = mat3(scene_data.cam_transform) * normal;
	mat4 inv_proj = scene_data.inv_projection[params.view_index];
	vec2 texel = 2.0 / vec2(params.screen_size);
	vec4 h = inv_proj * vec4((vec2(pixel) + 0.5) * texel - 1.0, depth, 1.0);
	vec3 position = h.xyz / h.w;
	bool ortho = scene_data.projection[params.view_index][3][3] == 1.0;
	vec2 slope = texel * vec2(inv_proj[0].x, inv_proj[1].y) * normal.xy;
	float dz = ortho ? -normal.z : dot(position, normal) / max(-position.z, 1e-5);
	float tolerance = max(0.003, 0.009 * -position.z);
	ivec2 base = pixel >> 1;
	vec2 fraction = vec2(pixel & 1) * 0.5;
	ivec2 limit = (params.screen_size - 1) >> 1;
	vec4 sum = vec4(0.0);
	for (int i = 0; i < 12; i++) {
		if (i == 4 && sum.w > 0.05) {
			break;
		}
		ivec2 corner = ivec2(i & 1, (i >> 1) & 1);
		if (i >= 4) {
			ivec2 margin = ivec2(corner.x * 3 - 1, corner.y);
			corner = i < 8 ? margin : margin.yx;
		}
		ivec2 tap = clamp(base + corner, ivec2(0), limit);
		ivec2 coord = tap * 2;
		float signed_z = texelFetch(sampler2D(specular_view_z_input, specular_nearest_sampler), tap, 0).r;
		vec4 guide = texelFetch(sampler2D(specular_normal_roughness_input, specular_nearest_sampler), tap, 0);
		float z = abs(signed_z);
		vec3 tap_normal = normalize(guide.xyz * 2.0 - 1.0);
		float tap_roughness = mod(round(guide.w * 255.0), 128.0) / 127.0;
		float distance_to_plane = abs(dz * (z + position.z) + dot(slope, vec2(coord - pixel)) * (ortho ? 1.0 : z));
		float plane_error = distance_to_plane / tolerance;
		float normal_cosine = dot(tap_normal, world_normal);
		float normal_error = max(0.0, 1.0 - normal_cosine);
		float roughness_error = abs(tap_roughness - roughness);
		float error = plane_error * plane_error * 2.0 + normal_error * mix(240.0, 23.0, broad) + roughness_error * mix(58.0, 15.0, broad);
		vec2 axis = mix(1.0 - fraction, fraction, vec2(corner));
		float spatial = i < 4 ? max(0.007, axis.x * axis.y) : 0.035;
		float weight = exp2(-error) * spatial;
		weight = (signed_z < 0.0) == dynamic && z < 65505.0 && plane_error < 2.5 && normal_cosine > 0.35 ? weight : 0.0;
		sum += vec4(texelFetch(sampler2D(specular_radiance_input, specular_nearest_sampler), tap, 0).rgb, 1.0) * weight;
	}
	if (any(notEqual(pixel & 1, ivec2(0)))) {
		retrace_missing = sum.w <= 1e-8;
		if (retrace_missing || (roughness < 0.18 && sum.w < 0.32)) {
			retrace_priority = 2u;
		} else if ((roughness < 0.18 && sum.w < 0.97) || (roughness < 0.32 && sum.w < 0.18) || (roughness < 0.65 && sum.w < 0.004)) {
			retrace_priority = 1u;
		}
	}
	radiance = sum.rgb / max(sum.w, 1e-8);
	return sum.w > 1e-8;
}
#endif

void specular_apply_main() {
	ivec2 output_position = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(output_position, params.screen_size))) {
		return;
	}

#ifdef MODE_SPECULAR_UPSCALE
	vec3 traced_radiance;
	if (!specular_upsample(output_position, traced_radiance)) {
		return;
	}
#else
	vec3 encoded_normal = texelFetch(sampler2D(specular_normal_roughness_input, specular_nearest_sampler), output_position, 0).xyz;
	if (all(lessThan(abs(encoded_normal - 0.5), vec3(0.25)))) {
		return;
	}

	vec4 signal = texelFetch(sampler2D(specular_radiance_input, specular_nearest_sampler), output_position, 0);
	if (signal.a < 0.0) {
		ivec2 source = specular_quad_source(output_position, uint(-signal.a - 1.0), params.screen_size);
		signal = texelFetch(sampler2D(specular_radiance_input, specular_nearest_sampler), source, 0);
	}
	vec3 traced_radiance = signal.rgb;
#endif
	if (any(isnan(traced_radiance)) || any(isinf(traced_radiance))) {
		return;
	}
	vec4 blend = imageLoad(reflection_blend, output_position);
	blend.g = 1.0;
	imageStore(reflection_output, output_position, uvec4(rgbe_encode(max(traced_radiance, vec3(0.0)))));
	imageStore(reflection_blend, output_position, blend);
}

#ifdef MODE_SPECULAR_UPSCALE
void specular_upscale_main() {
	uint lane = gl_LocalInvocationIndex;
	if (lane < 2u * RETRACE_MASK_WORDS) {
		retrace_masks[lane] = 0u;
	}
	barrier();
	specular_apply_main();

	uint bit = (lane * 109u) & (RETRACE_TILE_PIXELS - 1u);
	uint word = (retrace_priority == 2u ? 0u : RETRACE_MASK_WORDS) + (bit >> 5u);
	uint flag = 1u << (bit & 31u);
	if (retrace_priority != 0u) {
		atomicOr(retrace_masks[word], flag);
	}
	barrier();
	if (retrace_priority == 0u) {
		return;
	}

	int rank = bitCount(retrace_masks[word] & (flag - 1u));
	for (uint i = 0u; i < word; i++) {
		rank += bitCount(retrace_masks[i]);
	}
	if (uint(rank) < (RETRACE_TILE_PIXELS >> params.specular_retrace_shift)) {
		ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
		uint key = uint(pixel.y * params.screen_size.x + pixel.x) | (retrace_missing ? 0x80000000u : 0u);
		uint index = imageAtomicAdd(specular_retrace_queue, ivec2(0), 1u);
		uint width = uint(imageSize(specular_retrace_queue).x);
		imageStore(specular_retrace_queue, ivec2(index % width, index / width + 1u), uvec4(key));
	}
}
#endif

#endif
