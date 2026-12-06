// Octahedral impostor. One quad per instance, rebuilt facing the viewer in object space, so it
// works on MeshInstance3D and MultiMeshInstance3D alike (MODEL_MATRIX carries the instance).
// The three captured views nearest the view direction are blended (barycentric in the grid
// cell). Each frame is sampled by projecting the quad point onto that frame's capture plane.
// Normal atlas per frame: RG = normal in that frame's view space (octahedral, full sphere), B = depth
// toward the frame camera (pivot-relative, radius units), A = translucency (share of backlight_color:
// leaves 1, bark 0).
// Self-shadowing without shadow maps: `volume` (RG) holds leaf / bark density (R) and sky openness (G)
// over the bake sphere (occlusion.gd density_volume). Each texel's depth gives its 3D point; light()
// marches the density from there toward each directional light (self_shadow_steps taps), and ambient AO
// is the openness there.
// Octahedral mapping and 3-frame blending adapted from godot-imposter (MIT, Zhang Juntao),
// itself based on Godot-Octahedral-Impostors (wojtekpil).
// Shared body: included by impostor.gdshader (main) and impostor_shadow.gdshader (shadow caster).

uniform sampler2D albedo_atlas : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D normal_atlas : filter_linear_mipmap, repeat_disable;
uniform float frames = 12.0;
uniform float frame_px = 128.0;
uniform bool hemi = true;
uniform vec3 pivot = vec3(0.0);
uniform float radius = 1.0;
uniform float alpha_scissor : hint_range(0.0, 1.0) = 0.5;
uniform float roughness_value : hint_range(0.0, 1.0) = 0.9;
uniform float specular_value : hint_range(0.0, 1.0) = 0.2;
// Per-instance switch distance (0 = off): closer instances collapse, so a MultiMesh whose range is
// measured to its group centre still switches each tree exactly at its own distance.
uniform float begin_distance = 0.0;
// Per-instance visible range from INSTANCE_CUSTOM.xy (begin, end; distance from the main camera to
// the instance pivot): for MultiMeshes with use_custom_data that pool instances from many cells, where
// node visibility ranges no longer apply. end <= 0 = no end. Per node (instance uniform), so pooled
// MultiMeshes share the species material: set_instance_shader_parameter("instance_range", 1.0).
instance uniform float instance_range = 0.0;
uniform sampler3D volume : filter_linear, repeat_disable;
uniform bool use_volume = false;
uniform float density_max = 1.0;      // R * density_max = extinction per bake radius
uniform int self_shadow_steps = 6;
uniform float occlusion_strength : hint_range(0.0, 1.0) = 0.2;
uniform float occlusion_light_affect : hint_range(0.0, 1.0) = 0.8;
// BACKLIGHT of the source material (Options.backlight_color * backlight): light let through from behind.
uniform vec3 backlight_color = vec3(0.5);
uniform bool diffuse_burley = true;
uniform bool direct_specular = true;
// Multiplies the atlas colour, linear (Options.albedo_tint): brightness / hue correction without a recapture.
uniform vec4 albedo_tint = vec4(1.0);
// TEMP diagnostics: 1 receiver without LIGHT_VERTEX, 2 caster flat depth, 3 caster ignores the
// collapse, 4 caster off.
uniform int debug_mode = 0;

varying flat vec2 v_f1;
varying flat vec2 v_f2;
varying flat vec2 v_f3;
varying flat vec3 v_w;
varying vec2 v_uv1;
varying vec2 v_uv2;
varying vec2 v_uv3;
varying float v_trans;   // translucency of the texel
varying vec3 v_pos_obj;  // the texel's point, object space
// Optional far lighting: a shader that defines FAR_SUN(world_pos, view_dist) and FAR_AO(world_pos,
// view_dist) before including this file gets its direct sunlight and AO scaled by them (e.g. a baked
// sun-visibility mask past the real shadow distance, cloud shadows).
#if defined(FAR_SUN) && !defined(SHADOW_CASTER)
varying float v_far_sun;
#endif
// View-space quantities from vertex(): in fragment(), MODEL_MATRIX is the MultiMeshInstance's own
// transform, not the instance's, so all object -> view work happens here.
varying vec3 v_plane_view;     // the quad point on the plane through the pivot, view space
varying flat vec3 v_dir_view;  // view direction * radius, view space (depth axis)
varying flat vec3 v_mv0;       // object -> view basis (instance rotation / scale) for normals
varying flat vec3 v_mv1;
varying flat vec3 v_mv2;
varying vec3 v_plane_obj;      // the quad point on the plane through the pivot, object space
varying flat vec3 v_dir_obj;   // view direction * radius, object space

