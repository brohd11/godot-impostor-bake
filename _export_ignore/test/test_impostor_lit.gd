extends SceneTree
## Options JSON may add harness keys (ignored by the baker):
##   "harness_source": "LOD2"   bake from that LOD (default: the LOD drawn at 96 m, as ChunkSys bakes)
##   "harness_switch": 50       switch distance whose LOD is baked (default 96)
##   "harness_shadows": true    the impostors cast shadows too (per-pixel depth in the shadow pass)
##   "harness_grove": 3         n x n trees ("harness_spacing" m apart, default 7) for neighbour shadows
##   "harness_multimesh": true  draw the impostors through one MultiMeshInstance3D (random yaw per tree)
##   "harness_ground": true     add a ground plane (see cast shadows; luminance stats then include it)
##   "harness_distance": 40     camera distance instead of 90 m; "harness_crop": 160 crop half size
##   "harness_sweep": true      sun sweep: elevation 15/35/60/85 x azimuth front/side/back (+ amb) instead
##                              of SUNS; ends with a ratio table (lum and r/g/b, impostor / mesh)
##   "harness_suns": ["amb", "e35_side"]  only these sun cases
##   "harness_mesh_params": {"specular": 0.0}  set on every ShaderMaterial of the mesh side after the bake
##   "harness_flat_ambient": true  constant white ambient, no reflections, no sun (pure albedo A/B)
##   "harness_composite": true  (default with harness_sweep) measure by compositing: each side is shot over
##                              black and over white (linear tonemap, sky still lights it, no FXAA), so
##                              per pixel alpha = 1 - (white - black) and premultiplied colour = black shot.
##                              lum / rgb = un-premultiplied mean colour (sum colour / sum alpha), cov = sum alpha
##                              ratio, look = summed luminance ratio (what the tree adds to the frame).
##                              Unbiased by anti-aliased edges mixing in the sky.
##   "harness_no_shadows": true  sun shadows off (lighting-model A/B without self-shadowing)
##   "harness_contact": true    screen-space contact shadows on (when the project enables them). Off by default: with the sun
##                              behind the tree their ray runs behind the impostor's flat quad and hits it, which
##                              removes about 80% of the back light and hides every other difference.
##   "harness_no_autolod": true  mesh_lod_threshold 0 (the mesh draws full detail, like the capture)
##   "harness_views": [[96, -30], [150, 0]]  [distance, elevation degrees] from pivot, positive above
##   "harness_stats": true      save the baked mesh and print bake timings and total texture memory
##   "harness_pitch": -90       camera straight above the pivot (harness_distance up), looking down (top view)
##   "harness_profile": true    with compositing: un-premultiplied luminance in 8 rings from the crown centre (out
##                              to the bake radius on screen), impostor / mesh per ring
##   "harness_force_lod0": true the mesh side always draws LOD0 (no auto-LOD); default: its own switching
##   "harness_ssao": true       SSAO on (as the worlds' environments): the impostor's depth is its flat quad
##   "harness_crown_sun": true  publish crown_sun_dir from the test sun (mesh crown self-shadow, crown_shadow.gdshaderinc);
##                              off: the project default (straight up) whatever the sun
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
## Sweep: camera on +Z looking -Z; sun yaw 0 = light from behind the camera (front lit), 90 = side,
## 180 = behind the tree.
const SWEEP_ELEV := [15, 35, 60, 85]
const SWEEP_AZ := {"front": 0, "side": 90, "back": 180}
const CROP := 48  # half size of the square crop around the tree

