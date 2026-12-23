// Octahedral impostor. One quad per instance, rebuilt facing the viewer in object space, so it
// works on MeshInstance3D and MultiMeshInstance3D alike (MODEL_MATRIX carries the instance).
// The three captured views nearest the view direction are blended (barycentric in the grid
// cell). Each frame is sampled where the view ray meets that frame's baked depth (parallax_steps):
// projecting the bare quad point onto each capture plane would ghost the three views into a blur.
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

#include "res://addons/_lib/impostor_bake/src/impostor_octa.gdshaderinc"
#include "res://addons/_lib/impostor_bake/src/godot_light.gdshaderinc"
#define IMPOSTOR_FADE_FUNCS_ONLY
#include "res://addons/_lib/impostor_bake/src/impostor_fade.gdshaderinc"

uniform sampler2D albedo_atlas : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D normal_atlas : filter_linear_mipmap, repeat_disable;
uniform float frames = 12.0;
uniform float frame_px = 128.0;
// Pixels of one tile (0 = frame_px square) and the object's extent (Octa.frame_half; 0 = bounding sphere): older bakes
// have neither.
uniform vec2 tile_px = vec2(0.0);
uniform vec4 extent = vec4(0.0);
uniform bool hemi = true;
uniform vec3 pivot = vec3(0.0);
uniform float radius = 1.0;
uniform float alpha_scissor : hint_range(0.0, 1.0) = 0.5;
// Scales the blended alpha before the cutout (Options.alpha_gain): blending three views thins a crown out.
uniform float alpha_gain = 1.0;
// Coarser mips thin it further: the gain blends to alpha_gain_far over 3 doublings of the distance from alpha_gain_from.
uniform float alpha_gain_far = 1.0;
uniform float alpha_gain_from = 60.0;
// Depth taps per frame to find where the view ray meets that frame's surface (0 = plane projection only).
uniform int parallax_steps : hint_range(0, 3) = 1;
uniform float roughness_value : hint_range(0.0, 1.0) = 0.9;
uniform float specular_value : hint_range(0.0, 1.0) = 0.2;
// Per-instance switch distance (0 = off): closer instances collapse, so a MultiMesh whose range is
// measured to its group centre still switches each tree exactly at its own distance.
uniform float begin_distance = 0.0;
// Cross-fade with the mesh LOD over the fade_width metres before begin_distance (0 = hard switch): the impostor
// dithers in with the complement of the mesh's dither (impostor_fade.gdshaderinc, same pattern, same per-tree
// distance: instance origin to the main camera). Needs begin_distance; instance ranges begin fade_width earlier.
uniform float fade_width = 0.0;
// Per-instance visible range from INSTANCE_CUSTOM.xy (begin, end; distance from the main camera to
// the instance pivot): for MultiMeshes with use_custom_data that pool instances from many cells, where
// node visibility ranges no longer apply. end <= 0 = no end. Per node (instance uniform), so pooled
// MultiMeshes share the species material: set_instance_shader_parameter("instance_range", 1.0).
// Mode 2 uses the instance origin for both the hard switch and range, matching mesh fades.
instance uniform float instance_range = 0.0;
uniform sampler3D volume : filter_linear, repeat_disable;
uniform bool use_volume = false;
uniform float density_max = 1.0;      // R * density_max = extinction per bake radius (sigma_max * fitted scale)
uniform int self_shadow_steps = 6;
uniform float self_shadow_offset = 1.5;  // march start toward the light, voxels (Options.occlusion_offset)
uniform float occlusion_strength : hint_range(0.0, 1.0) = 0.2;
// Mean ambient occlusion of the source materials (captured, Capture._mean_ao): the atlas albedo has none.
uniform float texture_ao : hint_range(0.0, 1.0) = 1.0;
uniform float occlusion_light_affect : hint_range(0.0, 1.0) = 1.0;
// The impostor casts into the shadow map (caster surface, set by Baker.apply_material): ATTENUATION already holds
// its self-shadow, so the volume march only fills in where the shadow map is lighter (min, not product), e.g. past
// the shadow distance. Multiplying both shadows the crown twice.
uniform bool shadow_map_self = false;
// BACKLIGHT of the source material (Options.backlight_color * backlight): light let through from behind.
uniform vec3 backlight_color = vec3(0.5);
// The source's back light is albedo * backlight_color (a backlight_from_albedo uniform, matched): multiply the atlas
// albedo in too, so it glows in the leaves' own colour.
uniform bool backlight_from_albedo = false;
uniform bool diffuse_burley = false;
// Two-sided card foliage (Options.back_face_mix): share of each texel's diffuse lit as if its normal were reversed.
// Dense crossed cards put front and back faces into every atlas texel; the mesh lights each and averages the light,
// the impostor averages the normals (toward the camera) first and loses the light reaching the far faces.
uniform float back_face_mix : hint_range(0.0, 1.0) = 0.0;
uniform bool direct_specular = true;
// Mip levels the normal-atlas taps are read sharper (Options.normal_lod_bias, negative = sharper). Mips average the
// texels' normals into one shorter, renormalised normal: the spread of the leaves' normals is lost and the crown lights
// too much from the front.
uniform float normal_lod_bias = -1.0;
// Multiplies the atlas colour, linear (Options.albedo_tint): brightness / hue correction without a recapture.
uniform vec4 albedo_tint = vec4(1.0);
// TEMP diagnostics: 1 receiver without LIGHT_VERTEX, 2 caster flat depth, 3 caster ignores the
// collapse, 4 caster off.
uniform int debug_mode = 0;