vec3 octa_decode(vec2 c) {
	vec3 p;
	if (hemi) {
		p = vec3(c.x - c.y, 0.0, -1.0 + c.x + c.y);
		p.y = 1.0 - abs(p.x) - abs(p.z);
	} else {
		vec2 q = (c - 0.5) * 2.0;
		p = vec3(q.x, 0.0, q.y);
		float ax = abs(p.x);
		float az = abs(p.z);
		p.y = 1.0 - ax - az;
		if (p.y < 0.0) {
			p.x = sign(p.x) * (1.0 - az);
			p.z = sign(p.z) * (1.0 - ax);
		}
	}
	return normalize(p);
}

vec2 octa_encode(vec3 d) {
	if (hemi) {
		d.y = max(d.y, 0.0);
		vec3 o = d / max(abs(d.x) + abs(d.y) + abs(d.z), 1e-6);
		return (vec2(o.x + o.z, o.z - o.x) + 1.0) * 0.5;
	}
	vec3 octant = sign(d);
	vec3 o = d / max(dot(d, octant), 1e-6);
	if (o.y < 0.0) {
		vec3 a = abs(o);
		o.x = octant.x * (1.0 - a.z);
		o.z = octant.z * (1.0 - a.x);
	}
	return (o.xz + 1.0) * 0.5;
}

mat3 view_basis(vec3 d) {
	vec3 up = abs(d.y) > 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 x = normalize(cross(up, d));
	vec3 y = cross(d, x);
	return mat3(x, y, d);
}

vec2 frame_uv(vec2 frame, vec3 p) {
	mat3 b = view_basis(octa_decode(frame / max(frames - 1.0, 1.0)));
	return vec2(dot(p, b[0]), -dot(p, b[1])) / (2.0 * radius) + 0.5;
}

// Placement hook: a shader that defines FIELD_PLACEMENT(empty) before including this file builds each
// instance's object -> world matrix itself (e.g. from a placement texture) instead of MODEL_MATRIX, and
// must use render_mode skip_vertex_transform (VERTEX / NORMAL leave vertex() in view space). The macro
// sets `empty` (bool) for instances with nothing to draw.
void vertex() {
#ifdef FIELD_PLACEMENT
	bool field_empty = false;
	mat4 model = FIELD_PLACEMENT(field_empty);  // empty: collapsed below
#else
	mat4 model = MODEL_MATRIX;
#endif
	mat4 inv_model = inverse(model);
	vec3 dir;
	float cam_dist = 0.0;
	bool ortho = PROJECTION_MATRIX[3][3] == 1.0;
	if (ortho) {
		// orthographic (directional shadow passes, ortho cameras): use the view axis
		dir = (inv_model * vec4(INV_VIEW_MATRIX[2].xyz, 0.0)).xyz;
	} else {
		dir = (inv_model * vec4(INV_VIEW_MATRIX[3].xyz, 1.0)).xyz - pivot;
		cam_dist = length(dir);
	}
	dir = normalize(dir);
	if (hemi) {
		// below the horizon: look from the horizon in the same heading
		vec3 h = vec3(dir.x, max(dir.y, 0.0), dir.z);
		dir = length(h) > 1e-4 ? normalize(h) : vec3(0.0, 0.0, 1.0);
	}
	bool collapsed = false;
#ifdef FIELD_PLACEMENT
	collapsed = field_empty;
#endif
	if (begin_distance > 0.0) {
		// main camera even in shadow passes: no shadows from impostors closer than the switch
		vec3 pivot_world = (model * vec4(pivot, 1.0)).xyz;
		collapsed = distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, pivot_world) < begin_distance;
	}
	if (instance_range > 0.5) {
		float d = distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, (model * vec4(pivot, 1.0)).xyz);
		collapsed = collapsed || d < INSTANCE_CUSTOM.x || (INSTANCE_CUSTOM.y > 0.0 && d >= INSTANCE_CUSTOM.y);
	}
#ifdef SHADOW_CASTER
	if (debug_mode == 3) collapsed = false;
	if (debug_mode == 4) collapsed = true;
	collapsed = collapsed || !ortho;  // camera passes: the main surface draws
#else
	collapsed = collapsed || ortho;   // shadow (orthographic) passes: the caster surface draws
