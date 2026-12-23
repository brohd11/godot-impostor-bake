extends RefCounted
#! namespace ImpostorBake class Baker
## Bakes an octahedral impostor of a group of mesh parts (a tree prefab's LOD0).
##
##   var r = await ImpostorBake.Baker.bake(parts, ImpostorBake.Options.from_dict({"frames": 12}))
##   if r.ok(): lod_mesh_instance.mesh = r.mesh
##
## parts: [{mesh, xform, material_override?, surface_materials?}] in object space. Coroutine; needs
## a renderer (editor or windowed run).

const Options = preload("options.gd")
const Result = preload("result.gd")
const Capture = preload("capture.gd")
const Postprocess = preload("postprocess.gd")
const Occlusion = preload("occlusion.gd")
const Calibrate = preload("calibrate.gd")
const SHADER = preload("impostor.gdshader")
const SHADOW_SHADER = preload("impostor_shadow.gdshader")


static func bake(parts: Array, opts: RefCounted = null) -> RefCounted:
	if opts == null:
		opts = Options.new()
	var r = Result.new()
	var t := {}
	var frame_px: int = opts.frame_px
	var bounds := Capture.bounds(parts)
	if opts.texel_size > 0.0:
		frame_px = opts.frame_px_for(bounds.radius)
	var fitted := Capture.fit_tile(bounds.size, frame_px, opts.frames) if opts.fit_extent else {"tile": Vector2i(frame_px, frame_px), "extent": Vector4.ZERO}
	var tile: Vector2i = fitted.tile
	var extent: Vector4 = fitted.extent
	r.stats["frames"] = opts.frames
	r.stats["frame_px"] = frame_px
	r.stats["tile"] = tile
	r.stats["atlas"] = opts.frames * tile
	r.stats["texel"] = 2.0 * (extent.w if opts.fit_extent else float(bounds.radius)) / tile.y
	if opts.hemi and opts.frames % 2 == 0:
		r.stats["warning"] = "frames is even (%d): no view is captured straight down, crowns smear from above" % opts.frames
	r.stats["parts"] = parts.size()
	if RenderingServer.get_current_rendering_method() == "gl_compatibility":
		r.stats["warning"] = "baked with the Compatibility renderer: colours are off; bake with Forward+ or Mobile (the result plays fine in Compatibility)"
	var t0 := Time.get_ticks_msec()
	var occ := {}
	if opts.occlusion:
		occ = {"res": opts.occlusion_res, "dirs": opts.occlusion_dirs, "extinction": opts.occlusion_extinction}
	var matched := material_response(parts)
	var cap_opts := {"supersample": clampi(opts.capture_supersample, 1, 2), "mip_bias": opts.capture_mip_bias,
		"materials": opts.capture_materials, "normal_spherify": opts.normal_spherify,
		"backlight": matched.get("backlight_color", Color.BLACK) if opts.match_material else opts.backlight_color}
	var cap: Dictionary = await Capture.capture(parts, opts.frames, tile, opts.hemi, occ, cap_opts, extent)
	t["capture"] = Time.get_ticks_msec() - t0
	r.stats["time_ms"] = t
	if cap.has("error"):
		r.stats["error"] = cap.error
		return r
	# Self-shadow density scale from the capture's own visibility (before the postprocess fills the empty texels).
	var fit := {}
	var vol: Dictionary = cap.volume
	if opts.transmit_fit and not vol.is_empty() and vol.has("faces"):
		fit = Occlusion.fit_density_scale(vol.faces, vol, cap.data, opts.frames, tile, opts.hemi, cap.pivot, cap.radius,
				opts.self_shadow_steps, opts.occlusion_offset, extent)
		t["fit"] = fit.get("ms", 0)
	t0 = Time.get_ticks_msec()
	# Normal atlas: RG = view-space normal xy, B = depth, A = translucency (share of the back light).
	# Coverage lives in the albedo alpha.
	var post := Postprocess.run(cap.albedo, cap.normal, cap.data, opts.frames, tile, opts.alpha_scissor, opts.preserve_coverage)
	if post.has("error"):
		r.stats["error"] = post.error
		return r
	r.albedo = post.albedo
	r.normal = post.normal
	r.stats["hooked_materials"] = cap.hooked
	r.stats["auto_hooked_materials"] = cap.get("auto_hooked", 0)
	var surface: Dictionary = cap.get("surface", {})
	r.stats["surface"] = surface
	# Texture-driven response (auto-hooked shaders): the captured means stand in for unmatched uniforms.
	for k in ["roughness", "specular"]:
		if surface.has(k) and not matched.has(k):
			matched[k] = surface[k]
	t["postprocess"] = Time.get_ticks_msec() - t0
	r.pivot = cap.pivot
	r.radius = cap.radius

	t0 = Time.get_ticks_msec()
	var mat := ShaderMaterial.new()
	# The shader goes on first: params set without one don't survive duplicate() (caster surface).
	mat.shader = SHADER
	mat.set_shader_parameter("albedo_atlas", _texture(r.albedo, opts, r.stats))
	mat.set_shader_parameter("normal_atlas", _texture(r.normal, opts, r.stats))
	mat.set_shader_parameter("frames", float(opts.frames))
	mat.set_shader_parameter("frame_px", float(frame_px))
	mat.set_shader_parameter("tile_px", Vector2(tile))
	mat.set_shader_parameter("extent", extent)
	mat.set_shader_parameter("hemi", opts.hemi)
	mat.set_shader_parameter("texture_ao", float(surface.get("ao", 1.0)))
	mat.set_shader_parameter("pivot", r.pivot)
	mat.set_shader_parameter("radius", r.radius)
	mat.set_shader_parameter("use_volume", not vol.is_empty())
	if not vol.is_empty():
		# fitted: the volume's density scaled to the tree's real visibility (occlusion_extinction then only sets AO
		# and cancels out here); not fitted: the extinction-based density as built
		var scale: float = float(fit.s) if not fit.is_empty() else 1.0
		mat.set_shader_parameter("volume", vol.tex)
		r.volume = vol.tex
		r.stats["opaque_fraction"] = vol.get("opaque_fraction", 1.0)
		r.stats["density_max"] = vol.sigma_max * scale
		if not fit.is_empty():
			r.stats["transmit_s"] = fit.s
			r.stats["transmit_rms"] = fit.rms
			r.stats["transmit_lit"] = fit.lit
	t["compress"] = Time.get_ticks_msec() - t0
	# Surface 0 draws in camera passes; surface 1 (cast_shadows) only in shadow passes, writing the
	# baked depth. Each shader collapses its quad in the other kind of pass.
	# One row: 3 rows, to curve with the sway hook, cost 1.6 ms GPU over about 100k far trees for a pixel of bend.
	var quad_arrays := QuadMesh.new().get_mesh_arrays()
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, quad_arrays)
	mesh.surface_set_material(0, mat)
	if opts.cast_shadows:
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, quad_arrays)
		mesh.surface_set_material(1, mat.duplicate())
	mesh.set_meta(&"impostor_material", matched)
	if not vol.is_empty():
		mesh.set_meta(&"impostor_density", r.stats.density_max)  # x transmit_scale = density_max (apply_material)
	apply_material(mesh, opts)
	# Lets runtime code recognise impostors whatever shader (override) they use.
	mesh.set_meta(&"impostor_bake", true)
	# The shader moves the vertices: culling must use the whole bake sphere.
	mesh.custom_aabb = AABB(r.pivot - Vector3.ONE * r.radius, Vector3.ONE * r.radius * 2.0)
	r.material = mat
	r.mesh = mesh
	if opts.auto_match:
		var m: Dictionary = await Calibrate.run(parts, mesh, r.pivot, r.radius, opts)
		t["match"] = m.get("ms", 0)
		if m.has("albedo_tint"):
			mesh.set_meta(&"impostor_match", m)
			r.stats["match"] = m
			apply_material(mesh, opts)
		if m.has("warning"):
			r.stats["warning"] = m.warning
	return r


