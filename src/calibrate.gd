extends RefCounted
#! namespace ImpostorBake class Calibrate
## Matches a baked impostor's brightness to its source mesh: renders both at the switch distance (same camera, pixel
## scale of a 1080p screen) under nine sun directions and under ambient light only, and solves the runtime knobs that
## the capture cannot know: how the mesh's own shadow map and its crossed cards share out the light.
##   transmit_scale + occlusion_light_affect: self-shadow density, and the light that still reaches the deepest leaves
##     (1 - affect). An exponential alone is too dark on the long paths a back-lit view shows.
##   back_face_mix (direct light), occlusion_strength (ambient), albedo_tint (what is left).
##   alpha_gain, alpha_gain_far: first, so that the impostor covers as much as the mesh at the switch, and keeps that
##     area at FAR times the distance.
## Lights: a default sky and one sun, both at energy 1. The light an impostor returns is linear in all but the density, so two variants per density, two without self-shadow
## and two for ambient give every combination; a grid search then minimises the log ratio to the mesh. Both sides
## render over a transparent background into linear half floats: mean colour = sum / coverage, free of edge bias.
## Knobs set explicitly (Options.explicit) are kept at their value. Coroutine.

const Capture = preload("capture.gd")

const ELEVATIONS := [15.0, 35.0, 60.0]
const AZIMUTHS := [0.0, 90.0, 180.0]  # 0 = sun behind the camera, 180 = behind the tree
const YAWS := [0.0, 120.0]            # sides of the tree
const GAIN_MIN := 0.75
const GAIN_MAX := 1.8
const FAR := 8.0                      # alpha_gain_far distance / match distance (the shader blends over 3 doublings)
const TINT_MIN := 0.8
const TINT_MAX := 1.25
const CROWN_SUN := &"crown_sun_dir"   # project global of mesh shaders that shadow their own crown (optional)
const DENSITIES := [0.6, 1.0, 1.7, 3.0, 5.0]  # transmit_scale candidates