#endif
	mat3 vb = view_basis(dir);
	vec2 q = UV * 2.0 - 1.0;
	vec3 p = (vb[0] * q.x - vb[1] * q.y) * radius;
	// The camera-facing quad sits at the front of the bake sphere; the shadow-pass quad (which
	// faces the light) stays at the pivot. Otherwise the two planes cross through the middle and
	// the impostor shadows half of itself.
	// Moving it forward magnifies it by d / (d - r) in perspective: scale back so the projected
	// size matches the capture.
	if (collapsed) {
		VERTEX = pivot;  // degenerate quad: no fragments
	} else if (ortho) {
		VERTEX = pivot + p;
	} else {
		float k = cam_dist > radius * 1.05 ? (cam_dist - radius) / cam_dist : 0.05;
		VERTEX = pivot + dir * radius + p * k;
	}
	mat4 mv = VIEW_MATRIX * model;  // MODEL_MATRIX includes the instance here
	v_plane_view = (mv * vec4(pivot + p, 1.0)).xyz;
	v_dir_view = (mv * vec4(dir * radius, 0.0)).xyz;
	v_plane_obj = pivot + p;
	v_dir_obj = dir * radius;
	v_mv0 = mv[0].xyz;
	v_mv1 = mv[1].xyz;
	v_mv2 = mv[2].xyz;
	NORMAL = dir;
	TANGENT = vb[0];
	BINORMAL = vb[1];
#ifdef FIELD_PLACEMENT
	VERTEX = (mv * vec4(VERTEX, 1.0)).xyz;
	NORMAL = normalize(mat3(mv) * NORMAL);
	TANGENT = normalize(mat3(mv) * TANGENT);
	BINORMAL = normalize(mat3(mv) * BINORMAL);
#endif

	float last = frames - 1.0;
	vec2 g = clamp(octa_encode(dir) * last, vec2(0.0), vec2(last));
	vec2 f0 = min(floor(g), vec2(max(last - 1.0, 0.0)));
	vec2 fr = g - f0;
	vec2 f2;
	vec3 w;
	if (fr.x >= fr.y) {
		f2 = f0 + vec2(1.0, 0.0);
		w = vec3(1.0 - fr.x, fr.x - fr.y, fr.y);
	} else {
		f2 = f0 + vec2(0.0, 1.0);
		w = vec3(1.0 - fr.y, fr.y - fr.x, fr.x);
	}
	vec2 f3 = f0 + vec2(1.0);
	v_f1 = f0;
	v_f2 = min(f2, vec2(last));
	v_f3 = min(f3, vec2(last));
	v_w = w;
	v_uv1 = frame_uv(v_f1, p);
	v_uv2 = frame_uv(v_f2, p);
	v_uv3 = frame_uv(v_f3, p);
}

vec2 tile_uv(vec2 frame, vec2 uv) {
	vec2 inset = vec2(0.5 / frame_px);
	return (frame + clamp(uv, inset, 1.0 - inset)) / frames;
}

// Frame-space normal (RG, octahedral) to object space through that frame's capture basis.
vec3 frame_normal(vec2 frame, vec4 t) {
	mat3 b = view_basis(octa_decode(frame / max(frames - 1.0, 1.0)));
	vec2 f = t.rg * 2.0 - 1.0;
	vec3 n = vec3(f, 1.0 - abs(f.x) - abs(f.y));
	float k = clamp(-n.z, 0.0, 1.0);
	n.xy += vec2(n.x >= 0.0 ? -k : k, n.y >= 0.0 ? -k : k);
	return b * normalize(n);
}

void fragment() {
	vec2 t1 = tile_uv(v_f1, v_uv1);
	vec2 t2 = tile_uv(v_f2, v_uv2);
	vec2 t3 = tile_uv(v_f3, v_uv3);
	vec4 a = texture(albedo_atlas, t1) * v_w.x + texture(albedo_atlas, t2) * v_w.y + texture(albedo_atlas, t3) * v_w.z;
	vec4 n1 = texture(normal_atlas, t1);
	vec4 n2 = texture(normal_atlas, t2);
	vec4 n3 = texture(normal_atlas, t3);
	vec2 da = vec2(n1.b, n1.a) * v_w.x + vec2(n2.b, n2.a) * v_w.y + vec2(n3.b, n3.a) * v_w.z;
	// the texel's real point, then its view-space position
	vec3 pos_view = v_plane_view + v_dir_view * (da.x * 2.0 - 1.0);
	ALBEDO = a.rgb * albedo_tint.rgb;
	ALPHA = a.a;
	ALPHA_SCISSOR_THRESHOLD = alpha_scissor;
#ifdef SHADOW_CASTER
	vec4 clip = PROJECTION_MATRIX * vec4(pos_view, 1.0);
	DEPTH = debug_mode == 2 ? FRAGCOORD.z : clip.z / clip.w;
#else
	LIGHT_VERTEX = debug_mode == 1 ? VERTEX : pos_view;
	vec3 n = frame_normal(v_f1, n1) * v_w.x + frame_normal(v_f2, n2) * v_w.y + frame_normal(v_f3, n3) * v_w.z;
	v_pos_obj = v_plane_obj + v_dir_obj * (da.x * 2.0 - 1.0);
	float open = use_volume ? texture(volume, (v_pos_obj - pivot) / (2.0 * radius) + 0.5).g : 1.0;
	AO = mix(1.0, open, occlusion_strength);
#ifdef FAR_SUN
	vec3 far_world = (INV_VIEW_MATRIX * vec4(pos_view, 1.0)).xyz;
	float far_dist = length(pos_view);
	v_far_sun = FAR_SUN(far_world, far_dist);
	AO *= FAR_AO(far_world, far_dist);
#endif
	v_trans = da.y;
	NORMAL = normalize(mat3(v_mv0, v_mv1, v_mv2) * n);
	ROUGHNESS = roughness_value;
	SPECULAR = specular_value;
#endif
}