## (Re)applies the runtime-only options (Options.MATERIAL_KEYS) to an impostor mesh's materials:
## shaders, shading uniforms, tint, extra shader_params. No recapture; the atlases are kept. Knobs the brightness match
## solved (mesh meta impostor_match, Calibrate) apply unless opts sets them explicitly.
static func apply_material(mesh: Mesh, opts: RefCounted) -> void:
	var solved: Dictionary = mesh.get_meta(&"impostor_match", {}) if opts.auto_match else {}
	var knob := func(k: String) -> Variant:
		return solved[k] if solved.has(k) and not opts.explicit.has(k) else opts.get(k)
	for s in mesh.get_surface_count():
		var mat := mesh.surface_get_material(s) as ShaderMaterial
		if mat == null:
			continue
		var caster := s == 1
		if caster:
			mat.shader = opts.shadow_shader if opts.shadow_shader != null else SHADOW_SHADER
		else:
			mat.shader = opts.shader if opts.shader != null else SHADER
		var rough: float = opts.roughness
		var spec: float = opts.specular
		var back: Color = opts.backlight_color
		var back_albedo := false
		var burley: bool = opts.diffuse_burley
		var matched: Dictionary = mesh.get_meta(&"impostor_material", {})
		if opts.match_material:
			rough = matched.get("roughness", rough)
			spec = matched.get("specular", spec)
			back = matched.get("backlight_color", back)
			back_albedo = bool(matched.get("backlight_from_albedo", false))
			burley = bool(matched.get("diffuse_burley", burley))
		var back_lin: Color = back.srgb_to_linear() * float(opts.backlight)
		mat.set_shader_parameter("alpha_scissor", opts.alpha_scissor)
		mat.set_shader_parameter("alpha_gain", knob.call("alpha_gain"))
		mat.set_shader_parameter("alpha_gain_far", knob.call("alpha_gain_far"))
		mat.set_shader_parameter("alpha_gain_from", float(solved.get("distance", 60.0)))
		mat.set_shader_parameter("roughness_value", clampf(rough + float(opts.specular_spread), 0.0, 1.0))
		mat.set_shader_parameter("specular_value", clampf(spec * float(opts.specular_gain), 0.0, 1.0))
		mat.set_shader_parameter("backlight_color", Vector3(back_lin.r, back_lin.g, back_lin.b))
		mat.set_shader_parameter("backlight_from_albedo", back_albedo)
		mat.set_shader_parameter("diffuse_burley", burley)
		if mesh.has_meta(&"impostor_density"):
			mat.set_shader_parameter("density_max", float(mesh.get_meta(&"impostor_density")) * float(knob.call("transmit_scale")))
		mat.set_shader_parameter("back_face_mix", knob.call("back_face_mix"))
		mat.set_shader_parameter("normal_lod_bias", opts.normal_lod_bias)
		mat.set_shader_parameter("self_shadow_steps", opts.self_shadow_steps)
		mat.set_shader_parameter("self_shadow_offset", opts.occlusion_offset)
		mat.set_shader_parameter("parallax_steps", opts.parallax_steps)
		mat.set_shader_parameter("direct_specular", opts.direct_specular)
		mat.set_shader_parameter("begin_distance", opts.begin_distance)
		mat.set_shader_parameter("fade_width", opts.fade_width)
		mat.set_shader_parameter("occlusion_strength", knob.call("occlusion_strength") if opts.occlusion else 0.0)
		mat.set_shader_parameter("occlusion_light_affect", knob.call("occlusion_light_affect") if opts.occlusion else 0.0)
		# the caster surface puts the impostor in the shadow map: its self-shadow is already in ATTENUATION
		mat.set_shader_parameter("shadow_map_self", mesh.get_surface_count() > 1)
		# A Color would be converted sRGB -> linear on upload; the option is a linear multiplier.
		var tint: Color = knob.call("albedo_tint")
		mat.set_shader_parameter("albedo_tint", Vector4(tint.r, tint.g, tint.b, tint.a))
		for k in opts.shader_params:
			mat.set_shader_parameter(StringName(k), opts.shader_params[k])


