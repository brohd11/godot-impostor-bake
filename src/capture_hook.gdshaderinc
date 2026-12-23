// Impostor capture hook for source materials (optional). A shader that includes this file and calls
// IMPOSTOR_CAPTURE(backlight_rgb) as the LAST statement of fragment() is captured through its own code:
// its alpha cutout, vertex animation at rest, normal bending and back-face handling all reach the
// impostor exactly. Without the hook the capture approximates the material (see capture.gd).
//
//   #include "res://addons/_lib/impostor_bake/src/capture_hook.gdshaderinc"
//   void fragment() {
//       ...                       // ALBEDO, ALPHA, NORMAL as usual
//       BACKLIGHT = backlight_color.rgb;
//       IMPOSTOR_CAPTURE(backlight_color.rgb);   // vec3(0.0) for materials without back light
//   }
// Leaf-coloured back light (BACKLIGHT = ALBEDO * backlight_color * backlight_strength): declare
// `uniform bool backlight_from_albedo` and pass the colour-free part, IMPOSTOR_CAPTURE(backlight_color.rgb *
// backlight_strength); the impostor multiplies its atlas albedo back in.
//
// The capture sets impostor_capture_mode on a copy of the material (0 = normal rendering, so the
// runtime cost is one uniform branch): 1 albedo, 2 normal (view space, * 0.5 + 0.5), 3 translucency
// (R = back-light strength relative to impostor_backlight_ref) + depth (G), 4 surface response: R AO, G roughness, B specular
// (the impostor takes their coverage-weighted means: albedo is captured without AO, and texture-driven
// roughness / specular have no uniform to match). The value goes out as EMISSION with
// ALBEDO, SPECULAR and METALLIC at 0, so lights, ambient and AO cannot change it; the
// capture viewports store linear half floats, so data passes write their values as they are.

uniform int impostor_capture_mode = 0;
uniform vec3 impostor_pivot = vec3(0.0);
uniform float impostor_radius = 1.0;
uniform float impostor_backlight_ref = 1.0;
// Pass 3 stores lum(back) / lum(albedo) / impostor_backlight_ref instead (the impostor's back light is then
// albedo * backlight_color * t): set for shaders the capture hooked automatically (Capture.auto_hook_shader),
// whose BACKLIGHT is any per-texel expression.
uniform bool impostor_backlight_ratio = false;

// n_view: the shading normal (view space), v_view: VERTEX, inv_view: INV_VIEW_MATRIX.
vec3 impostor_capture_value(int mode, vec3 albedo, vec3 n_view, vec3 v_view, mat4 inv_view, vec3 back, vec3 ars) {
	if (mode == 1) {
		return albedo;
	}
	if (mode == 4) {
		return clamp(ars, 0.0, 1.0);
	}
	if (mode == 2) {
		return normalize(n_view) * 0.5 + 0.5;
	}
	vec3 p = (inv_view * vec4(v_view, 1.0)).xyz;  // capture world == prefab space
	float depth = clamp(dot(p - impostor_pivot, inv_view[2].xyz) / impostor_radius * 0.5 + 0.5, 0.0, 1.0);
	float lb = dot(back, vec3(0.2126, 0.7152, 0.0722));
	// ref < 0: the impostor has no matched back light of its own; every texel takes the runtime colour
	float t = impostor_backlight_ref < 0.0 ? 1.0 : lb / max(impostor_backlight_ref, 1e-4);
	if (impostor_backlight_ratio) {
		t /= max(dot(albedo, vec3(0.2126, 0.7152, 0.0722)), 1e-3);
	}
	return vec3(clamp(t, 0.0, 1.0), depth, 0.0);
}

#define IMPOSTOR_CAPTURE(back) \
	if (impostor_capture_mode > 0) { \
		EMISSION = impostor_capture_value(impostor_capture_mode, ALBEDO, NORMAL, VERTEX, INV_VIEW_MATRIX, back, vec3(AO, ROUGHNESS, SPECULAR)); \
		ALBEDO = vec3(0.0); \
		SPECULAR = 0.0; \
		METALLIC = 0.0; \
	}

// Inserted by Capture.auto_hook_shader at the end of fragment() in its capture-only copy of a shader
// that has no hook (argument unused: macros need one). Back light = the shader's own BACKLIGHT, normal = its
// NORMAL with its NORMAL_MAP applied the way Godot does after fragment() (z rebuilt from xy, TBN, mixed by
// NORMAL_MAP_DEPTH; an unwritten NORMAL_MAP is flat), since generated material shaders mostly write NORMAL_MAP.
#define IMPOSTOR_CAPTURE_AUTO(unused) \
	if (impostor_capture_mode > 0) { \
		vec2 imp_nm = NORMAL_MAP.xy * 2.0 - 1.0; \
		vec3 imp_nmt = TANGENT * imp_nm.x + BINORMAL * imp_nm.y + NORMAL * sqrt(max(0.0, 1.0 - dot(imp_nm, imp_nm))); \
		vec3 imp_n = normalize(mix(NORMAL, imp_nmt, NORMAL_MAP_DEPTH)); \
		EMISSION = impostor_capture_value(impostor_capture_mode, ALBEDO, imp_n, VERTEX, INV_VIEW_MATRIX, BACKLIGHT, vec3(AO, ROUGHNESS, SPECULAR)); \
		ALBEDO = vec3(0.0); \
		SPECULAR = 0.0; \
		METALLIC = 0.0; \
	}
