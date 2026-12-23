extends RefCounted
#! namespace ImpostorBake class Capture
## Renders every octahedral view of a group of parts at once: frames x frames small SubViewports
## share one World3D, each with an orthographic camera on its frame direction, so a pass costs a
## single rendered frame. Pass 1 = colour, pass 2 = normal in the frame's view space (xyz * 0.5 + 0.5),
## pass 3 = translucency (R: back-light strength relative to the impostor's backlight colour) + depth toward the
## frame camera (G, pivot-relative, radius units mapped to 0..1), pass 4 = surface response.
## The viewports render linear half floats: MSAA and supersampling average the true values, premultiplied by coverage.
## Nothing is encoded (sRGB, octahedral) before Postprocess has divided the coverage out.
## Materials using capture_hook.gdshaderinc are drawn through their own shader in every pass (exact
## cutout, normals, back light). Shader materials without it are hooked automatically when their code allows
## (auto_hook_shader: a capture-only copy with the hook inserted). Others: pass 1 renders the real material under white ambient with a linear
## tonemap (colour = albedo), passes 2 and 3 use an override shader that mirrors the alpha cutout, with
## the translucency taken per material (BaseMaterial3D backlight, or a backlight_color uniform).
## The occlusion option builds the self-shadowing volume (occlusion.gd density_volume) instead of a pass. Coroutine (awaits rendered frames); needs a renderer.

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
// 0 = view-space normal, 1 = translucency + depth, 2 = surface response (AO 1: the albedo pass already
// has the material's AO, since it renders the real material under white ambient; roughness / specular unknown: 0)
uniform int mode = 0;
uniform vec3 pivot = vec3(0.0);
uniform float radius = 1.0;
uniform float translucency = 1.0;
// Cutout (card) surfaces: bend normals toward "out of the crown" (0..1), both faces alike, so crossed
// cards shade like a crown instead of noise (card shaders often do this in their own vertex()).
uniform float spherify = 0.0;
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
	vec3 p = (INV_VIEW_MATRIX * vec4(VERTEX, 1.0)).xyz;
	vec3 n = normalize(NORMAL);  // view space: the frame basis (Octa.view_basis)
	if (use_cutout && spherify > 0.0 && !FRONT_FACING) {
		n = -n;  // Godot flips back-face normals; a bent card keeps the crown normal on both sides
	}
	float depth = dot(p - pivot, INV_VIEW_MATRIX[2].xyz) / radius;  // + toward the camera
	vec3 v = n * 0.5 + 0.5;
	if (mode == 1) {
		v = vec3(translucency, clamp(depth * 0.5 + 0.5, 0.0, 1.0), 0.0);
	} else if (mode == 2) {
		v = vec3(1.0, 0.0, 0.0);
	}
	ALBEDO = v;
}
"""


## parts: [{mesh, xform, material_override?, surface_materials?}] in object space.
## occ: {res, dirs, extinction} to also build the self-shadowing volume ({} = skip).
## cap: {supersample: 1|2 (3D render scale; the renderer filters down in linear HDR, like the MSAA
## resolve, so the coverage-premultiplied colour stays exact), mip_bias: float
## (viewport texture mipmap bias), materials: {source Material: capture Material}, normal_spherify: 0..1,
## backlight: sRGB Color the runtime uses (translucency 1 = that strength; black = every texel 1)}.
## tile: pixels per view. extent: Capture.bounds().extent matched to the tile (fit_tile), or ZERO for the bounding sphere.
## Returns {albedo: Image, normal: Image, data: Image (translucency, depth) (linear RGBAH atlases, premultiplied by
## coverage: see Postprocess), volume: Dictionary? (Occlusion.density_volume), hooked: int (surfaces captured
## through their shader), pivot, radius}
## or {error}.
static func capture(parts: Array, frames: int, tile: Vector2i, hemi: bool, occ := {}, cap := {}, extent := Vector4.ZERO) -> Dictionary:
	if DisplayServer.get_name() == "headless":
		return {"error": "no renderer (headless)"}
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or parts.is_empty():
		return {"error": "no SceneTree or no parts"}
	# Supersampling through Viewport.scaling_3d_scale (max 2).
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
			vp.size = tile
			vp.use_hdr_2d = true  # linear RGBA16F output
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
			cam.keep_aspect = Camera3D.KEEP_HEIGHT
			cam.near = radius * 0.5
			cam.far = radius * 4.0
			var d := Octa.frame_dir(fx, fy, frames, hemi)
			cam.size = Octa.frame_half(d, extent, radius).y * 2.0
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

	var back_ref := Color(cap.get("backlight", Color.BLACK)).srgb_to_linear().get_luminance()
	# Hooked materials: one copy per source, switched per pass. Others: the source in pass 1, the
	# override shader in passes 2 and 3.
	var sh := Shader.new()
	sh.code = NORMAL_SHADER
	var hooked := {}
	var auto_hooked := 0
	var overrides := {}
	var sources := []  # per instance: [Material per surface]
	for mi in instances:
		var list := []
		for s in mi.mesh.get_surface_count():
			var src: Material = mi.get_active_material(s)
			list.append(src)
			if src == null or hooked.has(src) or overrides.has(src):
				continue
			if has_hook(src):
				var h := (src as ShaderMaterial).duplicate() as ShaderMaterial
				h.set_shader_parameter("impostor_pivot", pivot)
				h.set_shader_parameter("impostor_radius", radius)
				h.set_shader_parameter("impostor_backlight_ref", back_ref if back_ref > 1e-4 else -1.0)
				hooked[src] = h
			elif auto_hook_shader(src) != null:
				var h := auto_hook_material(src as ShaderMaterial)
				h.set_shader_parameter("impostor_pivot", pivot)
				h.set_shader_parameter("impostor_radius", radius)
				h.set_shader_parameter("impostor_backlight_ref", AUTO_BACKLIGHT_REF)
				h.set_shader_parameter("impostor_backlight_ratio", true)
				hooked[src] = h
				auto_hooked += 1
			else:
				var m := _normal_material(sh, src)
				m.set_shader_parameter("pivot", pivot)
				m.set_shader_parameter("spherify", float(cap.get("normal_spherify", 0.0)))
				m.set_shader_parameter("radius", radius)
				var b = material_props(src).get("backlight_color")
				var t := 1.0
				if back_ref > 1e-4:
					t = clampf((b as Color).srgb_to_linear().get_luminance() / back_ref, 0.0, 1.0) if b is Color else 0.0
				m.set_shader_parameter("translucency", t)
				overrides[src] = m
		sources.append(list)
		mi.material_override = null
	var albedo := await _run_pass(instances, sources, hooked, overrides, 1, frames, tile, views)
	var normal := await _run_pass(instances, sources, hooked, overrides, 2, frames, tile, views)
	var data := await _run_pass(instances, sources, hooked, overrides, 3, frames, tile, views)
	var ao_img := await _run_pass(instances, sources, hooked, overrides, 4, frames, tile, views) if not hooked.is_empty() else null
	var volume := {}
	if not occ.is_empty():
		volume = Occlusion.density_volume(parts, pivot, radius, int(occ.get("res", 32)), int(occ.get("dirs", 32)), float(occ.get("extinction", 1.0)))
	tree.root.remove_child(holder)
	holder.free()
	_restore_wind(calm)
	return {"albedo": albedo, "normal": normal, "data": data, "volume": volume,
		"hooked": hooked.size(), "auto_hooked": auto_hooked, "surface": _mean_surface(ao_img), "pivot": pivot, "radius": radius}


## Coverage-weighted means of the surface-response pass (linear, premultiplied by coverage): the 1x1 mip holds the mean
## premultiplied value and the mean coverage. {ao, roughness, specular}; ao only (1) without the pass.
## Roughness / specular are left out when the pass covered no hooked surface (unhooked ones write 0 there).
static func _mean_surface(img: Image) -> Dictionary:
	if img == null:
		return {"ao": 1.0}
	var m := img.duplicate() as Image
	m.convert(Image.FORMAT_RGBAF)  # the mean of a sparse atlas is small
	m.generate_mipmaps()
	var c := m.get_mipmap_offset(m.get_mipmap_count())
	var d := m.get_data()
	var a := d.decode_float(c + 12)
	if a <= 1e-6:
		return {"ao": 1.0}
	var out := {"ao": clampf(d.decode_float(c) / a, 0.0, 1.0)}
	if d.decode_float(c + 4) / a > 0.002:
		out["roughness"] = clampf(d.decode_float(c + 4) / a, 0.0, 1.0)
		out["specular"] = clampf(d.decode_float(c + 8) / a, 0.0, 1.0)
	return out


## Back light / albedo luminance that maps to translucency 1 for automatically hooked shaders. The impostor's
## back light is then albedo * AUTO_BACKLIGHT_REF * translucency (material_props matches it so).
const AUTO_BACKLIGHT_REF := 8.0
const HOOK_INCLUDE := "#include \"res://addons/_lib/impostor_bake/src/capture_hook.gdshaderinc\""

static var _auto_cache := {}  # source Shader -> capture copy (Shader) or null when it can't be hooked


## Capture-only copy of a hookless spatial shader material's shader with the hook inserted: the include after
## shader_type / render_mode, IMPOSTOR_CAPTURE_AUTO at the end of fragment(), and TIME = 0 (every pass sees
## the same vertex animation pose). Null when the material is no ShaderMaterial, already hooked, or the code
## doesn't allow it (no fragment(), an early return in it, relative includes, or the copy fails to compile).
static func auto_hook_shader(m: Material) -> Shader:
	var sm := m as ShaderMaterial
	if sm == null or sm.shader == null or has_hook(sm):
		return null
	var src := sm.shader
	if _auto_cache.has(src):
		return _auto_cache[src]
	var out: Shader = null
	var code := _hooked_code(src.code)
	if not code.is_empty():
		var sh := Shader.new()
		sh.code = code
		for u in sh.get_shader_uniform_list():
			if str(u.name) == "impostor_capture_mode":
				out = sh
				break
	_auto_cache[src] = out
	return out


## A copy of the source material on its auto-hooked shader (shader first, then every parameter).
static func auto_hook_material(src: ShaderMaterial) -> ShaderMaterial:
	var h := ShaderMaterial.new()
	h.shader = auto_hook_shader(src)
	h.render_priority = src.render_priority
	for u in src.shader.get_shader_uniform_list():
		var v = src.get_shader_parameter(u.name)
		if v != null:
			h.set_shader_parameter(u.name, v)
	return h


static func _hooked_code(code: String) -> String:
	var re := RegEx.create_from_string("(?m)^\\s*shader_type\\s+spatial\\s*;")
	var head := re.search(code)
	if head == null or code.contains("impostor_capture_mode"):
		return ""
	if RegEx.create_from_string("#include\\s+\"(?!res://)").search(code) != null:
		return ""  # relative includes don't resolve from a pathless copy
	var at := head.get_end()
	var rm := RegEx.create_from_string("(?m)^\\s*render_mode[^;]*;").search(code, at)
	if rm != null and code.substr(at, rm.get_start() - at).strip_edges().is_empty():
		at = rm.get_end()
	var frag := RegEx.create_from_string("void\\s+fragment\\s*\\(\\s*\\)\\s*\\{").search(code)
	if frag == null:
		return ""
	var close := _matching_brace(code, frag.get_end() - 1)
	if close < 0:
		return ""
	var body := code.substr(frag.get_end(), close - frag.get_end())
	if RegEx.create_from_string("\\breturn\\b").search(body) != null:
		return ""
	var out := code.substr(0, close) + "\tIMPOSTOR_CAPTURE_AUTO(0);\n" + code.substr(close)
	out = out.substr(0, at) + "\n" + HOOK_INCLUDE + "\n" + out.substr(at)
	return RegEx.create_from_string("\\bTIME\\b").sub(out, "0.0", true)


## Index of the brace closing the one at `open`, skipping comments; -1 if unbalanced.
static func _matching_brace(code: String, open: int) -> int:
	var depth := 0
	var i := open
	var n := code.length()
	while i < n:
		var c := code[i]
		if c == "/" and i + 1 < n and code[i + 1] == "/":
			i = code.find("\n", i)
			if i < 0:
				return -1
		elif c == "/" and i + 1 < n and code[i + 1] == "*":
			i = code.find("*/", i + 2)
			if i < 0:
				return -1
			i += 1
		elif c == "{":
			depth += 1
		elif c == "}":
			depth -= 1
			if depth == 0:
				return i
		i += 1
	return -1


## Whether a material is drawn through its own shader in the capture (capture_hook.gdshaderinc).
static func has_hook(m: Material) -> bool:
	var sm := m as ShaderMaterial
	if sm == null or sm.shader == null:
		return false
	for u in sm.shader.get_shader_uniform_list():
		if str(u.name) == "impostor_capture_mode":
			return true
	return false


## Light response of one material: {backlight_color (sRGB), roughness, specular, backlight_from_albedo}, each only
## when known. BaseMaterial3D properties, or ShaderMaterial uniforms of those names. A backlight_strength uniform
## scales backlight_color (in linear); backlight_from_albedo (bool uniform) means the material's back light is
## albedo * backlight_color, so the impostor multiplies its atlas albedo in too. diffuse_burley: the material's
## diffuse model (diffuse_mode, or a render_mode diffuse_burley in the shader code: without one Godot lights a
## ShaderMaterial with Lambert, measured on 4.8).
static func material_props(m: Material) -> Dictionary:
	var out := {}
	if m is ShaderMaterial and (m as ShaderMaterial).shader != null:
		out["diffuse_burley"] = shader_diffuse_burley((m as ShaderMaterial).shader.code)
	if m is BaseMaterial3D:
		var b := m as BaseMaterial3D
		out["backlight_color"] = b.backlight if b.backlight_enabled else Color.BLACK
		out["roughness"] = b.roughness
		out["specular"] = b.metallic_specular
		out["diffuse_burley"] = b.diffuse_mode == BaseMaterial3D.DIFFUSE_BURLEY
	elif auto_hook_shader(m) != null:
		# Auto-hooked: the back light is captured per texel relative to the albedo (impostor_backlight_ratio).
		if (m as ShaderMaterial).shader.code.contains("BACKLIGHT"):
			out["backlight_color"] = Color(AUTO_BACKLIGHT_REF, AUTO_BACKLIGHT_REF, AUTO_BACKLIGHT_REF).linear_to_srgb()
			out["backlight_from_albedo"] = true
	elif m is ShaderMaterial and (m as ShaderMaterial).shader != null:
		var sm := m as ShaderMaterial
		var strength := 1.0
		for u in sm.shader.get_shader_uniform_list():
			var key := str(u.name)
			if not key in ["backlight_color", "backlight_strength", "backlight_from_albedo", "roughness", "specular"]:
				continue
			var v = sm.get_shader_parameter(key)
			if v == null:
				v = RenderingServer.shader_get_parameter_default(sm.shader.get_rid(), key)
			if key == "backlight_color":
				if v is Color:
					out[key] = v
			elif key == "backlight_from_albedo":
				if v is bool:
					out[key] = v
			elif key == "backlight_strength":
				if v is float or v is int:
					strength = float(v)
			elif v is float or v is int:
				out[key] = float(v)
		if out.has("backlight_color") and strength != 1.0:
			var c: Color = out["backlight_color"]
			var l := c.srgb_to_linear() * strength
			l.a = c.a
			out["backlight_color"] = l.linear_to_srgb()
	return out


## True when a render_mode statement of the shader names diffuse_burley (code of the shader file only, not its
## includes).
static func shader_diffuse_burley(code: String) -> bool:
	var re := RegEx.create_from_string("(?m)^\\s*render_mode\\s+([^;]*);")
	for r in re.search_all(code):
		for mode in r.get_string(1).split(","):
			if mode.strip_edges() == "diffuse_burley":
				return true
	return false


## Pass `mode` (1 colour, 2 normal, 3 translucency + depth, 4 surface) over every instance.
static func _run_pass(instances: Array[MeshInstance3D], sources: Array, hooked: Dictionary, overrides: Dictionary,
		mode: int, frames: int, tile: Vector2i, views: Array[SubViewport]) -> Image:
	for h: ShaderMaterial in hooked.values():
		h.set_shader_parameter("impostor_capture_mode", mode)
	for m: ShaderMaterial in overrides.values():
		m.set_shader_parameter("mode", mode - 2)
	for i in instances.size():
		var mi := instances[i]
		for s in mi.mesh.get_surface_count():
			var src: Material = sources[i][s]
			if src == null:
				continue
			if hooked.has(src):
				mi.set_surface_override_material(s, hooked[src])
			else:
				mi.set_surface_override_material(s, src if mode == 1 else overrides[src])
	return await _pass(views, frames, tile)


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
	var b := bounds(parts)
	return [b.pivot, b.radius]


## {pivot, radius} (bounding_sphere) and size: Vector2(horizontal radius around the vertical axis through the pivot,
## half height), both with a 2% margin so that a tile's border stays empty.
static func bounds(parts: Array) -> Dictionary:
	var pts := PackedVector3Array()
	if ClassDB.class_exists("GeomNative"):
		pts = ClassDB.instantiate("GeomNative").collect_triangles(parts).vertices
	else:
		for p in parts:
			var xf: Transform3D = p.xform
			for v in (p.mesh as Mesh).get_faces():
				pts.append(xf * v)
	if pts.is_empty():
		return {"pivot": Vector3.ZERO, "radius": 1.0, "size": Vector2.ONE}
	var lo := pts[0]
	var hi := pts[0]
	for v in pts:
		lo = lo.min(v)
		hi = hi.max(v)
	var c := (lo + hi) * 0.5
	var r2 := 0.0
	var h2 := 0.0
	for v in pts:
		var d := v - c
		r2 = maxf(r2, d.length_squared())
		h2 = maxf(h2, d.x * d.x + d.z * d.z)
	var r := maxf(sqrt(r2) * 1.01, 1e-3)
	return {"pivot": c, "radius": r, "size": Vector2(maxf(sqrt(h2) * 1.02, r * 0.02), maxf((hi.y - lo.y) * 0.51, r * 0.02))}


const MAX_ATLAS := 12288

## Tile for an object of `size` (bounds) with the pixel count of a px x px tile: {tile: Vector2i (multiples of 8),
## extent: Vector4 (Octa.frame_half)}. The tile has the aspect of the object's side view, its texels stay square. Flat
## objects keep a taller tile, since views from above show their width in both axes.
static func fit_tile(size: Vector2, px: int, frames: int) -> Dictionary:
	var half := Vector2(size.x, maxf(size.y, size.x * 0.75))
	var k := px / sqrt(half.x * half.y)
	k = minf(k, MAX_ATLAS / (frames * maxf(half.x, half.y)))
	var tile := Vector2i(maxi(int(half.x * k / 8.0 + 0.5), 1), maxi(int(half.y * k / 8.0 + 0.5), 1)) * 8
	# rounding changed the aspect: widen the captured plane to match, so nothing is cut off
	var m := maxf(half.x / tile.x, half.y / tile.y)
	return {"tile": tile, "extent": Vector4(size.x, size.y, tile.x * m, tile.y * m)}


static func _pass(views: Array[SubViewport], frames: int, tile: Vector2i) -> Image:
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var atlas := Image.create_empty(frames * tile.x, frames * tile.y, false, Image.FORMAT_RGBAH)
	for i in views.size():
		var img := views[i].get_texture().get_image()
		if img.get_format() != Image.FORMAT_RGBAH:
			img.convert(Image.FORMAT_RGBAH)
		atlas.blit_rect(img, Rect2i(Vector2i.ZERO, tile), Vector2i(i % frames, i / frames) * tile)
	return atlas
