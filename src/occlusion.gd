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


## Runtime self-shadowing volume over the bake sphere (RG8 3D texture): R = leaf / bark density
## (extinction per bake radius, divided by sigma_max), G = openness (Occlusion.field: mean transmittance
## toward the sky, the AO term). The impostor shader marches R toward each light from the texel's point.
## Triangle area is splatted (sub-sampled over large triangles) and blurred once (3x3x3), so cards
## larger than a voxel spread over the voxels they cross.
## Only the opaque part of a cutout card blocks light: each triangle's area is weighted by the share of its UV area
## whose alpha passes the material's cutout (opaque_faces), so leaf cards count their leaves, not their quads. The
## openness field (area only) gets the mean of that share as an extinction factor.
## Returns {tex: ImageTexture3D, sigma_max: float, opaque_fraction: float (area-weighted), origin, extent, res, native}.
static func density_volume(parts: Array, pivot: Vector3, radius: float, res: int, dir_count: int, extinction: float) -> Dictionary:
	var of := opaque_faces(parts)
	var f := field(parts, pivot, radius, res, dir_count, extinction * float(of.fraction))
	res = f.res
	var origin := pivot - Vector3.ONE * radius
	var size := radius * 2.0 / res
	var n := res * res * res
	var area := PackedFloat32Array()
	area.resize(n)
	var inv := 1.0 / size
	var pos: PackedVector3Array = of.pos
	var wts: PackedFloat32Array = of.weight
	for t in wts.size():
		var a := pos[t * 3]
		var b := pos[t * 3 + 1]
		var c := pos[t * 3 + 2]
		var tri := 0.5 * (b - a).cross(c - a).length() * wts[t]
		if tri <= 0.0:
			continue
		var k := clampi(int(ceil(maxf((b - a).length(), (c - a).length()) * inv * 2.0)), 1, 8)
		var share := tri / float(k * (k + 1) / 2)
		for u in k:
			for v in k - u:
				var q := ((a + (b - a) * ((u + 0.33) / k) + (c - a) * ((v + 0.33) / k)) - origin) * inv
				var x := int(q.x)
				var y := int(q.y)
				var z := int(q.z)
				if x >= 0 and y >= 0 and z >= 0 and x < res and y < res and z < res:
					area[x + y * res + z * res * res] += share
	# sigma (per metre) = 0.5 * extinction * area / volume (two-sided leaves at random angles block
	# half their area); then per bake radius
	var k_sigma := 0.5 * extinction * inv * inv * inv * radius
	var sig := PackedFloat32Array()
	sig.resize(n)
	var smax := 1e-6
	for z in res:
		for y in res:
			for x in res:
				var sum := 0.0
				var w := 0.0
				for dz in range(-1, 2):
					for dy in range(-1, 2):
						for dx in range(-1, 2):
							var xx := x + dx
							var yy := y + dy
							var zz := z + dz
							if xx < 0 or yy < 0 or zz < 0 or xx >= res or yy >= res or zz >= res:
								continue
							var ww := 1.0 if (dx == 0 and dy == 0 and dz == 0) else 0.5 / (absi(dx) + absi(dy) + absi(dz))
							sum += area[xx + yy * res + zz * res * res] * ww
							w += ww
				var v := sum / w * k_sigma
				sig[x + y * res + z * res * res] = v
				smax = maxf(smax, v)
	var open: PackedFloat32Array = f.values
	var slices: Array[Image] = []
	for z in res:
		var bytes := PackedByteArray()
		bytes.resize(res * res * 2)
		var o := z * res * res
		for i in res * res:
			bytes[i * 2] = clampi(int(sig[o + i] / smax * 255.0 + 0.5), 0, 255)
			bytes[i * 2 + 1] = clampi(int(open[o + i] * 255.0 + 0.5), 0, 255)
		slices.append(Image.create_from_data(res, res, false, Image.FORMAT_RG8, bytes))
	var tex := ImageTexture3D.new()
	tex.create(Image.FORMAT_RG8, res, res, res, false, slices)
	return {"tex": tex, "images": slices, "sigma_max": smax, "opaque_fraction": of.fraction, "origin": origin, "extent": radius * 2.0, "res": res, "native": f.native}


