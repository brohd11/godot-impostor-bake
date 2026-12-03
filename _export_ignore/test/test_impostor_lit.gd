extends SceneTree
## Options JSON may add harness keys (ignored by the baker):
##   "harness_source": "LOD2"   bake from that LOD (default: the LOD drawn at 96 m, as ChunkSys bakes)
##   "harness_shadows": true    the impostors cast shadows too (per-pixel depth in the shadow pass)
##   "harness_grove": 3         n x n trees ("harness_spacing" m apart, default 7) for neighbour shadows
##   "harness_multimesh": true  draw the impostors through one MultiMeshInstance3D (random yaw per tree)
##   "harness_ground": true     add a ground plane (see cast shadows; luminance stats then include it)
##   "harness_distance": 40     camera distance instead of 90 m; "harness_crop": 160 crop half size
## godot --path . --resolution 1280x720 --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor_lit.gd -- [out_dir] [options json] [prefab.tscn ...]
## Lit A/B: the prefab (its own LOD switching) vs its impostor, same camera, sun and sky as
## test_world/stream_test.tscn (procedural sky, sky ambient, filmic). The mesh gets sun shadows
## (300 m shadow distance); the impostor casts none unless harness_shadows.
## No ground, so ground shadows don't count as tree pixels.
## Prints per case: mean linear luminance over covered pixels (impostor / mesh) and coverage ratio.

const Baker = preload("../../src/baker.gd")
const Options = preload("../../src/options.gd")

const PREFABS := [
	"res://assets/ue/american_drive/scenes/meshes/sm_pine_tree_01a_pp.tscn",
	"res://assets/ue/american_drive/scenes/meshes/sm_winter_tree_01a_pp.tscn",
	"res://assets/ue/american_drive/scenes/meshes/sm_small_shrub_01a_pp.tscn",
]
const DISTANCES := [90.0]
const SUNS := {  # name -> sun rotation (deg)
	"high": Vector3(-45, 30, 0),     # roughly stream_test's sun
	"back": Vector3(-20, 180, 0),    # low, behind the tree (camera looks -Z)
	"amb": Vector3(-90, 0, 0),       # sun off: sky ambient only (separates albedo from lighting)
}
const CROP := 48  # half size of the square crop around the tree

var _started := false
var _crop_half := CROP
var _cam: Camera3D
var _sun: DirectionalLight3D


func _process(_d: float) -> bool:
	if not _started:
		_started = true
		_run()
	return false