## Returns {distance, alpha_gain, alpha_gain_far, transmit_scale, back_face_mix, occlusion_light_affect, occlusion_strength, albedo_tint: Color, rms_before, rms_after (log
## ratio), ratios: {front, side, back, amb} after, ms, warning?}; empty when nothing could be measured.
static func run(parts: Array, mesh: Mesh, pivot: Vector3, radius: float, opts: RefCounted) -> Dictionary:
	var tree := Engine.get_main_loop() as SceneTree
	var mat := mesh.surface_get_material(0) as ShaderMaterial
	if tree == null or mat == null:
		return {}
	var t0 := Time.get_ticks_msec()
	var dist: float = opts.match_distance if opts.match_distance > 0.0 else (opts.begin_distance if opts.begin_distance > 0.0 else 60.0)
	dist = maxf(dist, radius * 3.0)
	# A power of two, a bit wider than the tree: _measure averages through mipmaps, and those drop a row at every odd size,
	# which would weigh a small tree in the middle of the view too much.
	var fit_px := clampi(int(2.2 * radius * 540.0 / (dist * tan(deg_to_rad(37.5)))), 48, 1024)
	var px := nearest_po2(fit_px)
	var fov := rad_to_deg(2.0 * atan(1.1 * radius / dist * px / fit_px))
	var holder := Node.new()
	holder.name = "ImpostorMatch"
	var stages := []  # [mesh stage, impostor stage]: separate worlds, so neither shadows the other
	var env := _environment()
	for k in 2:
		stages.append(_stage(holder, env))
	var turn := [Node3D.new(), Node3D.new()]
	for k in 2:
		stages[k].root.add_child(turn[k])
	for p in parts:
		var mi := MeshInstance3D.new()
		mi.mesh = p.mesh
		mi.transform = p.xform
		mi.material_override = p.get("material_override")
		var mats: Array = p.get("surface_materials", [])
		for s in mini(mats.size(), (p.mesh as Mesh).get_surface_count()):
			if mats[s] != null:
				mi.set_surface_override_material(s, mats[s])
		turn[0].add_child(mi)
	# variants: 2 without self-shadow (back_face_mix 0, 1), then 2 per density
	var densities: Array = [float(opts.transmit_scale)] if opts.explicit.has("transmit_scale") or not opts.occlusion else DENSITIES
	var base := float(mesh.get_meta(&"impostor_density", 1.0))
	var count := 2 + densities.size() * 2
	var variants: Array[ShaderMaterial] = []
	var views: Array[SubViewport] = [_view(stages[0], px, fov, pivot, dist, 1)]
	for k in count:
		var m := mat.duplicate() as ShaderMaterial
		m.set_shader_parameter("begin_distance", 0.0)
		variants.append(m)
		var mi := MeshInstance3D.new()
		mi.mesh = mesh
		mi.layers = 1 << k
		mi.set_surface_override_material(0, m)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if opts.cast_shadows else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		turn[1].add_child(mi)
		views.append(_view(stages[1], px, fov, pivot, dist, 1 << k))
	tree.root.add_child(holder)
	var calm = Capture._calm_wind()
	var has_crown := ProjectSettings.has_setting("shader_globals/" + CROWN_SUN)

	var gain := Vector2(opts.alpha_gain, opts.alpha_gain_far)
	var solved := await _match_coverage(stages, turn, variants, views, pivot, dist)
	if not opts.explicit.has("alpha_gain"):
		gain.x = solved.x
	if not opts.explicit.has("alpha_gain_far"):
		gain.y = solved.y
	for v in variants:
		v.set_shader_parameter("alpha_gain", gain.x)
		v.set_shader_parameter("alpha_gain_far", gain.y)

	var cases := []  # [azimuth index (3 = ambient), mesh lum, [variant lums]]
	for yaw in YAWS:
		_turn(turn, pivot, yaw)
		for k in count:
			variants[k].set_shader_parameter("back_face_mix", float(k & 1))
			variants[k].set_shader_parameter("occlusion_light_affect", 1.0 if k > 1 and opts.occlusion else 0.0)
			variants[k].set_shader_parameter("density_max", base * float(densities[maxi(k / 2 - 1, 0)]))
			variants[k].set_shader_parameter("albedo_tint", Vector4.ONE)
		# the sky stays on: the sun's share is what it adds
		_light(stages, null, has_crown)
		var sky := await _measure_sky(views)
		for e in ELEVATIONS:
			for a in AZIMUTHS.size():
				_light(stages, Vector3(-e, AZIMUTHS[a], 0.0), has_crown)
				var l := await _measure(views)
				for i in l.size():
					l[i] = maxf(l[i] - sky[i], 0.0)
				cases.append([a, l[0], l.slice(1)])
		# ambient: strength 0 and 1
		for k in 2:
			variants[k].set_shader_parameter("occlusion_strength", float(k & 1) if opts.occlusion else 0.0)
		_light(stages, null, has_crown)
		var amb := await _measure_sky(views.slice(0, 3))
		cases.append([3, amb[0], amb.slice(1)])
	var usable := cases.all(func(c: Array) -> bool: return c[1] > 1e-6 and c[2].all(func(v: float) -> bool: return v > 1e-6))
	var out := {}
	if usable:
		out = _solve(cases, densities, opts)
		out["distance"] = dist
		out["alpha_gain"] = gain.x
		out["alpha_gain_far"] = gain.y
		# measured with the solved knobs: the tint also scales albedo-coloured back light, so trim it once
		var free_tint: bool = not opts.explicit.has("albedo_tint")
		for pass_i in 2:
			var logs := await _verify(stages, turn, variants, views, pivot, out, base, opts, has_crown)
			var mean := 0.0
			for r in logs:
				mean += r[1] / logs.size()
			if pass_i == 0 and free_tint and absf(mean) > 0.01:
				var c: Color = out.albedo_tint
				var v := clampf(c.r * exp(-mean), TINT_MIN, TINT_MAX)
				out.albedo_tint = Color(v, v, v)
				continue
			var sq := 0.0
			var by := [[], [], [], []]
			for r in logs:
				sq += r[1] * r[1]
				by[r[0]].append(r[1])
			out["rms_after"] = sqrt(sq / logs.size())
			var ratios := {}
			for k in 4:
				ratios[["front", "side", "back", "amb"][k]] = snappedf(exp(by[k].reduce(func(x: float, y: float) -> float: return x + y, 0.0) / by[k].size()), 0.01)
			out["ratios"] = ratios
			break
		var tint: float = (out.albedo_tint as Color).r
		if free_tint and (tint <= TINT_MIN + 1e-3 or tint >= TINT_MAX - 1e-3):
			out["warning"] = "brightness match hit its tint limit (%.2f): the capture and the mesh disagree, check the source material" % tint
	else:
		out["warning"] = "brightness match could not measure the mesh or the impostor: defaults kept"
	if has_crown:
		RenderingServer.global_shader_parameter_set(CROWN_SUN, (ProjectSettings.get_setting("shader_globals/" + CROWN_SUN) as Dictionary).get("value", Vector3.UP))
	Capture._restore_wind(calm)
	tree.root.remove_child(holder)
	holder.free()
	out["ms"] = Time.get_ticks_msec() - t0
	return out