// Packed: Godot gives every varying its own slot (max 31 incl. built-ins), so small ones share.
varying flat vec4 v_f12;  // xy = frame 1, zw = frame 2 (atlas tile coords)
varying flat vec2 v_f3;
varying flat vec4 v_w;  // xyz = frame weights, w = mesh -> impostor cross-fade (1 = all impostor)
varying vec2 v_tl;  // fragment -> light: x = translucency of the texel, y = far sun (FAR_SUN, else 1)
varying vec3 v_pos_obj;  // the texel's point, object space
// Optional far lighting: a shader that defines FAR_SUN(world_pos, view_dist) and FAR_AO(world_pos,
// view_dist) before including this file gets its direct sunlight and AO scaled by them (e.g. a baked
// sun-visibility mask past the real shadow distance, cloud shadows).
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
	return imp_octa_decode(c, hemi);
}

vec2 octa_encode(vec3 d) {
	return imp_octa_encode(d, hemi);
}

mat3 view_basis(vec3 d) {
	return imp_view_basis(d);
}

mat3 frame_basis(vec2 frame) {
	return view_basis(octa_decode(frame / max(frames - 1.0, 1.0)));
}

// Placement hook: a shader that defines FIELD_PLACEMENT(empty) before including this file builds each
// instance's object -> world matrix itself (e.g. from a placement texture) instead of MODEL_MATRIX, and
// must use render_mode skip_vertex_transform (VERTEX / NORMAL leave vertex() in view space). The macro
// sets `empty` (bool) for instances with nothing to draw.
// Sway hook: a shader that defines IMPOSTOR_SWAY(point, model) (object-space point on the tree, instance matrix ->
// object-space offset) before including this file leans the impostor, e.g. with the project's wind. The quad has one
// row, so a curved bend becomes a slant. Must be 0 while the brightness match renders (wind off).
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
	// Keep the actual pivot-to-camera ray for perspective placement. Pushing along
	// the clamped capture direction would lift the card above the pivot on uphill views.
	vec3 camera_dir = dir;
	if (hemi) {
		// below the horizon: look from the horizon in the same heading
		vec3 h = vec3(dir.x, max(dir.y, 0.0), dir.z);
		dir = length(h) > 1e-4 ? normalize(h) : vec3(0.0, 0.0, 1.0);
	}
	bool collapsed = false;
