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
// runtime cost is one uniform branch): 1 albedo, 2 normal (view space, octahedral) + depth, 3 translucency
// (R = back-light strength relative to impostor_backlight_ref). The value goes out as EMISSION with
// ALBEDO, SPECULAR and METALLIC at 0, so lights, ambient and AO cannot change it; data passes write
// pre-linearised values so the stored sRGB bytes are exact.

uniform int impostor_capture_mode = 0;
uniform vec3 impostor_pivot = vec3(0.0);
uniform float impostor_radius = 1.0;
uniform float impostor_backlight_ref = 1.0;

vec3 impostor_capture_to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}

// Octahedral normal encoding (full sphere in two channels: card foliage shows normals facing away too).
vec2 impostor_capture_oct(vec3 n) {
	n /= max(abs(n.x) + abs(n.y) + abs(n.z), 1e-6);
	vec2 s = vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
	vec2 e = n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * s;
	return e * 0.5 + 0.5;
}

// n_view: the shading normal (view space), v_view: VERTEX, inv_view: INV_VIEW_MATRIX.
vec3 impostor_capture_value(int mode, vec3 albedo, vec3 n_view, vec3 v_view, mat4 inv_view, vec3 back) {
	if (mode == 1) {
		return albedo;
	}
	if (mode == 2) {
		vec3 p = (inv_view * vec4(v_view, 1.0)).xyz;  // capture world == prefab space
		float depth = dot(p - impostor_pivot, inv_view[2].xyz) / impostor_radius;
		return impostor_capture_to_linear(vec3(impostor_capture_oct(normalize(n_view)), clamp(depth * 0.5 + 0.5, 0.0, 1.0)));
	}
	// ref < 0: the impostor has no matched back light of its own; every texel takes the runtime colour
	float t = impostor_backlight_ref < 0.0 ? 1.0 : dot(back, vec3(0.2126, 0.7152, 0.0722)) / max(impostor_backlight_ref, 1e-4);
	return impostor_capture_to_linear(vec3(clamp(t, 0.0, 1.0)));
}

#define IMPOSTOR_CAPTURE(back) \
	if (impostor_capture_mode > 0) { \
		EMISSION = impostor_capture_value(impostor_capture_mode, ALBEDO, NORMAL, VERTEX, INV_VIEW_MATRIX, back); \
		ALBEDO = vec3(0.0); \
		SPECULAR = 0.0; \
		METALLIC = 0.0; \
	}
