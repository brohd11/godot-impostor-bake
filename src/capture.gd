extends RefCounted
#! namespace ImpostorBake class Capture
## Renders every octahedral view of a group of parts at once: frames x frames small SubViewports
## share one World3D, each with an orthographic camera on its frame direction, so a pass costs a
## single rendered frame. Pass 1 uses the real materials (cutout foliage keeps its alpha) under
## white ambient with a linear tonemap, so colour = albedo; pass 2 writes the normal in the frame's
## view space (RG; z is positive for visible surfaces) and the depth toward the frame camera (B,
## pivot-relative, in radius units mapped to 0..1) through an override shader; pass 3 (optional) writes the self-occlusion field sampled at each
## visible point (see occlusion.gd). Coroutine (awaits rendered frames); needs a renderer.

const Octa = preload("octa.gd")
const Occlusion = preload("occlusion.gd")

const NORMAL_SHADER := """
shader_type spatial;
render_mode unshaded, cull_disabled, shadows_disabled;
// Same cutout as the source material, so the normals come from the surface the albedo pass saw
// (leaf cards are mostly transparent quads).
uniform sampler2D alpha_tex : filter_linear_mipmap, hint_default_white;
uniform bool use_cutout = false;
uniform float cutout = 0.5;
uniform float base_alpha = 1.0;
uniform bool use_vertex_alpha = false;
uniform vec3 uv1_scale = vec3(1.0);
uniform vec3 uv1_offset = vec3(0.0);
// 0 = view-space normal xy + depth, 1 = occlusion (grey)
uniform int mode = 0;
uniform vec3 pivot = vec3(0.0);
uniform float radius = 1.0;
uniform sampler3D occ_tex : filter_linear, repeat_disable;
uniform vec3 occ_origin = vec3(0.0);
uniform float occ_extent = 1.0;
// Cutout (card) surfaces: bend normals toward "out of the crown" (0..1), both faces alike, so crossed
// cards shade like a crown instead of noise (card shaders often do this in their own vertex()).
uniform float spherify = 0.0;
vec3 to_linear(vec3 c) {
	return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}
void vertex() {
	UV = UV * uv1_scale.xy + uv1_offset.xy;
	if (use_cutout && spherify > 0.0) {
		// capture world == prefab space; bend in world, back to model space
		vec3 p = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
		vec3 out_dir = normalize(p - pivot + vec3(0.0, 0.25 * radius, 0.0));
		vec3 nw = normalize(mat3(MODEL_MATRIX) * NORMAL);
		NORMAL = normalize(inverse(mat3(MODEL_MATRIX)) * normalize(mix(nw, out_dir, spherify)));
	}
}
void fragment() {
	if (use_cutout) {
		float a = base_alpha * texture(alpha_tex, UV).a * (use_vertex_alpha ? COLOR.a : 1.0);
		if (a < cutout) {
			discard;
		}
	}
	// The capture world's origin is the prefab root, so world space == object space.
	// Output bytes are sRGB-encoded: values are pre-linearized so the stored bytes are exact.
	vec3 p = (INV_VIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
	vec3 n = normalize(NORMAL);  // view space: the frame basis (Octa.view_basis)
	if (use_cutout && spherify > 0.0 && !FRONT_FACING) {
		n = -n;  // Godot flips back-face normals; a bent card keeps the crown normal on both sides
	}
	float depth = dot(p - pivot, INV_VIEW_MATRIX[2].xyz) / radius;  // + toward the camera
	vec3 v = vec3(n.xy * 0.5 + 0.5, clamp(depth * 0.5 + 0.5, 0.0, 1.0));
	if (mode == 1) {
		v = vec3(texture(occ_tex, (p - occ_origin) / occ_extent).r);
	}
	ALBEDO = to_linear(v);
}
"""