#ifdef FIELD_PLACEMENT
	collapsed = field_empty;
#endif
	float imp_fade = 1.0;
	vec3 range_anchor = instance_range > 1.5 ? model[3].xyz : (model * vec4(pivot, 1.0)).xyz;
	if (begin_distance > 0.0) {
		// main camera even in shadow passes: no shadows from impostors closer than the switch
		if (fade_width > 0.0) {
			// measured like the mesh side: instance origin
			imp_fade = imp_fade_amount(distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, model[3].xyz), begin_distance, fade_width);
			collapsed = imp_fade <= 0.0;
		} else {
			collapsed = distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, range_anchor) < begin_distance;
		}
	}
	if (instance_range > 0.5) {
		float d = distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, range_anchor);
		collapsed = collapsed || d < INSTANCE_CUSTOM.x - fade_width || (INSTANCE_CUSTOM.y > 0.0 && d >= INSTANCE_CUSTOM.y);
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
	q *= imp_view_half(dir, extent, radius);
	vec3 p = vb[0] * q.x - vb[1] * q.y;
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
		VERTEX = pivot + camera_dir * radius + p * k;
	}
	vec3 sway = vec3(0.0);
#ifdef IMPOSTOR_SWAY
	// Moves the drawn quad and the lit points; the atlas lookup (v_plane_obj) stays, so the picture leans with it.
	sway = IMPOSTOR_SWAY(pivot + p, model);
	VERTEX += collapsed ? vec3(0.0) : sway;
#endif
	mat4 mv = VIEW_MATRIX * model;  // MODEL_MATRIX includes the instance here
	v_plane_view = (mv * vec4(pivot + p + sway, 1.0)).xyz;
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
	v_f12 = vec4(f0, min(f2, vec2(last)));
	v_f3 = min(f3, vec2(last));
	v_w = vec4(w, imp_fade);
}

// inset: half a texel of the coarsest mip the tap reads, in tile units (no filtering into the next tile).
vec2 tile_uv(vec2 frame, vec2 uv, vec2 inset) {
	return (frame + clamp(uv, inset, 1.0 - inset)) / frames;
}

// 1 inside the tile, 0 outside: tiles fit the object tightly, so a neighbouring view's plane can end before this one's.
float in_tile(vec2 uv) {
	return all(equal(uv, clamp(uv, 0.0, 1.0))) ? 1.0 : 0.0;
}

// Frame-space normal (RG, octahedral) to object space through that frame's capture basis.
vec3 frame_normal(mat3 b, vec4 t) {
	vec2 f = t.rg * 2.0 - 1.0;
	vec3 n = vec3(f, 1.0 - abs(f.x) - abs(f.y));
	float k = clamp(-n.z, 0.0, 1.0);
	n.xy += vec2(n.x >= 0.0 ? -k : k, n.y >= 0.0 ? -k : k);
	return b * normalize(n);
}

// The view ray is p + d * s (radius units, pivot-relative; s toward the camera, the quad plane at 0). In
// frame b (k = radius / its captured half size) it projects to tile uv (pf.xy + df.xy * s) * k * 0.5 + 0.5 at depth
// pf.z + df.z * s.
vec2 frame_proj(mat3 b, vec2 k, vec3 p, vec3 d, float s) {
	vec3 q = p + d * s;
	return vec2(dot(q, b[0]), -dot(q, b[1])) * k * 0.5 + 0.5;
}

// s where the ray reaches depth bz (B, 0..1) of frame b: that frame's surface along the ray.
float frame_s(mat3 b, vec3 p, vec3 d, float bz) {
	return (bz * 2.0 - 1.0 - dot(p, b[2])) / max(dot(d, b[2]), 0.2);
}