func _run() -> void:
	var a := OS.get_cmdline_user_args()
	var out_dir: String = a[0] if a.size() > 0 else "user://impostor_lit"
	var extra = JSON.parse_string(a[1]) if a.size() > 1 else {}
	var prefabs: Array = a.slice(2) if a.size() > 2 else PREFABS
	DirAccess.make_dir_recursive_absolute(out_dir)
	_setup()
	var rows := []
	var sheet_rows := []
	for path in prefabs:
		var proto: Node3D = load(path).instantiate()
		var parts := []
		# Bake source as ChunkSys does: the LOD drawn at the switch distance (96 m), or a named LOD.
		var lod_name := str(extra.get("harness_source", _switch_lod(proto, 96.0)))
		_collect(proto, Transform3D.IDENTITY, parts, true, lod_name)
		if extra.get("harness_shadows", false):
			extra["cast_shadows"] = true
		var r = await Baker.bake(parts, Options.from_dict(extra))
		if not r.ok():
			push_error("bake failed: %s" % path)
			continue
		var grove := int(extra.get("harness_grove", 1))
		var spacing := float(extra.get("harness_spacing", 7.0))
		var src := Node3D.new()  # mesh trees
		var imp := Node3D.new()  # impostors
		for gx in grove:
			for gz in grove:
				var off := Vector3((gx - (grove - 1) * 0.5) * spacing, 0, (gz - (grove - 1) * 0.5) * spacing)
				var t: Node3D = proto.duplicate() if src.get_child_count() > 0 else proto
				t.position = off
				src.add_child(t)
				var mi := MeshInstance3D.new()
				mi.mesh = r.mesh
				mi.position = off
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if extra.get("harness_shadows", false) else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				imp.add_child(mi)
		if extra.get("harness_multimesh", false):
			# same trees, one MultiMesh, each instance rotated (the mesh trees get the same yaw)
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.mesh = r.mesh
			mm.instance_count = imp.get_child_count()
			var rng := RandomNumberGenerator.new()
			rng.seed = 7
			for k in imp.get_child_count():
				var yaw := rng.randf() * TAU
				var xf := Transform3D(Basis(Vector3.UP, yaw), (imp.get_child(k) as Node3D).position)
				mm.set_instance_transform(k, xf)
				(src.get_child(k) as Node3D).transform = xf
			var mmi := MultiMeshInstance3D.new()
			mmi.multimesh = mm
			mmi.cast_shadow = (imp.get_child(0) as GeometryInstance3D).cast_shadow
			for c in imp.get_children():
				c.free()
			imp.add_child(mmi)
		root.add_child(src)
		root.add_child(imp)
		var stem: String = path.get_file().get_basename()
		r.albedo.save_png(out_dir.path_join(stem + "_albedo.png"))
		r.normal.save_png(out_dir.path_join(stem + "_normal.png"))
		var occ_img := r.normal.duplicate() as Image
		occ_img.clear_mipmaps()
		occ_img.convert(Image.FORMAT_RGBA8)
		var od := occ_img.get_data()
		for oi in range(0, od.size(), 4):
			od[oi] = od[oi + 3]; od[oi + 1] = od[oi + 3]; od[oi + 2] = od[oi + 3]; od[oi + 3] = 255
		Image.create_from_data(occ_img.get_width(), occ_img.get_height(), false, Image.FORMAT_RGBA8, od).save_png(out_dir.path_join(stem + "_occ.png"))
		var ground: MeshInstance3D = null
		if extra.get("harness_ground", false):
			ground = MeshInstance3D.new()
			var pm := PlaneMesh.new()
			pm.size = Vector2(400, 400)
			ground.mesh = pm
			var gm := StandardMaterial3D.new()
			gm.albedo_color = Color(0.32, 0.36, 0.28)
			ground.material_override = gm
			root.add_child(ground)
		if extra.has("harness_crop"):
			_crop_half = int(extra.harness_crop)
		for sun_name in SUNS:
			_sun.rotation_degrees = SUNS[sun_name]
			_sun.visible = sun_name != "amb"
			for d: float in ([float(extra.harness_distance)] if extra.has("harness_distance") else DISTANCES):
				var center: Vector3 = r.pivot
				_cam.look_at_from_position(Vector3(center.x, 2.0, center.z + d), center, Vector3.UP)
				var bg := await _shot(src, imp, -1)
				var m := await _shot(src, imp, 0)
				var i := await _shot(src, imp, 1)
				_force_lod0(src, true)
				var m0 := await _shot(src, imp, 0)
				_force_lod0(src, false)
				var sm := _stats(m, bg)
				var si := _stats(i, bg)
				var s0 := _stats(m0, bg)
				var lum: float = si.lum / maxf(sm.lum, 1e-6)
				var cov: float = float(si.n) / maxf(sm.n, 1.0)
				rows.append("%-28s %-5s %4dm  lum mesh %.4f imp %.4f  ratio %.2f  coverage %.2f | vs LOD0: lum %.2f cov %.2f" % [stem, sun_name, d, sm.lum, si.lum, lum, cov, si.lum / maxf(s0.lum, 1e-6), float(si.n) / maxf(s0.n, 1.0)])
				var cpx := _cam.unproject_position(center) * (Vector2(m.get_size()) / root.get_viewport().get_visible_rect().size)
				if rows.size() == 1: m.save_png(out_dir.path_join("full_mesh.png")); _crop(m, cpx).save_png(out_dir.path_join("crop0.png"))
				sheet_rows.append([_crop(m, cpx), _crop(i, cpx)])
		src.queue_free()
		imp.queue_free()
		if ground != null:
			ground.queue_free()
		await RenderingServer.frame_post_draw
	print("\n".join(rows))
	# 4 cases per row (sun x distance), each mesh | impostor, crops scaled 3x
	var s := _crop_half * 2 * (3 if _crop_half <= 64 else 1)
	var per := SUNS.size() * DISTANCES.size()
	var nrows := ceili(sheet_rows.size() / float(per))
	var sheet := Image.create_empty(s * 2 * per, s * nrows, false, Image.FORMAT_RGBA8)
	for k in sheet_rows.size():
		for j in 2:
			var img: Image = sheet_rows[k][j]
			img.resize(s, s, Image.INTERPOLATE_NEAREST)
			sheet.blit_rect(img, Rect2i(0, 0, s, s), Vector2i(s * (2 * (k % per) + j), s * (k / per)))
	sheet.save_png(out_dir.path_join("lit_sheet.png"))
	print("sheet: ", ProjectSettings.globalize_path(out_dir.path_join("lit_sheet.png")))
	quit()


