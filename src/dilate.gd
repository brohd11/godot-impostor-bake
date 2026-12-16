extends RefCounted
#! namespace ImpostorBake class Dilate
## Grows colour from covered texels (alpha >= 0.5) into uncovered ones on the GPU, keeping the
## alpha, so mipmaps and filtering at cutout edges don't pull in the background colour.
## Captures are MSAA-resolved over a transparent black background, so partly covered texels hold
## colour * coverage (premultiplied). Thin geometry (twigs, needles) is mostly such texels: the
## colour is divided back out first (in linear space; texels are sRGB-encoded bytes).
## Coroutine (one rendered frame).

const SHADER := """
shader_type canvas_item;
render_mode blend_disabled, unshaded;
uniform sampler2D src : filter_nearest, repeat_disable;
uniform int radius = 8;
// Texels nothing covered within radius get this colour when fill_empty (alpha kept).
uniform bool fill_empty = false;
uniform vec4 empty_color = vec4(0.0);
vec3 to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}
vec3 to_srgb(vec3 c) {
	return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), c));
}
vec4 fetch(ivec2 q) {
	vec4 s = texelFetch(src, q, 0);
	if (s.a > 0.0 && s.a < 1.0) {
		s.rgb = to_srgb(clamp(to_linear(s.rgb) / s.a, 0.0, 1.0));
	}
	return s;
}
void fragment() {
	ivec2 size = textureSize(src, 0);
	ivec2 p = ivec2(FRAGCOORD.xy);
	vec4 c = fetch(p);
	if (c.a < 0.5) {
		float best = 1e9;
		vec3 col = c.rgb;
		for (int y = -radius; y <= radius; y++) {
			for (int x = -radius; x <= radius; x++) {
				ivec2 q = clamp(p + ivec2(x, y), ivec2(0), size - 1);
				vec4 s = fetch(q);
				float d = float(x * x + y * y);
				if (s.a >= 0.5 && d < best) {
					best = d;
					col = s.rgb;
				}
			}
		}
		c.rgb = fill_empty && best > 1e8 && c.a <= 0.0 ? empty_color.rgb : col;
	}
	COLOR = c;
}
"""


## empty: colour (raw bytes / 255) for texels with no covered texel within radius; null keeps black.
static func dilate(img: Image, radius: int, empty: Variant = null) -> Image:
	if radius <= 0 or DisplayServer.get_name() == "headless":
		return img
	var tree := Engine.get_main_loop() as SceneTree
	var vp := SubViewport.new()
	vp.size = img.get_size()
	vp.transparent_bg = true
	vp.disable_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var rect := ColorRect.new()
	rect.size = Vector2(img.get_size())
	var sh := Shader.new()
	sh.code = SHADER
	var mat := ShaderMaterial.new()
	mat.shader = sh
	mat.set_shader_parameter("src", ImageTexture.create_from_image(img))
	mat.set_shader_parameter("radius", radius)
	if empty is Color:
		mat.set_shader_parameter("fill_empty", true)
		mat.set_shader_parameter("empty_color", empty)
	rect.material = mat
	vp.add_child(rect)
	tree.root.add_child(vp)
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var out := vp.get_texture().get_image()
	tree.root.remove_child(vp)
	vp.free()
	if out.get_format() != Image.FORMAT_RGBA8:
		out.convert(Image.FORMAT_RGBA8)
	return out