## (alpha_gain, alpha_gain_far) at which the impostor covers the mesh's area, at `dist` and at FAR x dist: each variant takes
## one candidate gain, averaged over turns of the tree.
static func _match_coverage(stages: Array, turn: Array, variants: Array[ShaderMaterial], views: Array[SubViewport], pivot: Vector3, dist: float) -> Vector2:
	var n := variants.size()
	var gains := []
	for k in n:
		gains.append(GAIN_MIN * pow(GAIN_MAX / GAIN_MIN, float(k) / (n - 1)))
		variants[k].set_shader_parameter("alpha_gain", gains[k])
		variants[k].set_shader_parameter("alpha_gain_far", gains[k])
	_light(stages, null, false)
	var out := Vector2.ONE
	var want := 0.0
	for far in 2:
		var scale := FAR if far == 1 else 1.0
		for vp in views:
			(vp.get_child(0) as Camera3D).position = pivot + Vector3(0.0, 0.0, dist * scale)
		var yaws := YAWS if far == 0 else [0.0, 45.0, 90.0, 120.0, 165.0, 240.0]  # few pixels each
		var sums := []
		sums.resize(n + 1)
		sums.fill(0.0)
		for yaw in yaws:
			_turn(turn, pivot, yaw)
			var c := await _measure(views, true)
			for k in n + 1:
				sums[k] += c[k] * scale * scale / yaws.size()
		if far == 0:
			want = sums[0]
		var g: float = gains[-1]
		for k in n:
			if sums[k + 1] >= want:
				g = gains[0] if k == 0 else lerpf(gains[k - 1], gains[k], (want - sums[k]) / maxf(sums[k + 1] - sums[k], 1e-6))
				break
		out[far] = g if want > 0.0 else 1.0
	for vp in views:
		(vp.get_child(0) as Camera3D).position = pivot + Vector3(0.0, 0.0, dist)
	return out


static func _turn(turn: Array, pivot: Vector3, yaw: float) -> void:
	for k in 2:
		turn[k].transform = Transform3D(Basis.IDENTITY, pivot) * Transform3D(Basis(Vector3.UP, deg_to_rad(yaw)), Vector3.ZERO) * Transform3D(Basis.IDENTITY, -pivot)


