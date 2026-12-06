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
const Dilate = preload("dilate.gd")
const SHADER = preload("impostor.gdshader")
const SHADOW_SHADER = preload("impostor_shadow.gdshader")


static func bake(parts: Array, opts: RefCounted = null) -> RefCounted:
	if opts == null:
		opts = Options.new()
	var r = Result.new()
	var t := {}
	r.stats["frames"] = opts.frames
	r.stats["frame_px"] = opts.frame_px
	r.stats["atlas"] = opts.atlas_size()
	r.stats["parts"] = parts.size()
	if RenderingServer.get_current_rendering_method() == "gl_compatibility":
		r.stats["warning"] = "baked with the Compatibility renderer: colours are off; bake with Forward+ or Mobile (the result plays fine in Compatibility)"
	var t0 := Time.get_ticks_msec()
	var occ := {}
	if opts.occlusion:
		occ = {"res": opts.occlusion_res, "dirs": opts.occlusion_dirs, "extinction": opts.occlusion_extinction}
	var cap_opts := {"supersample": clampi(opts.capture_supersample, 1, 2), "mip_bias": opts.capture_mip_bias,
		"materials": opts.capture_materials, "normal_spherify": opts.normal_spherify}
	var cap: Dictionary = await Capture.capture(parts, opts.frames, opts.frame_px, opts.hemi, occ, cap_opts)
	t["capture"] = Time.get_ticks_msec() - t0
	r.stats["time_ms"] = t
	if cap.has("error"):
		r.stats["error"] = cap.error
		return r
	t0 = Time.get_ticks_msec()
	r.albedo = await Dilate.dilate(cap.albedo, opts.dilate_px)
	r.normal = await Dilate.dilate(cap.normal, opts.dilate_px)
	# Normal atlas: RG = view-space normal xy, B = depth, A = occlusion (1 = open). Coverage lives in
	# the albedo alpha.
	if cap.occlusion != null:
		var occ_img: Image = await Dilate.dilate(cap.occlusion, opts.dilate_px)
		Capture.copy_alpha(occ_img, r.normal, 0)
	else:
		_set_alpha(r.normal, 255)
	t["dilate"] = Time.get_ticks_msec() - t0
	r.pivot = cap.pivot
	r.radius = cap.radius

	t0 = Time.get_ticks_msec()
	r.albedo.generate_mipmaps()
	r.normal.generate_mipmaps()  # RG normal xy, B depth, A occlusion: plain averages
	if opts.preserve_coverage:
		preserve_coverage(r.albedo, opts.alpha_scissor)
	var mat := ShaderMaterial.new()
	# The shader goes on first: params set without one don't survive duplicate() (caster surface).
	mat.shader = SHADER
	mat.set_shader_parameter("albedo_atlas", _texture(r.albedo, opts, r.stats))
	mat.set_shader_parameter("normal_atlas", _texture(r.normal, opts, r.stats))
	mat.set_shader_parameter("frames", float(opts.frames))
	mat.set_shader_parameter("frame_px", float(opts.frame_px))
	mat.set_shader_parameter("hemi", opts.hemi)
	mat.set_shader_parameter("pivot", r.pivot)
	mat.set_shader_parameter("radius", r.radius)
	t["compress"] = Time.get_ticks_msec() - t0
	# Surface 0 draws in camera passes; surface 1 (cast_shadows) only in shadow passes, writing the
	# baked depth. Each shader collapses its quad in the other kind of pass.
	var quad_arrays := QuadMesh.new().get_mesh_arrays()
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, quad_arrays)
	mesh.surface_set_material(0, mat)
	if opts.cast_shadows:
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, quad_arrays)
		mesh.surface_set_material(1, mat.duplicate())
	apply_material(mesh, opts)
	# Lets runtime code recognise impostors whatever shader (override) they use.
	mesh.set_meta(&"impostor_bake", true)
	# The shader moves the vertices: culling must use the whole bake sphere.
	mesh.custom_aabb = AABB(r.pivot - Vector3.ONE * r.radius, Vector3.ONE * r.radius * 2.0)
	r.material = mat
	r.mesh = mesh
	return r


## (Re)applies the runtime-only options (Options.MATERIAL_KEYS) to an impostor mesh's materials:
## shaders, shading uniforms, tint, extra shader_params. No recapture; the atlases are kept.
static func apply_material(mesh: Mesh, opts: RefCounted) -> void:
	for s in mesh.get_surface_count():
		var mat := mesh.surface_get_material(s) as ShaderMaterial
		if mat == null:
			continue
		var caster := s == 1
		if caster:
			mat.shader = opts.shadow_shader if opts.shadow_shader != null else SHADOW_SHADER
		else:
			mat.shader = opts.shader if opts.shader != null else SHADER
		mat.set_shader_parameter("alpha_scissor", opts.alpha_scissor)
		mat.set_shader_parameter("roughness_value", opts.roughness)
		mat.set_shader_parameter("specular_value", opts.specular)
		mat.set_shader_parameter("begin_distance", opts.begin_distance)
		mat.set_shader_parameter("occlusion_strength", opts.occlusion_strength if opts.occlusion else 0.0)
		mat.set_shader_parameter("occlusion_light_affect", opts.occlusion_light_affect if opts.occlusion else 0.0)
		mat.set_shader_parameter("backlight", opts.backlight)
		mat.set_shader_parameter("albedo_tint", opts.albedo_tint)
		for k in opts.shader_params:
			mat.set_shader_parameter(StringName(k), opts.shader_params[k])


## Scales each mip level's alpha so the fraction of texels at or above the cutout threshold
## matches level 0 (alpha-tested coverage preservation). RGBA8 with mipmaps.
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


static func _set_alpha(img: Image, a: int) -> void:
	var d := img.get_data()
	for i in range(3, d.size(), 4):
		d[i] = a
	img.set_data(img.get_width(), img.get_height(), img.has_mipmaps(), img.get_format(), d)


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
