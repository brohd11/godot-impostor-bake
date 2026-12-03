extends SceneTree
## godot --path . --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor.gd -- <prefab.tscn> [out_dir] [options json]
## Bakes an impostor of a prefab's LOD0 meshes, saves the atlases, and renders a contact sheet:
## source (left) vs impostor (right) for several view angles and distances.

const Baker = preload("../../src/baker.gd")
const Options = preload("../../src/options.gd")

const VIEWS := [  # [yaw deg, pitch deg, distance in radii]
	[0, 5, 4], [60, 5, 4], [135, 20, 4], [220, 45, 4], [300, 75, 4],
	[30, 10, 12], [160, 30, 12], [90, 10, 40],
]
const CELL := Vector2i(320, 320)

var _started := false


func _process(_d: float) -> bool:
	if not _started:
		_started = true
		_run()
	return false


func _run() -> void:
	var a := OS.get_cmdline_user_args()
	var scene_path: String = a[0] if a.size() > 0 else "res://assets/ue/american_drive/scenes/meshes/sm_pine_tree_01a_pp.tscn"
	var out_dir: String = a[1] if a.size() > 1 else "user://impostor_test"
	var extra = JSON.parse_string(a[2]) if a.size() > 2 else {}
	var src: Node3D = load(scene_path).instantiate()
	var parts := []
	_collect(src, Transform3D.IDENTITY, parts, true)
	print("parts: %d" % parts.size())
	var r = await Baker.bake(parts, Options.from_dict(extra))
	print("stats: ", JSON.stringify(r.stats))
	if not r.ok():
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(out_dir)
	r.albedo.save_png(out_dir.path_join("albedo.png"))
	r.normal.save_png(out_dir.path_join("normal.png"))
	ResourceSaver.save(r.mesh, out_dir.path_join("impostor.res"))
	await _sheet(src, r, out_dir)
	quit()


func _collect(n: Node, xf: Transform3D, out: Array, is_root := false) -> void:
	if n is Node3D:
		if not n.visible:
			return
		if not is_root:
			xf = xf * n.transform
	if n is MeshInstance3D and n.mesh != null and n.visibility_range_begin <= 0.0:
		var mats := []
		for s in n.mesh.get_surface_count():
			mats.append(n.get_surface_override_material(s))
		out.append({"mesh": n.mesh, "xform": xf, "material_override": n.material_override, "surface_materials": mats})
	for c in n.get_children():
		_collect(c, xf, out)


func _sheet(src: Node3D, r, out_dir: String) -> void:
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(0.55, 0.65, 0.75)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color(0.55, 0.6, 0.65)
	root.add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-45, 35, 0)
	sun.shadow_enabled = true
	root.add_child(sun)
	root.add_child(src)
	var imp := MeshInstance3D.new()
	imp.mesh = r.mesh
	root.add_child(imp)
	var cam := Camera3D.new()
	cam.far = 5000.0
	root.add_child(cam)
	root.get_viewport().size = CELL
	# warm up the impostor shader once
	imp.visible = true
	src.visible = false
	for _f in 6:
		await RenderingServer.frame_post_draw
	var sheet := Image.create_empty(CELL.x * 2, CELL.y * VIEWS.size(), false, Image.FORMAT_RGBA8)
	var center: Vector3 = r.pivot
	for i in VIEWS.size():
		var v = VIEWS[i]
		var yaw := deg_to_rad(v[0])
		var pitch := deg_to_rad(v[1])
		var dist: float = r.radius * v[2]
		var dir := Vector3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
		cam.fov = rad_to_deg(2.0 * atan(r.radius * 1.1 / dist))
		cam.look_at_from_position(center + dir * dist, center, Vector3.UP)
		for k in 2:  # 0 = source, 1 = impostor, same camera
			src.visible = k == 0
			imp.visible = k == 1
			for _f in 3:
				await RenderingServer.frame_post_draw
			var img := root.get_viewport().get_texture().get_image()
			img.convert(Image.FORMAT_RGBA8)
			img.resize(CELL.x, CELL.y)
			sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(CELL.x * k, CELL.y * i))
	sheet.save_png(out_dir.path_join("sheet.png"))
	print("sheet: ", out_dir.path_join("sheet.png"))