## parts: [{mesh, xform, material_override?, surface_materials?}] in object space.
## occ: {res, dirs, extinction} to also capture the occlusion field ({} = skip).
## cap: {supersample: 1|2 (3D render scale; the renderer filters down in linear HDR, like the MSAA
## resolve, so the coverage-premultiplied colour stays exact), mip_bias: float
## (viewport texture mipmap bias), materials: {source Material: capture Material}, normal_spherify: 0..1}.
## Returns {albedo: Image, normal: Image (view-space normal xy, depth), occlusion: Image? (RGBA8 atlases), pivot, radius} or {error}.
static func capture(parts: Array, frames: int, frame_px: int, hemi: bool, occ := {}, cap := {}) -> Dictionary:
	if DisplayServer.get_name() == "headless":
		return {"error": "no renderer (headless)"}
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or parts.is_empty():
		return {"error": "no SceneTree or no parts"}
	# Supersampling through Viewport.scaling_3d_scale (max 2): averaging the sRGB bytes on the CPU would
	# darken partly covered texels (Dilate un-premultiplies in linear space).
	var ss := clampi(int(cap.get("supersample", 1)), 1, 2)
	var mip_bias := clampf(float(cap.get("mip_bias", 0.0)), -2.0, 2.0)
	var swaps: Dictionary = cap.get("materials", {})
	var sphere := bounding_sphere(parts)
	var pivot: Vector3 = sphere[0]
	var radius: float = sphere[1]

	var world := World3D.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	env.ambient_light_energy = 1.0
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	world.environment = env

	var holder := Node.new()
	holder.name = "ImpostorCapture"
	var views: Array[SubViewport] = []
	for fy in frames:
		for fx in frames:
			var vp := SubViewport.new()
			vp.size = Vector2i(frame_px, frame_px)
			if ss > 1:
				vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
				vp.scaling_3d_scale = float(ss)
			vp.world_3d = world
			vp.transparent_bg = true
			vp.msaa_3d = Viewport.MSAA_4X
			vp.texture_mipmap_bias = mip_bias
			vp.use_taa = false
			vp.mesh_lod_threshold = 0.0
			vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
			var cam := Camera3D.new()
			cam.projection = Camera3D.PROJECTION_ORTHOGONAL
			cam.size = radius * 2.0
			cam.near = radius * 0.5
			cam.far = radius * 4.0
			var d := Octa.frame_dir(fx, fy, frames, hemi)
			cam.transform = Transform3D(Octa.view_basis(d), pivot + d * radius * 2.0)
			vp.add_child(cam)
			holder.add_child(vp)
			views.append(vp)
	# The parts live in the first viewport's tree; the shared World3D shows them to every camera.
	var instances: Array[MeshInstance3D] = []
	for p in parts:
		var mi := MeshInstance3D.new()
		mi.mesh = p.mesh
		mi.transform = p.xform
		mi.material_override = p.get("material_override")
		var mats: Array = p.get("surface_materials", [])
		for s in mini(mats.size(), (p.mesh as Mesh).get_surface_count()):
			if mats[s] != null:
				mi.set_surface_override_material(s, mats[s])
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		views[0].add_child(mi)
		if not swaps.is_empty():
			for s in mi.mesh.get_surface_count():
				var src: Material = mi.get_active_material(s)
				if src != null and swaps.get(src) is Material:
					mi.set_surface_override_material(s, swaps[src])
		instances.append(mi)
	tree.root.add_child(holder)
	# Vertex-animated materials (foliage wind) must hold still, or the albedo and normal passes
	# (real material vs. override shader) disagree. Projects with a wind_strength global get it
	# zeroed for the capture.
	var calm := _calm_wind()

	var albedo := await _pass(views, frames, frame_px)
	var sh := Shader.new()
	sh.code = NORMAL_SHADER
	var cache := {}
	for mi in instances:
		for s in mi.mesh.get_surface_count():
			var src: Material = mi.get_active_material(s)
			if not cache.has(src):
				cache[src] = _normal_material(sh, src)
				cache[src].set_shader_parameter("pivot", pivot)
				cache[src].set_shader_parameter("spherify", float(cap.get("normal_spherify", 0.0)))
				cache[src].set_shader_parameter("radius", radius)
			mi.set_surface_override_material(s, cache[src])
		mi.material_override = null
	var normal := await _pass(views, frames, frame_px)
	var occlusion: Image = null
	if not occ.is_empty():
		var f := Occlusion.field(parts, pivot, radius, int(occ.get("res", 48)), int(occ.get("dirs", 32)), float(occ.get("extinction", 1.0)))
		for m: ShaderMaterial in cache.values():
			m.set_shader_parameter("mode", 1)
			m.set_shader_parameter("occ_tex", f.tex)
			m.set_shader_parameter("occ_origin", f.origin)
			m.set_shader_parameter("occ_extent", f.extent)
		occlusion = await _pass(views, frames, frame_px)
	tree.root.remove_child(holder)
	holder.free()
	_restore_wind(calm)
	# The normal atlas keeps its own coverage here (needed to un-premultiply it); the baker copies
	# the albedo coverage over it afterwards (copy_alpha).
	return {"albedo": albedo, "normal": normal, "occlusion": occlusion, "pivot": pivot, "radius": radius}


