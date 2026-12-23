extends RefCounted
#! namespace ImpostorBake class Octa
## Octahedral view mapping, mirrored exactly in impostor.gdshader.
## Directions point from the object's pivot towards the viewer (y up).
## Frame (x, y) of an N x N grid sits at coord (x, y) / (N - 1) in [0, 1]^2.
## Adapted from godot-imposter (MIT, Zhang Juntao) / Godot-Octahedral-Impostors (wojtekpil).


## [0,1]^2 -> unit direction.
static func decode(coord: Vector2, hemi: bool) -> Vector3:
	var p: Vector3
	if hemi:
		p = Vector3(coord.x - coord.y, 0.0, -1.0 + coord.x + coord.y)
		p.y = 1.0 - absf(p.x) - absf(p.z)
	else:
		var c := (coord - Vector2(0.5, 0.5)) * 2.0
		p = Vector3(c.x, 0.0, c.y)
		var ax := absf(p.x)
		var az := absf(p.z)
		p.y = 1.0 - ax - az
		if p.y < 0.0:
			p.x = signf(p.x) * (1.0 - az)
			p.z = signf(p.z) * (1.0 - ax)
	return p.normalized()


## Unit direction -> [0,1]^2 (hemi clamps directions below the horizon onto it).
static func encode(d: Vector3, hemi: bool) -> Vector2:
	if hemi:
		d.y = maxf(d.y, 0.0)
		var s := absf(d.x) + absf(d.y) + absf(d.z)
		var o := d / maxf(s, 1e-6)
		return (Vector2(o.x + o.z, o.z - o.x) + Vector2.ONE) * 0.5
	var octant := Vector3(signf(d.x), signf(d.y), signf(d.z))
	var o := d / maxf(d.dot(octant), 1e-6)
	if o.y < 0.0:
		var a := o.abs()
		o.x = octant.x * (1.0 - a.z)
		o.z = octant.z * (1.0 - a.x)
	return (Vector2(o.x, o.z) + Vector2.ONE) * 0.5


## Billboard / capture basis for a view direction: columns (right, up, dir). The camera of frame
## d looks along -dir; the runtime quad for view d lies in the right/up plane.
static func view_basis(d: Vector3) -> Basis:
	var up := Vector3(0, 0, 1) if absf(d.y) > 0.999 else Vector3.UP
	var x := up.cross(d).normalized()
	var y := d.cross(x)
	return Basis(x, y, d)


## Half size (metres) of the plane captured for view direction d. extent = (horizontal radius, half height, tile half
## width, tile half height) of the object, a vertical cylinder around the pivot (Capture.bounds); the tile grows (same
## aspect) for views that show more than its height. extent.x <= 0: the bounding sphere. Mirrored in
## impostor_octa.gdshaderinc (imp_frame_half).
static func frame_half(d: Vector3, extent: Vector4, radius: float) -> Vector2:
	if extent.x <= 0.0:
		return Vector2(radius, radius)
	var h := extent.y * sqrt(maxf(1.0 - d.y * d.y, 0.0)) + extent.x * absf(d.y)
	return Vector2(extent.z, extent.w) * maxf(1.0, h / extent.w)


static func frame_dir(fx: int, fy: int, n: int, hemi: bool) -> Vector3:
	return decode(Vector2(fx, fy) / float(maxi(n - 1, 1)), hemi)