## Triangles of all parts in prefab space, each with the opaque share of its area (1 for opaque materials):
## {pos: PackedVector3Array (3 per triangle), weight: PackedFloat32Array, fraction: float (area-weighted mean)}.
## The share is the fraction of OPAQUE_SAMPLES points over the triangle's UVs whose alpha reaches the cutout
## (material_cutout). Meshes without arrays (non-ArrayMesh) fall back to get_faces() at weight 1.
static func opaque_faces(parts: Array) -> Dictionary:
	var pos := PackedVector3Array()
	var wts := PackedFloat32Array()
	var cache := {}  # Material -> cutout dict (or {})
	var images := {}  # Texture2D -> decompressed Image, this call only (a 4k RGBA8 texture is 64 MB)
	var area_sum := 0.0
	var opaque_sum := 0.0
	for p in parts:
		var xf: Transform3D = p.xform
		var mesh := p.mesh as Mesh
		var mats: Array = p.get("surface_materials", [])
		if not (mesh is ArrayMesh or mesh is PrimitiveMesh):
			var faces := mesh.get_faces()
			for t in range(0, faces.size(), 3):
				var a := xf * faces[t]
				var b := xf * faces[t + 1]
				var c := xf * faces[t + 2]
				pos.append_array([a, b, c])
				wts.append(1.0)
				var ar := 0.5 * (b - a).cross(c - a).length()
				area_sum += ar
				opaque_sum += ar
			continue
		for s in mesh.get_surface_count():
			var m: Material = p.get("material_override")
			if m == null and s < mats.size():
				m = mats[s]
			if m == null:
				m = mesh.surface_get_material(s)
			if m != null and not cache.has(m):
				cache[m] = material_cutout(m, images)
			var cut: Dictionary = cache.get(m, {}) if m != null else {}
			var arr := mesh.surface_get_arrays(s)
			var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			var uvs = arr[Mesh.ARRAY_TEX_UV]
			var idx = arr[Mesh.ARRAY_INDEX]
			var has_idx: bool = idx is PackedInt32Array and (idx as PackedInt32Array).size() > 0
			var count: int = (idx as PackedInt32Array).size() if has_idx else verts.size()
			var use_uv: bool = not cut.is_empty() and uvs is PackedVector2Array and (uvs as PackedVector2Array).size() == verts.size()
			for t in range(0, count - 2, 3):
				var i0: int = idx[t] if has_idx else t
				var i1: int = idx[t + 1] if has_idx else t + 1
				var i2: int = idx[t + 2] if has_idx else t + 2
				var a := xf * verts[i0]
				var b := xf * verts[i1]
				var c := xf * verts[i2]
				var w := 1.0
				if not cut.is_empty():
					w = _uv_opaque(cut, uvs[i0], uvs[i1], uvs[i2]) if use_uv else float(cut.mean)
				pos.append_array([a, b, c])
				wts.append(w)
				var ar := 0.5 * (b - a).cross(c - a).length()
				area_sum += ar
				opaque_sum += ar * w
	return {"pos": pos, "weight": wts, "fraction": opaque_sum / area_sum if area_sum > 0.0 else 1.0}


## Barycentric sample points (inside the triangle) for a triangle's opaque share.
const OPAQUE_SAMPLES: Array[Vector2] = [Vector2(0.333, 0.333), Vector2(0.1, 0.1), Vector2(0.8, 0.1), Vector2(0.1, 0.8),
	Vector2(0.45, 0.1), Vector2(0.1, 0.45), Vector2(0.45, 0.45), Vector2(0.6, 0.2), Vector2(0.2, 0.6)]


static func _uv_opaque(cut: Dictionary, u0: Vector2, u1: Vector2, u2: Vector2) -> float:
	var img: Image = cut.img
	var sz := Vector2(img.get_size())
	var scale: Vector2 = cut.uv_scale
	var offset: Vector2 = cut.uv_offset
	var thr: float = cut.cutout
	var base: float = cut.base_alpha
	var hit := 0
	for bc in OPAQUE_SAMPLES:
		var uv := (u0 + (u1 - u0) * bc.x + (u2 - u0) * bc.y) * scale + offset
		var px := Vector2i(int(fposmod(uv.x, 1.0) * sz.x), int(fposmod(uv.y, 1.0) * sz.y))
		if img.get_pixelv(px.clamp(Vector2i.ZERO, img.get_size() - Vector2i.ONE)).a * base >= thr:
			hit += 1
	return float(hit) / OPAQUE_SAMPLES.size()