func _setup() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = Sky.new()
	env.sky.sky_material = ProceduralSkyMaterial.new()
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	var we := WorldEnvironment.new()
	we.environment = env
	root.add_child(we)
	_sun = DirectionalLight3D.new()
	_sun.shadow_enabled = true
	_sun.directional_shadow_max_distance = 300.0
	root.add_child(_sun)
	_cam = Camera3D.new()
	_cam.fov = 75.0
	_cam.far = 2000.0
	root.add_child(_cam)


## which: -1 = background only, 0 = mesh, 1 = impostor.
func _shot(src: Node3D, imp: Node3D, which: int) -> Image:
	src.visible = which == 0
	imp.visible = which == 1
	for _f in 4:
		await RenderingServer.frame_post_draw
	var img := root.get_viewport().get_texture().get_image()
	img.convert(Image.FORMAT_RGBA8)
	return img


func _switch_lod(src: Node3D, from: float) -> String:
	var name := "LOD0"
	for c in src.get_children():
		if c is MeshInstance3D and c.visibility_range_begin < from:
			if c.visibility_range_end <= 0.0 or c.visibility_range_end >= from:
				name = String(c.name)
	return name


## Shows LOD0 at any distance (and hides the other LODs), or restores the prefab's ranges.
func _force_lod0(group: Node3D, on: bool) -> void:
	for t in group.get_children():
		_force_lod0_one(t, on)


func _force_lod0_one(src: Node, on: bool) -> void:
	for c in src.get_children():
		if not c is MeshInstance3D:
			continue
		if on:
			c.set_meta(&"_range", Vector2(c.visibility_range_begin, c.visibility_range_end))
			c.visible = c.visibility_range_begin <= 0.0
			c.visibility_range_end = 0.0
		elif c.has_meta(&"_range"):
			var r: Vector2 = c.get_meta(&"_range")
			c.visibility_range_end = r.y
			c.visible = true


func _stats(img: Image, bg: Image) -> Dictionary:
	var n := 0
	var sum := 0.0
	var w := img.get_width()
	var h := img.get_height()
	for y in h:
		for x in w:
			var c := img.get_pixel(x, y)
			var b := bg.get_pixel(x, y)
			if absf(c.r - b.r) + absf(c.g - b.g) + absf(c.b - b.b) < 0.03:
				continue
			var l := c.srgb_to_linear()
			sum += 0.2126 * l.r + 0.7152 * l.g + 0.0722 * l.b
			n += 1
	return {"n": n, "lum": sum / maxf(n, 1.0)}


func _crop(img: Image, c: Vector2) -> Image:
	return img.get_region(Rect2i(int(c.x) - _crop_half, int(c.y) - _crop_half, _crop_half * 2, _crop_half * 2))


func _collect(n: Node, xf: Transform3D, out: Array, is_root := false, lod_name := "LOD0") -> void:
	if n is Node3D:
		if not n.visible:
			return
		if not is_root:
			xf = xf * n.transform
	if n is MeshInstance3D and n.mesh != null and String(n.name) == lod_name:
		var mats := []
		for s in n.mesh.get_surface_count():
			mats.append(n.get_surface_override_material(s))
		out.append({"mesh": n.mesh, "xform": xf, "material_override": n.material_override, "surface_materials": mats})
	for c in n.get_children():
		_collect(c, xf, out, false, lod_name)