var _started := false
var _crop_half := CROP
var _cam: Camera3D
var _sun: DirectionalLight3D
var _suns := SUNS
var _prof_c := Vector2(-1, -1)  # radial profile centre (px) and radius (px); x < 0 = off
var _prof_r := 1.0
var extra_dbg_path := ""
var _prof_rr := 1.0  # ring radius (shot px), from the mesh shot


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
	if extra.get("harness_no_autolod", false):
		root.mesh_lod_threshold = 0.0
	_sun.shadow_contact_shadows_allow = extra.get("harness_contact", false)
	_sun.shadow_enabled = not extra.get("harness_no_shadows", false)
	extra_dbg_path = out_dir.path_join("composite_black.png") if extra.get("harness_profile", false) else ""
	var composite: bool = extra.get("harness_composite", extra.get("harness_sweep", false))
	if composite:
		var cenv: Environment = (root.get_node("WorldEnvironment") as WorldEnvironment).environment
		cenv.background_mode = Environment.BG_COLOR
		cenv.tonemap_mode = Environment.TONE_MAPPER_LINEAR
		root.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
		root.use_debanding = false
	if extra.get("harness_ssao", false):
		(root.get_node("WorldEnvironment") as WorldEnvironment).environment.ssao_enabled = true
	if extra.get("harness_flat_ambient", false):
		var env: Environment = (root.get_node("WorldEnvironment") as WorldEnvironment).environment
		env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
		env.ambient_light_color = Color.WHITE
		env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
		env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var views: Array = extra.get("harness_views", [])
	if views.is_empty():
		for d in ([extra.harness_distance] if extra.has("harness_distance") else DISTANCES):
			views.append([d, 90.0 if float(extra.get("harness_pitch", 0.0)) <= -89.0 else null])
	var rows := []
	var sheet_rows := []
	var table := {}  # sun name -> [lum ratio, r, g, b ratios]
	if extra.get("harness_sweep", false):
		_suns = {}
		for e in SWEEP_ELEV:
			for az in SWEEP_AZ:
				_suns["e%d_%s" % [e, az]] = Vector3(-e, SWEEP_AZ[az], 0)
		_suns["amb"] = SUNS["amb"]
	if extra.has("harness_suns"):
		var keep := {}
		for k in extra.harness_suns:
			if _suns.has(k):
				keep[k] = _suns[k]
		_suns = keep
	for path in prefabs:
		var proto: Node3D = load(path).instantiate()
		var parts := []
		# Bake source as ChunkSys does: the LOD drawn at the switch distance (96 m), or a named LOD.
		var lod_name := str(extra.get("harness_source", _switch_lod(proto, float(extra.get("harness_switch", 96.0)))))
		_collect(proto, Transform3D.IDENTITY, parts, true, lod_name)
		if extra.get("harness_shadows", false):
			extra["cast_shadows"] = true
		var r = await Baker.bake(parts, Options.from_dict(extra))
		if not r.ok():
			push_error("bake failed: %s" % path)
			continue
		for part in parts:
			for mat in part.get("surface_materials", []) + [part.get("material_override")] + _mesh_materials(part.mesh):
				if mat is ShaderMaterial:
					for k in extra.get("harness_mesh_params", {}):
						var v = extra.harness_mesh_params[k]
						mat.set_shader_parameter(k, Color(v[0], v[1], v[2], 1.0) if v is Array else v)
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
		print("%s occlusion: opaque_fraction %.3f density_max %.2f fit s %.2f rms %.3f lit %.2f capture %s ms" % [stem,
			float(r.stats.get("opaque_fraction", 1.0)), float(r.stats.get("density_max", 0.0)), float(r.stats.get("transmit_s", 0.0)),
			float(r.stats.get("transmit_rms", 0.0)), float(r.stats.get("transmit_lit", 0.0)), str(r.stats.get("time_ms", {}))])
		print("match: %s %s" % [stem, r.stats.get("match", {})])
		if extra.get("harness_stats", false):
			var err := ResourceSaver.save(r.mesh, out_dir.path_join(stem + ".res"))
			if err != OK:
				push_error("Could not save %s: %s" % [stem, error_string(err)])
			print(stem, " ", r.stats, " texture bytes ", RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TEXTURE_MEM_USED))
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
		for sun_name in _suns:
			_sun.rotation_degrees = _suns[sun_name]
			_sun.visible = sun_name != "amb"
			if extra.get("harness_crown_sun", false) and sun_name != "amb":
				RenderingServer.global_shader_parameter_set(&"crown_sun_dir", _sun.global_basis.z.normalized())
			for view in views:
				var d := float(view[0])
				var center: Vector3 = r.pivot
				var label: String = sun_name
				if view[1] == null:
					_cam.look_at_from_position(Vector3(center.x, 2.0, center.z + d), center, Vector3.UP)
				else:
					var angle := deg_to_rad(float(view[1]))
					var axis := Vector3(0, sin(angle), cos(angle))
					_cam.look_at_from_position(center + axis * d, center, Vector3(0, cos(angle), -sin(angle)))
					if extra.has("harness_views"):
						label += "@%sm/%sdeg" % [d, view[1]]
				if extra.get("harness_profile", false):
					await RenderingServer.frame_post_draw
					# viewport coordinates; _composite scales them to the shot's size
					_prof_c = _cam.unproject_position(center)
					_prof_r = _cam.unproject_position(center + _cam.global_basis.x * r.radius).distance_to(_prof_c)
				var bg := await _shot(src, imp, -1)
				if extra.get("harness_force_lod0", false):
					_force_lod0(src, true)
				var m := await _shot(src, imp, 0)
				if extra.get("harness_force_lod0", false):
					_force_lod0(src, false)
				var i := await _shot(src, imp, 1)
				_force_lod0(src, true)
				var m0 := await _shot(src, imp, 0)
				_force_lod0(src, false)
				var sm := _stats(m, bg)
				var si := _stats(i, bg)
				var s0 := _stats(m0, bg)
				if composite:
					if extra.get("harness_force_lod0", false):
						_force_lod0(src, true)
					sm = await _composite(src, imp, 0)
					if extra.get("harness_force_lod0", false):
						_force_lod0(src, false)
					si = await _composite(src, imp, 1)
					s0 = sm
				var lum: float = si.lum / maxf(sm.lum, 1e-6)
				var cov: float = float(si.n) / maxf(sm.n, 1.0)
				var rgb: Vector3 = si.rgb / sm.rgb.max(Vector3.ONE * 1e-6)
				var look: float = si.get("look", 0.0) / maxf(sm.get("look", 0.0), 1e-6)
				table["%s|%s" % [stem, label]] = [lum, rgb.x, rgb.y, rgb.z, cov, look]
				if sm.has("rings"):
					var line := "rings %-9s imp/mesh:" % label
					var ml := "  mesh lum:"
					var il := "  imp lum:"
					for k in 8:
						var mr: Vector2 = sm.rings[k]
						var ir: Vector2 = si.rings[k]
						var m_l := mr.x / maxf(mr.y, 1e-6)
						var i_l := ir.x / maxf(ir.y, 1e-6)
						line += " %5.2f" % (i_l / maxf(m_l, 1e-6) if mr.y > 1.0 and ir.y > 1.0 else 0.0)
						ml += " %6.4f" % m_l
						il += " %6.4f" % i_l
					rows.append(line + ml + il)
				rows.append("%-28s %-9s %4dm  lum mesh %.4f imp %.4f  ratio %.2f  coverage %.2f | vs LOD0: lum %.2f cov %.2f" % [stem, label, d, sm.lum, si.lum, lum, cov, si.lum / maxf(s0.lum, 1e-6), float(si.n) / maxf(s0.n, 1.0)])
				var cpx := _cam.unproject_position(center) * (Vector2(m.get_size()) / root.get_viewport().get_visible_rect().size)
				if rows.size() == 1: m.save_png(out_dir.path_join("full_mesh.png")); _crop(m, cpx).save_png(out_dir.path_join("crop0.png"))
				sheet_rows.append([_crop(m, cpx), _crop(i, cpx)])
		src.queue_free()
		imp.queue_free()
		if ground != null:
			ground.queue_free()
		await RenderingServer.frame_post_draw
	print("\n".join(rows))
	if not table.is_empty():
		print("\n%-44s %6s %6s %6s %6s %6s %6s" % ["case (impostor / mesh)", "lum", "r", "g", "b", "cov", "look"])
		var worst := 0.0
		for k in table:
			var v: Array = table[k]
			worst = maxf(worst, absf(v[0] - 1.0))
			print("%-44s %6.2f %6.2f %6.2f %6.2f %6.2f %6.2f" % [k, v[0], v[1], v[2], v[3], v[4], v[5]])
		print("worst |lum ratio - 1|: %.3f" % worst)
		var f := FileAccess.open(out_dir.path_join("sweep.json"), FileAccess.WRITE)
		f.store_string(JSON.stringify(table, "\t"))
	# One row per prefab, with a mesh | impostor pair for each sun and view.
	var s := _crop_half * 2 * (3 if _crop_half <= 64 else 1)
	var per := _suns.size() * views.size()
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
	we.name = "WorldEnvironment"
	we.environment = env
	root.add_child(we)
	_sun = DirectionalLight3D.new()
	_sun.shadow_enabled = true
	_sun.directional_shadow_max_distance = 300.0
	_sun.shadow_contact_shadows_allow = false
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


