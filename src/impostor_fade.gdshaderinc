// Mesh -> impostor cross-fade, source-mesh side (the impostor shader has the other half: impostor.gdshaderinc
// fade_width). Over the last `w` metres before the switch distance S, each tree dithers out pixel by pixel while
// its impostor dithers in with the exact complement of the same screen-space pattern: every pixel is one or the
// other, so there are no holes and no double coverage, and no blending (opaque / alpha scissor pipelines stay).
// Distance is per tree (instance origin to the main camera, also in shadow passes), so trees of one MultiMesh
// group fade one by one, and each mesh tree ends exactly at S (collapsed past it) even though the node's
// visibility range is measured to the group centre.
//
// impostor_fade is an instance uniform (x = S, y = w; y <= 0 = off), set per node by the baker of the cells
// (ChunkSys sets it on mesh LODs that end at an impostor). Default 0: off, and off in impostor captures.
// Usage: IMPOSTOR_FADE_VERTEX(VERTEX) last in vertex() (it collapses the vertex past S); IMPOSTOR_FADE_FRAGMENT(FRAGCOORD.xy)
// in fragment(). (The macros take an argument: Godot's preprocessor breaks on an empty parameter list.)

// Interleaved gradient noise (Jimenez 2014): an even spread of thresholds over neighbouring pixels. The impostor
// shader uses the same function, so the two patterns are exact complements.
float imp_fade_noise(vec2 frag) {
	return fract(52.9829189 * fract(dot(floor(frag), vec2(0.06711056, 0.00583715))));
}

// Fade amount for a tree at distance d from the main camera, switching at s over the w metres before it.
float imp_fade_amount(float d, float s, float w) {
	return w > 0.0 ? clamp((d - (s - w)) / w, 0.0, 1.0) : step(s, d);
}

// The impostor shader defines IMPOSTOR_FADE_FUNCS_ONLY before including: it needs only the two functions above
// (and measures the tree the same way: instance origin, main camera).
#ifndef IMPOSTOR_FADE_FUNCS_ONLY
instance uniform vec2 impostor_fade = vec2(0.0);
varying flat float v_imp_fade;   // 0 = all mesh, 1 = all impostor

#define IMPOSTOR_FADE_VERTEX(pos) \
	{ \
		v_imp_fade = 0.0; \
		if (impostor_fade.y > 0.0) { \
			float imp_d = distance(MAIN_CAM_INV_VIEW_MATRIX[3].xyz, MODEL_MATRIX[3].xyz); \
			v_imp_fade = imp_fade_amount(imp_d, impostor_fade.x, impostor_fade.y); \
			if (v_imp_fade >= 1.0) { \
				pos = vec3(0.0); \
			} \
		} \
	}

#define IMPOSTOR_FADE_FRAGMENT(frag) \
	if (v_imp_fade > 0.0 && imp_fade_noise(frag) < v_imp_fade) { \
		discard; \
	}
#endif