## Alpha cutout of a material, as the capture's normal pass reads it (capture.gd _normal_material): ShaderMaterials
## with an albedo_texture and an alpha_scissor_threshold uniform, BaseMaterial3D with transparency (scissor at its
## threshold, other modes at 0.5). {} = opaque. Else {img, cutout, uv_scale, uv_offset, base_alpha, mean}, mean = the
## texture's own opaque share (for triangles without UVs). images: Texture2D -> Image cache shared by the caller.
static func material_cutout(m: Material, images := {}) -> Dictionary:
	var tex: Texture2D = null
	var out := {"cutout": 0.5, "uv_scale": Vector2.ONE, "uv_offset": Vector2.ZERO, "base_alpha": 1.0}
	var smat := m as ShaderMaterial
	if smat != null:
		if smat.shader == null:
			return {}
		var names := {}
		for u in smat.shader.get_shader_uniform_list():
			names[StringName(u.name)] = true
		if names.has(&"albedo_texture") and names.has(&"alpha_scissor_threshold"):
			tex = smat.get_shader_parameter(&"albedo_texture") as Texture2D
			out.cutout = float(smat.get_shader_parameter(&"alpha_scissor_threshold"))
		else:
			# Other cutout shaders (e.g. converted UE masters: ALPHA from a texture expression, a literal threshold):
			# the alpha of the first source_color texture, cut at the shader's ALPHA_SCISSOR_THRESHOLD.
			var guess := _guess_cutout(smat)
			if guess.is_empty():
				return {}
			tex = guess.tex
			out.cutout = guess.cutout
	else:
		var b := m as BaseMaterial3D
		if b == null or b.transparency == BaseMaterial3D.TRANSPARENCY_DISABLED:
			return {}
		tex = b.albedo_texture
		out.cutout = b.alpha_scissor_threshold if b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR else 0.5
		out.base_alpha = b.albedo_color.a
		out.uv_scale = Vector2(b.uv1_scale.x, b.uv1_scale.y)
		out.uv_offset = Vector2(b.uv1_offset.x, b.uv1_offset.y)
	if tex == null:
		return {}
	var img: Image = images.get(tex)
	if img == null:
		img = tex.get_image()
		if img == null:
			return {}
		img = img.duplicate() as Image
		if img.is_compressed():
			img.decompress()
		img.clear_mipmaps()
		if img.get_format() != Image.FORMAT_RGBA8:
			img.convert(Image.FORMAT_RGBA8)
		images[tex] = img
	out.img = img
	# the texture's own opaque share, on a coarse grid
	var hit := 0
	var tot := 0
	var step := maxi(1, img.get_width() / 64)
	for y in range(0, img.get_height(), step):
		for x in range(0, img.get_width(), step):
			tot += 1
			if img.get_pixel(x, y).a * float(out.base_alpha) >= float(out.cutout):
				hit += 1
	out.mean = float(hit) / maxf(tot, 1)
	return out


## {tex, cutout} for a cutout ShaderMaterial outside the naming convention, read from its code: the threshold is the
## value written to ALPHA_SCISSOR_THRESHOLD (a literal or a float uniform), the alpha the first `source_color`
## sampler2D's. {} when the shader has no scissor or no such texture is set.
static func _guess_cutout(smat: ShaderMaterial) -> Dictionary:
	var code := smat.shader.code
	var re_thr := RegEx.create_from_string("ALPHA_SCISSOR_THRESHOLD\\s*=\\s*([A-Za-z_][A-Za-z0-9_]*|[0-9.]+)\\s*;")
	var m_thr := re_thr.search(code)
	if m_thr == null:
		return {}
	var thr_s := m_thr.get_string(1)
	var thr := 0.5
	if thr_s.is_valid_float():
		thr = thr_s.to_float()
	else:
		var v = smat.get_shader_parameter(StringName(thr_s))
		if not (v is float or v is int):
			return {}
		thr = float(v)
	var re_tex := RegEx.create_from_string("uniform\\s+sampler2D\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*:[^;]*source_color")
	for m in re_tex.search_all(code):
		var t = smat.get_shader_parameter(StringName(m.get_string(1)))
		if t is Texture2D:
			return {"tex": t, "cutout": thr}
	return {}


## Returns {tex: ImageTexture3D, values: PackedFloat32Array, origin: Vector3, extent: float, res: int, native: bool}.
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
	return {"tex": tex, "values": values, "origin": origin, "extent": radius * 2.0, "res": res, "native": native}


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