void fragment() {
	vec3 p = (v_plane_obj - pivot) / radius;
	vec3 d = v_dir_obj / radius;
	mat3 b1 = frame_basis(v_f12.xy);
	mat3 b2 = frame_basis(v_f12.zw);
	mat3 b3 = frame_basis(v_f3);
	// mip from the plane projection: the parallax uv jumps at depth edges and would pick tiny mips there
	vec2 k1 = radius / imp_frame_half(b1[2], extent, radius);
	vec2 k2 = radius / imp_frame_half(b2[2], extent, radius);
	vec2 k3 = radius / imp_frame_half(b3[2], extent, radius);
	vec2 base = vec2(dot(p, b1[0]), -dot(p, b1[1])) * k1 * 0.5 / frames;
	vec2 gx = dFdx(base);
	vec2 gy = dFdy(base);
	vec2 tpx = tile_px.x > 0.0 ? tile_px : vec2(frame_px);
	vec2 inset = min(max(vec2(0.5) / tpx, max(abs(gx), abs(gy)) * frames), vec2(0.25));
	// Parallax: find where the ray meets the surface in the heaviest frame (one dependent depth tap per step),
	// then sample all three frames at that one 3D point, so they line up instead of ghosting.
	vec2 fd = v_f12.xy;
	mat3 bd = b1;
	vec2 kd = k1;
	if (v_w.y > v_w.x && v_w.y >= v_w.z) {
		fd = v_f12.zw;
		bd = b2;
		kd = k2;
	} else if (v_w.z > v_w.x && v_w.z > v_w.y) {
		fd = v_f3;
		bd = b3;
		kd = k3;
	}
	float s = 0.0;
	for (int i = 0; i < parallax_steps; i++) {
		float bz = textureGrad(normal_atlas, tile_uv(fd, frame_proj(bd, kd, p, d, s), inset), gx, gy).b;
		if (bz < 0.004) {
			break;  // empty texel of an older bake (B = 0, back of the sphere): keep s
		}
		s = clamp(frame_s(bd, p, d, bz), -1.5, 1.5);
	}
	vec2 u1 = frame_proj(b1, k1, p, d, s);
	vec2 u2 = frame_proj(b2, k2, p, d, s);
	vec2 u3 = frame_proj(b3, k3, p, d, s);
	vec2 t1 = tile_uv(v_f12.xy, u1, inset);
	vec2 t2 = tile_uv(v_f12.zw, u2, inset);
	vec2 t3 = tile_uv(v_f3, u3, inset);
	vec4 a1 = textureGrad(albedo_atlas, t1, gx, gy);
	vec4 a2 = textureGrad(albedo_atlas, t2, gx, gy);
	vec4 a3 = textureGrad(albedo_atlas, t3, gx, gy);
	// Each view counts by its weight x coverage: a view with nothing there must not pull in its background.
	vec3 w = v_w.xyz * vec3(a1.a * in_tile(u1), a2.a * in_tile(u2), a3.a * in_tile(u3));
	vec4 a = vec4(0.0, 0.0, 0.0, w.x + w.y + w.z);
	float cover = a.a * mix(alpha_gain, alpha_gain_far, clamp(log2(length(v_plane_view) / alpha_gain_from) / 3.0, 0.0, 1.0));
	if (cover < alpha_scissor) {
		discard;  // early: most of the quad is empty, skip the normal taps and decoding there
	}
	w /= max(a.a, 1e-4);
	a.rgb = a1.rgb * w.x + a2.rgb * w.y + a3.rgb * w.z;
	float nk = exp2(normal_lod_bias);
	vec4 n1 = textureGrad(normal_atlas, t1, gx * nk, gy * nk);
	vec4 n2 = textureGrad(normal_atlas, t2, gx * nk, gy * nk);
	vec4 n3 = textureGrad(normal_atlas, t3, gx * nk, gy * nk);
	s = frame_s(b1, p, d, n1.b) * w.x + frame_s(b2, p, d, n2.b) * w.y + frame_s(b3, p, d, n3.b) * w.z;
	float transl = n1.a * w.x + n2.a * w.y + n3.a * w.z;
	// the texel's real point, then its view-space position
	vec3 pos_view = v_plane_view + v_dir_view * s;
	ALBEDO = a.rgb * albedo_tint.rgb;
	ALPHA = cover;
	ALPHA_SCISSOR_THRESHOLD = alpha_scissor;
	if (v_w.w < 1.0 && imp_fade_noise(FRAGCOORD.xy) >= v_w.w) {
		discard;  // the mesh LOD's pixel (complementary dither)
	}
#ifdef SHADOW_CASTER
	vec4 clip = PROJECTION_MATRIX * vec4(pos_view, 1.0);
	DEPTH = debug_mode == 2 ? FRAGCOORD.z : clip.z / clip.w;
#else
	LIGHT_VERTEX = debug_mode == 1 ? VERTEX : pos_view;
	vec3 n = frame_normal(b1, n1) * w.x + frame_normal(b2, n2) * w.y + frame_normal(b3, n3) * w.z;
	v_pos_obj = v_plane_obj + v_dir_obj * s;
	float open = use_volume ? texture(volume, (v_pos_obj - pivot) / (2.0 * radius) + 0.5).g : 1.0;
	AO = mix(1.0, open, occlusion_strength) * texture_ao;
	float far_sun_k = 1.0;
#ifdef FAR_SUN
	vec3 far_world = (INV_VIEW_MATRIX * vec4(pos_view, 1.0)).xyz;
	float far_dist = length(pos_view);
	far_sun_k = FAR_SUN(far_world, far_dist);
	AO *= FAR_AO(far_world, far_dist);
#endif
	v_tl = vec2(transl, far_sun_k);
	NORMAL = normalize(mat3(v_mv0, v_mv1, v_mv2) * n);
	ROUGHNESS = roughness_value;
	SPECULAR = specular_value;
#endif
}