## Shot over black and over white: {n: summed alpha, lum: un-premultiplied mean luminance, rgb, look:
## summed premultiplied luminance}.
func _composite(src: Node3D, imp: Node3D, which: int) -> Dictionary:
	var env: Environment = (root.get_node("WorldEnvironment") as WorldEnvironment).environment
	env.background_color = Color.BLACK
	var b := await _shot(src, imp, which)
	env.background_color = Color.WHITE
	var w := await _shot(src, imp, which)
	var asum := 0.0
	var rgb := Vector3.ZERO
	var ring_l := PackedFloat32Array()  # per ring: summed premultiplied lum, summed alpha
	ring_l.resize(8)
	var ring_a := PackedFloat32Array()
	ring_a.resize(8)
	var wpx := b.get_width()
	var k_px := float(wpx) / root.get_viewport().get_visible_rect().size.x
	var pc := _prof_c * k_px
	if which == 0 and _prof_c.x >= 0.0:
		# ring radius from the mesh's covered extent (98th percentile distance), shared with the impostor shot
		var ds := PackedFloat32Array()
		var bdat := b.get_data()
		var wdat := w.get_data()
		for j in range(0, bdat.size(), 16):  # every 4th pixel is enough
			if wdat[j] - bdat[j] < 230:  # covered: differs between the black and white shots
				ds.append(Vector2((j / 4) % wpx, (j / 4) / wpx).distance_to(pc))
		ds.sort()
		_prof_rr = ds[int(ds.size() * 0.98)] if ds.size() > 10 else _prof_r * k_px
	var pr := maxf(_prof_rr, 1.0)
	if extra_dbg_path != "":
		b.save_png(extra_dbg_path)
	var bd := b.get_data()
	var wd := w.get_data()
	var lut := PackedFloat32Array()
	lut.resize(256)
	for k in 256:
		lut[k] = Color(k / 255.0, 0, 0).srgb_to_linear().r
	for i in range(0, bd.size(), 4):
		var br := lut[bd[i]]
		var bg := lut[bd[i + 1]]
		var bb := lut[bd[i + 2]]
		var a := 1.0 - ((lut[wd[i]] - br) + (lut[wd[i + 1]] - bg) + (lut[wd[i + 2]] - bb)) / 3.0
		if a < 0.004:
			continue
		asum += a
		rgb += Vector3(br, bg, bb)
		if _prof_c.x >= 0.0:
			var px := Vector2((i / 4) % wpx, (i / 4) / wpx)
			var ring := int(px.distance_to(pc) / pr * 8.0)
			if ring < 8:
				ring_l[ring] += 0.2126 * br + 0.7152 * bg + 0.0722 * bb
				ring_a[ring] += a
	var look := 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
	var col := rgb / maxf(asum, 1e-6)
	var out := {"n": asum, "lum": look / maxf(asum, 1e-6), "rgb": col, "look": look}
	if _prof_c.x >= 0.0:
		var rings := []
		for k in 8:
			rings.append(Vector2(ring_l[k], ring_a[k]))
		out["rings"] = rings
	return out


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
	var rgb := Vector3.ZERO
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
			rgb += Vector3(l.r, l.g, l.b)
			n += 1
	return {"n": n, "lum": sum / maxf(n, 1.0), "rgb": rgb / maxf(n, 1.0)}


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


func _mesh_materials(mesh: Mesh) -> Array:
	var out := []
	for i in mesh.get_surface_count():
		out.append(mesh.surface_get_material(i))
	return out