## Log ratio impostor / mesh per case [azimuth index, log ratio] with the solved knobs on variant 0.
static func _verify(stages: Array, turn: Array, variants: Array[ShaderMaterial], views: Array[SubViewport], pivot: Vector3,
		fit: Dictionary, base: float, opts: RefCounted, has_crown: bool) -> Array:
	var v := variants[0]
	var c: Color = fit.albedo_tint
	v.set_shader_parameter("density_max", float(base) * fit.transmit_scale)
	v.set_shader_parameter("back_face_mix", fit.back_face_mix)
	v.set_shader_parameter("occlusion_light_affect", fit.occlusion_light_affect if opts.occlusion else 0.0)
	v.set_shader_parameter("occlusion_strength", fit.occlusion_strength if opts.occlusion else 0.0)
	v.set_shader_parameter("albedo_tint", Vector4(c.r, c.g, c.b, 1.0))
	var two: Array[SubViewport] = [views[0], views[1]]
	var out := []
	for yaw in YAWS:
		_turn(turn, pivot, yaw)
		_light(stages, null, has_crown)
		var amb := await _measure_sky(two)
		out.append([3, log(amb[1] / amb[0])])
		for e in ELEVATIONS:
			for a in AZIMUTHS.size():
				_light(stages, Vector3(-e, AZIMUTHS[a], 0.0), has_crown)
				var l := await _measure(two)
				out.append([a, log(l[1] / l[0])])
	return out


static func _solve(cases: Array, densities: Array, opts: RefCounted) -> Dictionary:
	var ex: Dictionary = opts.explicit
	var bs := _range(0.0, 0.8, 0.05) if not ex.has("back_face_mix") else [float(opts.back_face_mix)]
	var ls := _range(0.2, 1.0, 0.05) if opts.occlusion and not ex.has("occlusion_light_affect") else [float(opts.occlusion_light_affect)]
	var os := _range(0.0, 1.0, 0.2) if opts.occlusion and not ex.has("occlusion_strength") else [float(opts.occlusion_strength)]
	var tint_free := not ex.has("albedo_tint")
	var fixed_tint: float = (opts.albedo_tint as Color).get_luminance()
	var per_yaw := cases.size() / YAWS.size()
	var score := func(b: float, l: float, o: float, s: int) -> Array:
		var logs := []
		for y in YAWS.size():
			var amb: Array = cases[(y + 1) * per_yaw - 1]
			var ia: float = lerpf(amb[2][0], amb[2][1], o)
			for i in per_yaw - 1:
				var c: Array = cases[y * per_yaw + i]
				var v: Array = c[2]
				logs.append(log((lerpf(lerpf(v[0], v[1], b), lerpf(v[2 + s * 2], v[3 + s * 2], b), l) + ia) / (c[1] + amb[1])))
			logs.append(log(ia / amb[1]))
			logs.append(logs[-1])  # overcast and shade count double
		var mean := 0.0
		for x in logs:
			mean += x / logs.size()
		var t := log(fixed_tint) if not tint_free else clampf(-mean, log(TINT_MIN), log(TINT_MAX))
		var e := 0.0
		for x in logs:
			e += (x + t) * (x + t) / logs.size()
		# mild pull to the physical values: a knob only moves when it pays
		return [e + 0.01 * b * b + 0.01 * (1.0 - l) * (1.0 - l) + 0.02 * t * t + 0.002 * o * o + 0.002 * pow(log(densities[s]), 2.0), t, e]
	var best := [INF, 0.0, 0.0]
	var bk := [0.0, 1.0, 0.0, 0]
	for b in bs:
		for l in ls:
			for o in os:
				for s in densities.size():
					var r: Array = score.call(b, l, o, s)
					if r[0] < best[0]:
						best = r
						bk = [b, l, o, s]
	var before: Array = score.call(float(opts.back_face_mix), float(opts.occlusion_light_affect), float(opts.occlusion_strength), maxi(densities.find(1.0), 0))
	var tint: Color = Color.WHITE * exp(best[1]) if tint_free else opts.albedo_tint
	tint.a = 1.0
	return {"transmit_scale": densities[bk[3]], "back_face_mix": bk[0], "occlusion_light_affect": bk[1], "occlusion_strength": bk[2], "albedo_tint": tint, "rms_before": sqrt(before[2])}