#ifndef SHADOW_CASTER
// Godot's light_compute() terms (godot_light.gdshaderinc): diffuse + backlight + GGX specular, for one light,
// scaled by the crown's self-shadow toward directional lights.
void light() {
	float diffuse_nl = gl_diffuse(NORMAL, LIGHT, VIEW, ROUGHNESS, diffuse_burley);
	float diffuse_2s = diffuse_nl;
	if (back_face_mix > 0.0) {
		diffuse_2s = mix(diffuse_nl, gl_diffuse(-NORMAL, LIGHT, VIEW, ROUGHNESS, diffuse_burley), back_face_mix);
	}
	vec3 back = backlight_color * v_tl.x * (backlight_from_albedo ? ALBEDO : vec3(1.0));
	float self_k = 1.0;
	if (use_volume && self_shadow_steps > 0 && LIGHT_IS_DIRECTIONAL) {
		vec3 l_obj = normalize(transpose(mat3(v_mv0, v_mv1, v_mv2)) * LIGHT);
		float t = gl_volume_transmittance(volume, v_pos_obj - pivot, l_obj, radius, density_max, self_shadow_steps, self_shadow_offset);
		self_k = mix(1.0, t, occlusion_light_affect);
	}
	float far_k = 1.0;
#ifdef FAR_SUN
	far_k = LIGHT_IS_DIRECTIONAL ? v_tl.y : 1.0;
#endif
	float att = shadow_map_self && LIGHT_IS_DIRECTIONAL ? min(ATTENUATION, self_k) : ATTENUATION * self_k;
	vec3 k = att * far_k * LIGHT_COLOR;
	DIFFUSE_LIGHT += (diffuse_2s + gl_backlight(back, diffuse_nl)) * k;
	if (direct_specular) {
		SPECULAR_LIGHT += gl_specular(NORMAL, LIGHT, VIEW, ROUGHNESS, specular_value) * SPECULAR_AMOUNT * k;
	}
}
#endif