## Light response of the source: {backlight_color (sRGB), roughness, specular, diffuse_burley}, each only when the
## material has it. From the cutout (foliage) material with the most triangles, else the largest one:
## foliage sets the crown's look. BaseMaterial3D properties, or ShaderMaterial uniforms of those names.
static func material_response(parts: Array) -> Dictionary:
	var best: Material = null
	var best_score := -1
	for p in parts:
		var mesh := p.mesh as Mesh
		var mats: Array = p.get("surface_materials", [])
		for s in mesh.get_surface_count():
			var m: Material = p.get("material_override")
			if m == null and s < mats.size():
				m = mats[s]
			if m == null:
				m = mesh.surface_get_material(s)
			if m == null:
				continue
			var tris := 0
			if mesh is ArrayMesh:
				var idx := (mesh as ArrayMesh).surface_get_array_index_len(s)
				tris = (idx if idx > 0 else (mesh as ArrayMesh).surface_get_array_len(s)) / 3
			var score := tris + (1 << 30 if _is_cutout(m) else 0)
			if score > best_score:
				best_score = score
				best = m
	return Capture.material_props(best) if best != null else {}


static func _is_cutout(m: Material) -> bool:
	if m is BaseMaterial3D:
		return (m as BaseMaterial3D).transparency != BaseMaterial3D.TRANSPARENCY_DISABLED
	if m is ShaderMaterial and (m as ShaderMaterial).shader != null:
		if (m as ShaderMaterial).shader.code.contains("ALPHA_SCISSOR_THRESHOLD"):
			return true
		for u in (m as ShaderMaterial).shader.get_shader_uniform_list():
			if str(u.name) == "alpha_scissor_threshold":
				return true
	return false