static func _range(a: float, b: float, step: float) -> Array:
	var out := []
	for i in int(round((b - a) / step)) + 1:
		out.append(a + step * i)
	return out


static func _environment() -> Environment:
	var env := Environment.new()
	env.background_mode = Environment.BG_CLEAR_COLOR
	# A sky, not a flat colour: crowns are lit by where their normals point, and glossy leaves reflect it.
	env.sky = Sky.new()
	env.sky.sky_material = ProceduralSkyMaterial.new()
	env.sky.radiance_size = Sky.RADIANCE_SIZE_256
	env.sky.process_mode = Sky.PROCESS_MODE_REALTIME
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	return env


## env: shared by the stages (one sky, so both sides get its light in the same frame).
static func _stage(holder: Node, env: Environment) -> Dictionary:
	var world := World3D.new()
	world.environment = env
	var vp := SubViewport.new()  # only gives the nodes a tree with this world
	vp.world_3d = world
	vp.size = Vector2i(2, 2)
	vp.render_target_update_mode = SubViewport.UPDATE_DISABLED
	holder.add_child(vp)
	var sun := DirectionalLight3D.new()
	sun.layers = 0xFFFFF  # a camera only sees lights on its own layers
	sun.sky_mode = DirectionalLight3D.SKY_MODE_LIGHT_ONLY  # no sun disc in the sky: its light stays the same
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 300.0
	sun.shadow_contact_shadows_allow = false  # their ray hits the impostor's own flat quad when back-lit
	vp.add_child(sun)
	return {"world": world, "root": vp, "sun": sun, "holder": holder}


static func _view(stage: Dictionary, px: int, fov: float, pivot: Vector3, dist: float, layer: int) -> SubViewport:
	var vp := SubViewport.new()
	vp.world_3d = stage.world
	vp.size = Vector2i(px, px)
	vp.use_hdr_2d = true
	vp.transparent_bg = true
	vp.msaa_3d = Viewport.MSAA_4X
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var cam := Camera3D.new()
	cam.fov = fov
	cam.far = dist * (FAR + 1.0) + 100.0
	cam.cull_mask = layer
	cam.position = pivot + Vector3(0.0, 0.0, dist)
	vp.add_child(cam)
	stage.holder.add_child(vp)
	return vp


## Sun at `rot` (degrees) and sky, or sky only (null). Never turn the sky off for a sun-only view: Godot bakes its light when
## the sky changes, bakes it black while its energy is 0, and does not redo it when the energy comes back.
static func _light(stages: Array, rot: Variant, has_crown: bool) -> void:
	for s in stages:
		s.sun.visible = rot != null
		if rot != null:
			s.sun.rotation_degrees = rot
	if has_crown and rot != null:
		RenderingServer.global_shader_parameter_set(CROWN_SUN, Basis.from_euler((rot as Vector3) * PI / 180.0).z)


## _measure under the sky: its light can take a few frames to arrive at the start.
static func _measure_sky(views: Array[SubViewport]) -> Array:
	var out := []
	for _try in 8:
		out = await _measure(views)
		if out.all(func(v: float) -> bool: return v > 1e-5):
			break
	return out


## Mean luminance over the covered part of each view, or its coverage.
static func _measure(views: Array[SubViewport], coverage := false) -> Array:
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var out := []
	for vp in views:
		var img := vp.get_texture().get_image()
		img.convert(Image.FORMAT_RGBAF)
		img.generate_mipmaps()
		var d := img.get_data()
		var o := img.get_mipmap_offset(img.get_mipmap_count())
		var a := d.decode_float(o + 12)
		out.append(a if coverage else (0.2126 * d.decode_float(o) + 0.7152 * d.decode_float(o + 4) + 0.0722 * d.decode_float(o + 8)) / a if a > 1e-6 else 0.0)
	return out
