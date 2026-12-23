extends SceneTree
## Checks what the atlases hold against the truth: a sphere (analytic normal and depth) and a ball of random
## alpha-tested cards (the same capture at 8x the resolution, averaged). Exits 1 past the limits.
## Windowed (needs a renderer), a few seconds:
##   godot --path . --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor_encoding.gd

const Capture = preload("../../src/capture.gd")
const Postprocess = preload("../../src/postprocess.gd")
const Octa = preload("../../src/octa.gd")
const FRAMES := 5
const PX := 48
const MAX_TILT := 1.0  # degrees, mean normal over all texels against the true mean
const MAX_DEPTH := 0.02  # bake radii, mean error


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var ok := true
	var ball := SphereMesh.new()
	ball.radius = 3.0
	ball.height = 6.0
	ball.radial_segments = 96
	ball.rings = 48
	ball.material = StandardMaterial3D.new()
	var parts := [{"mesh": ball, "xform": Transform3D(Basis(), Vector3(0, 3, 0))}]
	var b := await _bake(parts, PX)
	ok = _sphere(b) and ok
	ok = await _cards() and ok
	quit(0 if ok else 1)


func _sphere(b: Dictionary) -> bool:
	var acc := {"s": Vector3.ZERO, "w": Vector3.ZERO, "a": 0.0, "d": 0.0, "n": 0}
	_each(b, func(_f: Vector2i, _p: Vector2i, q: Vector2, nv: Vector3, z: float, a: float) -> void:
		if a < 0.99 or q.length() > 2.85:
			return
		var want := Vector3(q.x, q.y, sqrt(9.0 - q.length_squared())) / 3.0
		acc.s += nv
		acc.w += want
		acc.a += rad_to_deg(nv.angle_to(want))
		acc.d += absf(z - want.z * 3.0 / float(b.radius))
		acc.n += 1)
	return _report("sphere", rad_to_deg(acc.s.angle_to(acc.w)), acc.a / acc.n, acc.d / acc.n, acc.n)


func _cards() -> bool:
	seed(7)
	var img := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			img.set_pixel(x, y, Color(0.3, 0.6, 0.2, 1.0 if sin(x * 0.4) * sin(y * 0.4) > -0.2 else 0.0))
	# no mipmaps: at the lower resolution they would close the holes, a real difference in what is visible
	var mat := StandardMaterial3D.new()
	mat.albedo_texture = ImageTexture.create_from_image(img)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_material(mat)
	for i in 500:
		var dir := Vector3(randfn(0, 1), randfn(0, 1), randfn(0, 1)).normalized()
		var at := dir * 3.0 * pow(randf(), 1.0 / 3.0) + Vector3(0, 3, 0)
		var bs := Basis(Vector3(randfn(0, 1), randfn(0, 1), randfn(0, 1)).normalized(), randf() * TAU)
		for c in [[0, 0], [1, 0], [1, 1], [0, 0], [1, 1], [0, 1]]:
			st.set_normal(bs.z)
			st.set_uv(Vector2(c[0], c[1]))
			st.add_vertex(at + bs * Vector3((c[0] - 0.5) * 0.4, (c[1] - 0.5) * 0.4, 0))
	var parts := [{"mesh": st.commit(), "xform": Transform3D()}]
	var lo := await _bake(parts, PX)
	var hi := await _bake(parts, PX * 8)
	var ref := {}  # low texel -> [normal sum, depth sum, alpha sum]
	_each(hi, func(f: Vector2i, p: Vector2i, _q: Vector2, nv: Vector3, z: float, a: float) -> void:
		if a <= 0.0:
			return
		var k := f * 1000 + p / 8
		var r: Array = ref.get_or_add(k, [Vector3.ZERO, 0.0, 0.0])
		r[0] += nv * a
		r[1] += z * a
		r[2] += a)
	var acc := {"s": Vector3.ZERO, "w": Vector3.ZERO, "a": 0.0, "d": 0.0, "n": 0}
	_each(lo, func(f: Vector2i, p: Vector2i, _q: Vector2, nv: Vector3, z: float, a: float) -> void:
		var r: Array = ref.get(f * 1000 + p, [])
		if a < 0.25 or r.is_empty() or r[0].length() < 0.3 * r[2]:
			return  # faces cancel out: no meaningful direction
		var want: Vector3 = r[0].normalized()
		acc.s += nv
		acc.w += want
		acc.a += rad_to_deg(nv.angle_to(want))
		acc.d += z - r[1] / r[2]  # signed: the bias, single texels sample differently
		acc.n += 1)
	return _report("cards", rad_to_deg(acc.s.angle_to(acc.w)), acc.a / acc.n, absf(acc.d / acc.n), acc.n)


func _report(name: String, tilt: float, angle: float, depth: float, n: int) -> bool:
	var ok := n > 500 and tilt < MAX_TILT and depth < MAX_DEPTH
	print("%s %-7s mean normal tilt %.2f deg, per texel %.2f deg, depth error %.4f radii (%d texels)" % ["PASS" if ok else "FAIL", name, tilt, angle, depth, n])
	return ok


func _bake(parts: Array, px: int) -> Dictionary:
	var bounds := Capture.bounds(parts)
	var tile := Vector2i(px, px)
	var cap: Dictionary = await Capture.capture(parts, FRAMES, tile, true, {}, {}, Vector4.ZERO)
	var post := Postprocess.run(cap.albedo, cap.normal, cap.data, FRAMES, tile, 0.5, false)
	if post.has("error"):
		push_error(post.error)
	return {"alb": post.albedo, "nrm": post.normal, "px": px, "radius": bounds.radius}


## f(frame, texel, offset on the view plane (m, y up), view-space normal, depth (radii), alpha) for every texel.
func _each(b: Dictionary, f: Callable) -> void:
	var px: int = b.px
	for fy in FRAMES:
		for fx in FRAMES:
			for y in px:
				for x in px:
					var p := Vector2i(fx * px + x, fy * px + y)
					var c: Color = b.nrm.get_pixelv(p)
					var e := Vector2(c.r, c.g) * 2.0 - Vector2.ONE
					var nv := Vector3(e.x, e.y, 1.0 - absf(e.x) - absf(e.y))
					var k := clampf(-nv.z, 0.0, 1.0)
					nv.x += -k if nv.x >= 0.0 else k
					nv.y += -k if nv.y >= 0.0 else k
					var q := (Vector2(x + 0.5, y + 0.5) / px * 2.0 - Vector2.ONE) * float(b.radius)
					f.call(Vector2i(fx, fy), Vector2i(x, y), Vector2(q.x, -q.y), nv.normalized(), c.b * 2.0 - 1.0, b.alb.get_pixelv(p).a)