#ifndef SHADOW_CASTER
float imp_schlick(float u) {
	float m = clamp(1.0 - u, 0.0, 1.0);
	float m2 = m * m;
	return m2 * m2 * m;
}

// Godot's scene_forward_lights light_compute(), diffuse + backlight + GGX specular, for one light.
void light() {
	float ndl = dot(NORMAL, LIGHT);
	float cndl = clamp(ndl, 0.0, 1.0);
	float cndv = clamp(dot(NORMAL, VIEW), 1e-4, 1.0);
	vec3 h = normalize(VIEW + LIGHT);
	float cldh = clamp(dot(LIGHT, h), 0.0, 1.0);
	float diffuse_nl = cndl / PI;
	if (diffuse_burley) {
		float fd90_m1 = 2.0 * cldh * cldh * ROUGHNESS - 0.5;
		diffuse_nl *= (1.0 + fd90_m1 * imp_schlick(cndv)) * (1.0 + fd90_m1 * imp_schlick(cndl));
	}
	float self_k = 1.0;
	if (use_volume && self_shadow_steps > 0 && LIGHT_IS_DIRECTIONAL) {
		// march the density from the texel toward the light to where the ray leaves the bake sphere
		vec3 l_obj = normalize(transpose(mat3(v_mv0, v_mv1, v_mv2)) * LIGHT);
		vec3 q = v_pos_obj - pivot;
		float b = dot(q, l_obj);
		float t_exit = -b + sqrt(max(b * b - dot(q, q) + radius * radius, 0.0));
		float ds = t_exit / float(self_shadow_steps);
		float tau = 0.0;
		for (int i = 0; i < self_shadow_steps; i++) {
			vec3 s = q + l_obj * (ds * (float(i) + 0.5));
			tau += texture(volume, s / (2.0 * radius) + 0.5).r;
		}
		tau *= density_max * ds / radius;
		self_k = mix(1.0, exp(-tau), occlusion_light_affect);
	}
	float far_k = 1.0;
#ifdef FAR_SUN
	far_k = LIGHT_IS_DIRECTIONAL ? v_far_sun : 1.0;
#endif
	vec3 k = ATTENUATION * far_k * self_k * LIGHT_COLOR;
	DIFFUSE_LIGHT += (diffuse_nl + backlight_color * v_trans * max(1.0 / PI - diffuse_nl, 0.0)) * k;
	if (direct_specular && cndl > 0.0) {
		float cndh = clamp(dot(NORMAL, h), 0.0, 1.0);
		float a = ROUGHNESS * ROUGHNESS;
		float a2 = a * a;
		float d = cndh * cndh * (a2 - 1.0) + 1.0;
		float D = a2 / (PI * d * d);
		float V = 0.5 / (cndl * sqrt(cndv * cndv * (1.0 - a2) + a2) + cndv * sqrt(cndl * cndl * (1.0 - a2) + a2));
		float f0 = 0.16 * specular_value * specular_value;  // material specular (Godot's dielectric F0)
		float f90 = clamp(f0 * 16.5, 0.0, 1.0);  // Godot's: dielectric foliage tops out near 0.24 at grazing
		float F = f0 + (f90 - f0) * imp_schlick(cldh);
		SPECULAR_LIGHT += cndl * D * V * F * SPECULAR_AMOUNT * k;  // SPECULAR_AMOUNT: the light's
	}
}
#endif