const WIND_GLOBAL := &"wind_strength"


## Sets the wind_strength shader global to 0 if the project has one; returns the value to restore
## (or null). The project value is used (global_shader_parameter_get is editor-only).
static func _calm_wind() -> Variant:
	var key := "shader_globals/" + WIND_GLOBAL
	if not ProjectSettings.has_setting(key):
		return null
	var old: Variant = (ProjectSettings.get_setting(key) as Dictionary).get("value", 0.0)
	RenderingServer.global_shader_parameter_set(WIND_GLOBAL, 0.0)
	return old


static func _restore_wind(old: Variant) -> void:
	if old != null:
		RenderingServer.global_shader_parameter_set(WIND_GLOBAL, old)


## Normal-pass material mirroring the source's alpha cutout (BaseMaterial3D: scissor, hash, blend
## and depth pre-pass all cut at their threshold / 0.5). Shader materials cut out when they follow
## the naming convention: a texture uniform albedo_texture (alpha) and a float alpha_scissor_threshold;
## other shader materials have no known alpha: no cutout.
static func _normal_material(sh: Shader, src: Material) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = sh
	var smat := src as ShaderMaterial
	if smat != null and smat.shader != null:
		var names := {}
		for u in smat.shader.get_shader_uniform_list():
			names[StringName(u.name)] = true
		var tex = smat.get_shader_parameter(&"albedo_texture") if names.has(&"albedo_texture") else null
		if tex is Texture2D and names.has(&"alpha_scissor_threshold"):
			m.set_shader_parameter("use_cutout", true)
			m.set_shader_parameter("cutout", float(smat.get_shader_parameter(&"alpha_scissor_threshold")))
			m.set_shader_parameter("alpha_tex", tex)
		return m
	var b := src as BaseMaterial3D
	if b == null or b.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED:
		return m
	m.set_shader_parameter("use_cutout", true)
	m.set_shader_parameter("cutout", b.alpha_scissor_threshold if b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR else 0.5)
	m.set_shader_parameter("base_alpha", b.albedo_color.a)
	m.set_shader_parameter("use_vertex_alpha", b.vertex_color_use_as_albedo)
	if b.albedo_texture != null:
		m.set_shader_parameter("alpha_tex", b.albedo_texture)
	m.set_shader_parameter("uv1_scale", b.uv1_scale)
	m.set_shader_parameter("uv1_offset", b.uv1_offset)
	return m


## Tight bounding sphere [centre, radius] from the actual vertices (mesh AABBs can be loose):
## centre of the vertex AABB, radius to the farthest vertex.
static func bounding_sphere(parts: Array) -> Array:
	var pts := PackedVector3Array()
	if ClassDB.class_exists("GeomNative"):
		pts = ClassDB.instantiate("GeomNative").collect_triangles(parts).vertices
	else:
		for p in parts:
			var xf: Transform3D = p.xform
			for v in (p.mesh as Mesh).get_faces():
				pts.append(xf * v)
	if pts.is_empty():
		return [Vector3.ZERO, 1.0]
	var lo := pts[0]
	var hi := pts[0]
	for v in pts:
		lo = lo.min(v)
		hi = hi.max(v)
	var c := (lo + hi) * 0.5
	var r2 := 0.0
	for v in pts:
		r2 = maxf(r2, c.distance_squared_to(v))
	return [c, sqrt(r2) * 1.01]


static func _pass(views: Array[SubViewport], frames: int, frame_px: int) -> Image:
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var atlas := Image.create_empty(frames * frame_px, frames * frame_px, false, Image.FORMAT_RGBA8)
	for i in views.size():
		var img := views[i].get_texture().get_image()
		if img.get_format() != Image.FORMAT_RGBA8:
			img.convert(Image.FORMAT_RGBA8)
		atlas.blit_rect(img, Rect2i(0, 0, frame_px, frame_px), Vector2i(i % frames, i / frames) * frame_px)
	return atlas


## Copies src channel `from` (3 = alpha, 0 = red) into dst alpha.
static func copy_alpha(src: Image, dst: Image, from := 3) -> void:
	var s := src.get_data()
	var d := dst.get_data()
	for i in range(3, s.size(), 4):
		d[i] = s[i - 3 + from]
	dst.set_data(dst.get_width(), dst.get_height(), false, Image.FORMAT_RGBA8, d)
