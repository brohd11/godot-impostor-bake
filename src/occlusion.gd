extends RefCounted
#! namespace ImpostorBake class Occlusion
## Self-occlusion of a porous object (a tree crown) as a 3D texture over the bake sphere.
## Triangle area becomes optical depth per voxel (randomly oriented two-sided leaves block about
## half their area); a voxel's openness is the mean transmittance toward the sky (directions above
## -15 degrees: the ground blocks the rest). The capture samples it at each visible surface point,
## so the impostor gets an occlusion term that does not depend on the lighting: AO for ambient /
## SDFGI and, through AO_LIGHT_AFFECT, a stand-in for the crown shadowing itself.
## Uses GeomNative.occlusion_field when the extension is loaded, else a coarse GDScript version.

const FALLBACK_RES := 16


## Returns {tex: ImageTexture3D, origin: Vector3, extent: float, res: int, native: bool}.
static func field(parts: Array, pivot: Vector3, radius: float, res: int, dir_count: int, extinction: float) -> Dictionary:
	var native := ClassDB.class_exists("GeomNative")
	if not native:
		res = mini(res, FALLBACK_RES)
	res = maxi(res, 4)
	var origin := pivot - Vector3.ONE * radius
	var size := radius * 2.0 / res
	var dims := Vector3i(res, res, res)
	var dirs := directions(dir_count)
	var values: PackedFloat32Array
	if native:
		values = ClassDB.instantiate("GeomNative").occlusion_field(parts, origin, size, dims, dirs, extinction)
	else:
		values = _field_gd(parts, origin, size, res, dirs, extinction)
	var slices: Array[Image] = []
	for z in res:
		var bytes := PackedByteArray()
		bytes.resize(res * res)
		var o := z * res * res
		for i in res * res:
			bytes[i] = clampi(int(values[o + i] * 255.0 + 0.5), 0, 255)
		slices.append(Image.create_from_data(res, res, false, Image.FORMAT_R8, bytes))
	var tex := ImageTexture3D.new()
	tex.create(Image.FORMAT_R8, res, res, res, false, slices)
	return {"tex": tex, "origin": origin, "extent": radius * 2.0, "res": res, "native": native}


## Fibonacci-sphere directions with y > -0.25.
static func directions(count: int) -> PackedVector3Array:
	var out := PackedVector3Array()
	var total := int(ceil(count / 0.625))  # fraction of the sphere above y = -0.25
	var golden := PI * (3.0 - sqrt(5.0))
	for i in total:
		var y := 1.0 - (i + 0.5) / total * 2.0
		if y <= -0.25:
			break
		var r := sqrt(1.0 - y * y)
		out.append(Vector3(cos(golden * i) * r, y, sin(golden * i) * r))
	return out


static func _field_gd(parts: Array, origin: Vector3, size: float, res: int, dirs: PackedVector3Array, extinction: float) -> PackedFloat32Array:
	var n := res * res * res
	var tau := PackedFloat32Array()
	tau.resize(n)
	var inv := 1.0 / size
	for p in parts:
		var xf: Transform3D = p.xform
		var faces := (p.mesh as Mesh).get_faces()
		for t in range(0, faces.size(), 3):
			var a := xf * faces[t]
			var b := xf * faces[t + 1]
			var c := xf * faces[t + 2]
			var area := 0.5 * (b - a).cross(c - a).length()
			# coarse grid: one splat at the centroid per triangle is enough
			var q := ((a + b + c) / 3.0 - origin) * inv
			var x := int(q.x)
			var y := int(q.y)
			var z := int(q.z)
			if x >= 0 and y >= 0 and z >= 0 and x < res and y < res and z < res:
				tau[x + y * res + z * res * res] += area
	var k := 0.5 * extinction * inv * inv
	for i in n:
		tau[i] *= k
	var out := PackedFloat32Array()
	out.resize(n)
	for z in res:
		for y in res:
			for x in res:
				var i := x + y * res + z * res * res
				var sum := 0.0
				for d in dirs:
					var pos := Vector3(x + 0.5, y + 0.5, z + 0.5)
					var depth := 0.5 * tau[i]
					while depth < 8.0:
						pos += d
						if pos.x < 0 or pos.y < 0 or pos.z < 0 or pos.x >= res or pos.y >= res or pos.z >= res:
							break
						depth += tau[int(pos.x) + int(pos.y) * res + int(pos.z) * res * res]
					sum += exp(-depth)
				out[i] = sum / dirs.size()
	return out