## Scales each mip level's alpha so the fraction of texels at or above the cutout threshold
## matches level 0 (alpha-tested coverage preservation). RGBA8 with mipmaps. For foliage textures (tools); impostor
## atlases do this per view in Postprocess.
static func preserve_coverage(img: Image, threshold: float) -> void:
	var data := img.get_data()
	var t := int(threshold * 255.0)
	var w := img.get_width()
	var h := img.get_height()
	var target := _coverage(data, 0, w * h, t)
	for level in range(1, img.get_mipmap_count() + 1):
		var off := img.get_mipmap_offset(level)
		var lw := maxi(w >> level, 1)
		var lh := maxi(h >> level, 1)
		var n := lw * lh
		# histogram of alpha, then the alpha value whose upper tail holds `target` of the texels
		var hist := PackedInt32Array()
		hist.resize(256)
		for i in n:
			hist[data[off + i * 4 + 3]] += 1
		var want := int(target * n)
		var acc := 0
		var a_q := 255
		while a_q > 0 and acc + hist[a_q] < want:
			acc += hist[a_q]
			a_q -= 1
		if a_q <= 0:
			continue
		var s := float(t) / float(a_q)
		if absf(s - 1.0) < 0.01:
			continue
		for i in n:
			var o := off + i * 4 + 3
			data[o] = mini(int(data[o] * s), 255)
	img.set_data(w, h, true, Image.FORMAT_RGBA8, data)


static func _coverage(data: PackedByteArray, off: int, n: int, t: int) -> float:
	var c := 0
	for i in n:
		if data[off + i * 4 + 3] >= t:
			c += 1
	return float(c) / maxf(n, 1)


static func _texture(img: Image, opts: RefCounted, stats: Dictionary) -> Texture2D:
	var mode := -1
	match opts.texture_compression:
		"basis": mode = PortableCompressedTexture2D.COMPRESSION_MODE_BASIS_UNIVERSAL
		"lossy": mode = PortableCompressedTexture2D.COMPRESSION_MODE_LOSSY
	if mode >= 0:
		var tex := PortableCompressedTexture2D.new()
		# Keep the compressed data so the texture can be saved outside the editor.
		tex.keep_compressed_buffer = true
		tex.create_from_image(img, mode, false, opts.lossy_quality)
		if tex.get_width() > 0:
			return tex
		stats["warning"] = "atlas compression '%s' failed; stored uncompressed" % opts.texture_compression
	return ImageTexture.create_from_image(img)
