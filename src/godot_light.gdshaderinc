// Godot's per-light terms (scene_forward_lights light_compute()) for custom light() functions that must keep the
// engine's look: Burley / Lambert diffuse, BACKLIGHT, GGX specular with Godot's dielectric F0 / f90. Used by the
// impostor shader and by source shaders that scale the sun themselves (e.g. a crown self-shadow on foliage), so
// both answer the light exactly like a default material. Plus the density-volume march shared by impostors and
// meshes (occlusion.gd density_volume).
// All vectors in view space (light() NORMAL / LIGHT / VIEW). Results exclude LIGHT_COLOR and ATTENUATION.

float gl_schlick(float u) {
	float m = clamp(1.0 - u, 0.0, 1.0);
	float m2 = m * m;
	return m2 * m2 * m;
}

// Diffuse BRDF * N.L (includes 1/PI), as diffuse_brdf_NL.
float gl_diffuse(vec3 n, vec3 l, vec3 v, float roughness, bool burley) {
	float cndl = clamp(dot(n, l), 0.0, 1.0);
	float d = cndl / PI;
	if (burley) {
		float cndv = clamp(dot(n, v), 1e-4, 1.0);
		float cldh = clamp(dot(l, normalize(v + l)), 0.0, 1.0);
		float fd90_m1 = 2.0 * cldh * cldh * roughness - 0.5;
		d *= (1.0 + fd90_m1 * gl_schlick(cndv)) * (1.0 + fd90_m1 * gl_schlick(cndl));
	}
	return d;
}

// Godot's BACKLIGHT term for a diffuse_brdf_NL: backlight * (1/PI - diffuse).
vec3 gl_backlight(vec3 backlight, float diffuse_nl) {
	return backlight * max(1.0 / PI - diffuse_nl, 0.0);
}

// GGX specular BRDF * N.L for a material `specular` (0..1, Godot's dielectric F0 = 0.16 * specular^2, f90 capped).
// Multiply by SPECULAR_AMOUNT (the light's) and the light colour.
float gl_specular(vec3 n, vec3 l, vec3 v, float roughness, float specular) {
	float cndl = clamp(dot(n, l), 0.0, 1.0);
	if (cndl <= 0.0) {
		return 0.0;
	}
	float cndv = clamp(dot(n, v), 1e-4, 1.0);
	vec3 h = normalize(v + l);
	float cndh = clamp(dot(n, h), 0.0, 1.0);
	float cldh = clamp(dot(l, h), 0.0, 1.0);
	float a = roughness * roughness;
	float a2 = a * a;
	float d = cndh * cndh * (a2 - 1.0) + 1.0;
	float D = a2 / (PI * d * d);
	float V = 0.5 / (cndl * sqrt(cndv * cndv * (1.0 - a2) + a2) + cndv * sqrt(cndl * cndl * (1.0 - a2) + a2));
	float f0 = 0.16 * specular * specular;
	float f90 = clamp(f0 * 16.5, 0.0, 1.0);
	float F = f0 + (f90 - f0) * gl_schlick(cldh);
	return cndl * D * V * F;
}

// Light transmittance through a density volume (R = density / density_max, over the sphere pivot ± radius),
// marched from point q (object space, relative to the pivot) along l_obj (object space, unit) to the sphere's edge.
// The march starts start_vox voxels toward the light: the volume is blurred over about that, so a leaf on the crown's
// lit surface would otherwise shadow itself (Options.occlusion_offset; 0 = from q).
float gl_volume_transmittance(sampler3D vol, vec3 q, vec3 l_obj, float radius, float density_max, int steps, float start_vox) {
	q += l_obj * (start_vox * 2.0 * radius / float(textureSize(vol, 0).x));
	float b = dot(q, l_obj);
	float t_exit = max(-b + sqrt(max(b * b - dot(q, q) + radius * radius, 0.0)), 0.0);
	float ds = t_exit / float(steps);
	float tau = 0.0;
	for (int i = 0; i < steps; i++) {
		vec3 s = q + l_obj * (ds * (float(i) + 0.5));
		tau += texture(vol, s / (2.0 * radius) + 0.5).r;
	}
	return exp(-tau * density_max * ds / radius);
}
