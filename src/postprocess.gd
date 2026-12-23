extends RefCounted
#! namespace ImpostorBake class Postprocess
## Turns the linear half-float capture atlases (Capture.capture) into the two RGBA8 atlases with mipmaps, on a local
## RenderingDevice:
## - captures are MSAA-resolved over a transparent background, so a partly covered texel holds value * coverage. The
##   value is divided back out once, in linear space, before anything is encoded.
## - every texel nothing covered takes the values of the nearest covered texel of its own tile (jump flooding), so
##   filtering at cutout edges has no background to pull in. The alpha is kept.
## - mipmaps are built per tile (a coarse texel never mixes two views), weighted by alpha: colour in linear light,
##   normals as vectors (averaging octahedral codes goes wrong across the fold).
## - coverage: each level's alpha is rescaled per tile, so that every view keeps the cutout coverage of its full
##   resolution. Tiles too small for statistics (under 256 texels) use the scale of the whole level.
## Output: albedo RGBA8 (sRGB colour, alpha), normal RGBA8 (RG octahedral frame-space normal, B depth, A translucency).

const CODE := """
#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;
layout(set = 0, binding = 0, std430) buffer B0 { uvec2 in_color[]; };   // premultiplied rgba, half
layout(set = 0, binding = 1, std430) buffer B1 { uvec2 in_normal[]; };  // normal * 0.5 + 0.5
layout(set = 0, binding = 2, std430) buffer B2 { uvec2 in_data[]; };    // translucency, depth
layout(set = 0, binding = 3, std430) buffer B3 { uvec2 col[]; };        // straight linear rgb + alpha, all levels
layout(set = 0, binding = 4, std430) buffer B4 { uvec2 nrm[]; };        // vector normal xyz + depth
layout(set = 0, binding = 5, std430) buffer B5 { uint trl[]; };         // translucency
layout(set = 0, binding = 6, std430) buffer B6 { uint seed_a[]; };
layout(set = 0, binding = 7, std430) buffer B7 { uint seed_b[]; };
layout(set = 0, binding = 8, std430) buffer B8 { uint hist[]; };        // per level, tile: 256 alpha bins
layout(set = 0, binding = 9, std430) buffer B9 { float scales[]; };     // per level, tile
layout(set = 0, binding = 10, std430) buffer B10 { uint out_albedo[]; };
layout(set = 0, binding = 11, std430) buffer B11 { uint out_normal[]; };
layout(push_constant, std430) uniform P {
	ivec2 size;       // level 0
	ivec2 tile;
	ivec2 lsize;      // this level
	ivec2 psize;      // previous level
	uint off;         // this level's first texel
	uint poff;
	int mode;
	int frames;
	int level;
	int jump;         // flood step; its sign picks the buffer to read (+ = a)
	float threshold;
	int keep_coverage;
} pc;

const uint NONE = 0xFFFFFFFFu;
const float SEED_ALPHA = 0.05;  // coverage from which a texel's own value is trusted

vec4 unpack4(uvec2 v) { return vec4(unpackHalf2x16(v.x), unpackHalf2x16(v.y)); }
uvec2 pack4(vec4 v) { return uvec2(packHalf2x16(v.xy), packHalf2x16(v.zw)); }
vec3 to_srgb(vec3 c) {
	return mix(c * 12.92, 1.055 * pow(max(c, vec3(1e-8)), vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), c));
}
vec2 oct_enc(vec3 n) {
	n /= max(abs(n.x) + abs(n.y) + abs(n.z), 1e-6);
	vec2 s = vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
	return (n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * s) * 0.5 + 0.5;
}
// Tile holding the centre of a texel of a level.
ivec2 tile_of(ivec2 p, ivec2 ls) {
	return min(ivec2((vec2(p) + 0.5) * vec2(pc.size) / vec2(ls)) / pc.tile, ivec2(pc.frames - 1));
}
uint slot(int level, ivec2 t) { return uint((level * pc.frames + t.y) * pc.frames + t.x); }

void main() {
	ivec2 p = ivec2(gl_GlobalInvocationID.xy);
	if (pc.mode == 5) {  // coverage scale of one tile (x, y) at this level
		if (p.x >= pc.frames || p.y >= pc.frames) return;
		uint me = slot(pc.level, p) * 256u;
		uint ref = slot(0, p) * 256u;
		uint t = uint(pc.threshold * 255.0);
		uint n = 0u, n0 = 0u, c0 = 0u;
		for (uint i = 0u; i < 256u; i++) {
			n += hist[me + i];
			n0 += hist[ref + i];
			c0 += i >= t ? hist[ref + i] : 0u;
		}
		bool pooled = n < 256u;
		int tiles = pc.frames * pc.frames;
		if (pooled) {
			n = 0u; n0 = 0u; c0 = 0u;
			for (int k = 0; k < tiles; k++) {
				uint a = uint(pc.level * tiles + k) * 256u;
				for (uint i = 0u; i < 256u; i++) {
					n += hist[a + i];
					n0 += hist[uint(k) * 256u + i];
					c0 += i >= t ? hist[uint(k) * 256u + i] : 0u;
				}
			}
		}
		float want = float(c0) / float(max(n0, 1u)) * float(n);
		float s = 1.0;
		if (want >= 1.0) {
			float acc = 0.0;
			for (int q = 255; q > 0; q--) {
				if (pooled) {
					for (int k = 0; k < tiles; k++) acc += float(hist[uint(pc.level * tiles + k) * 256u + uint(q)]);
				} else {
					acc += float(hist[me + uint(q)]);
				}
				if (acc >= want) { s = float(t) / float(q); break; }
			}
		}
		scales[slot(pc.level, p)] = s;
		return;
	}
	if (p.x >= pc.lsize.x || p.y >= pc.lsize.y) return;
	uint i = uint(p.y * pc.lsize.x + p.x);
	if (pc.mode == 0) {  // seeds
		seed_a[i] = unpack4(in_color[i]).a >= SEED_ALPHA ? uint(p.x) | uint(p.y) << 16 : NONE;
	} else if (pc.mode == 1) {  // jump flood inside the tile
		bool from_a = pc.jump > 0;
		int j = abs(pc.jump);
		ivec2 t = p / pc.tile;
		uint best = NONE;
		float bd = 1e12;
		for (int y = -1; y <= 1; y++) {
			for (int x = -1; x <= 1; x++) {
				ivec2 q = p + ivec2(x, y) * j;
				if (any(lessThan(q, t * pc.tile)) || any(greaterThanEqual(q, (t + 1) * pc.tile))) continue;
				uint qi = uint(q.y * pc.size.x + q.x);
				uint s = from_a ? seed_a[qi] : seed_b[qi];
				if (s == NONE) continue;
				vec2 d = vec2(int(s & 0xFFFFu), int(s >> 16)) - vec2(p);
				float dd = dot(d, d);
				if (dd < bd) { bd = dd; best = s; }
			}
		}
		if (from_a) seed_b[i] = best; else seed_a[i] = best;
	} else if (pc.mode == 2) {  // un-premultiply, fill
		uint s = pc.jump > 0 ? seed_a[i] : seed_b[i];
		float a = clamp(unpack4(in_color[i]).a, 0.0, 1.0);
		if (s == NONE) {
			col[i] = pack4(vec4(0.0, 0.0, 0.0, a));
			nrm[i] = pack4(vec4(0.0, 0.0, 1.0, 0.5));
			trl[i] = packHalf2x16(vec2(1.0, 0.0));
			return;
		}
		uint si = (s >> 16) * uint(pc.size.x) + (s & 0xFFFFu);
		vec4 c = unpack4(in_color[si]);
		vec4 n = unpack4(in_normal[si]);
		vec4 d = unpack4(in_data[si]);
		col[i] = pack4(vec4(clamp(c.rgb / c.a, 0.0, 1.0), a));
		nrm[i] = pack4(vec4(n.xyz / max(n.a, 1e-4) * 2.0 - 1.0, clamp(d.g / max(d.a, 1e-4), 0.0, 1.0)));
		trl[i] = packHalf2x16(vec2(clamp(d.r / max(d.a, 1e-4), 0.0, 1.0), 0.0));
	} else if (pc.mode == 3) {  // next mip level: area- and alpha-weighted, own tile only
		vec2 k = vec2(pc.psize) / vec2(pc.lsize);
		vec2 lo = vec2(p) * k;
		vec2 hi = lo + k;
		ivec2 t = tile_of(p, pc.lsize);
		vec4 c = vec4(0.0);
		vec4 n = vec4(0.0);
		float tr = 0.0;
		float area = 0.0;
		float wsum = 0.0;
		for (int y = int(lo.y); y < min(int(ceil(hi.y - 1e-4)), pc.psize.y); y++) {
			for (int x = int(lo.x); x < min(int(ceil(hi.x - 1e-4)), pc.psize.x); x++) {
				ivec2 q = ivec2(x, y);
				if (tile_of(q, pc.psize) != t) continue;
				vec2 o = min(hi, vec2(q) + 1.0) - max(lo, vec2(q));
				float ar = o.x * o.y;
				uint qi = pc.poff + uint(q.y * pc.psize.x + q.x);
				vec4 qc = unpack4(col[qi]);
				float w = ar * (qc.a + 1e-3);
				c.rgb += qc.rgb * w;
				c.a += qc.a * ar;
				n += unpack4(nrm[qi]) * w;
				tr += unpackHalf2x16(trl[qi]).x * w;
				area += ar;
				wsum += w;
			}
		}
		if (area <= 0.0) {
			n = vec4(0.0, 0.0, 1.0, 0.5);
			area = 1.0;
			wsum = 1.0;
		}
		col[pc.off + i] = pack4(vec4(c.rgb / wsum, c.a / area));
		nrm[pc.off + i] = pack4(n / wsum);
		trl[pc.off + i] = packHalf2x16(vec2(tr / wsum, 0.0));
	} else if (pc.mode == 4) {  // alpha histogram
		uint b = uint(clamp(unpack4(col[pc.off + i]).a, 0.0, 1.0) * 255.0 + 0.5);
		atomicAdd(hist[slot(pc.level, tile_of(p, pc.lsize)) * 256u + b], 1u);
	} else {  // 6: encode
		vec4 c = unpack4(col[pc.off + i]);
		vec4 n = unpack4(nrm[pc.off + i]);
		if (pc.keep_coverage > 0 && pc.level > 0) {
			c.a = min(c.a * scales[slot(pc.level, tile_of(p, pc.lsize))], 1.0);
		}
		float l = length(n.xyz);
		vec3 dir = l > 1e-3 ? n.xyz / l : vec3(0.0, 0.0, 1.0);
		out_albedo[pc.off + i] = packUnorm4x8(vec4(to_srgb(c.rgb), c.a));
		out_normal[pc.off + i] = packUnorm4x8(vec4(oct_enc(dir), n.w, unpackHalf2x16(trl[pc.off + i]).x));
	}
}
"""


## color, normal, data: Capture.capture's linear RGBAH atlases (premultiplied by coverage), frames x frames tiles of
## `tile` pixels. Returns {albedo: Image, normal: Image} (RGBA8 with mipmaps) or {error}.
static func run(color: Image, normal: Image, data: Image, frames: int, tile: Vector2i, threshold: float, keep_coverage: bool) -> Dictionary:
	var rd := RenderingServer.create_local_rendering_device()
	if rd == null:
		return {"error": "no RenderingDevice (bake with Forward+ or Mobile)"}
	var src := RDShaderSource.new()
	src.source_compute = CODE.strip_edges()
	var spirv := rd.shader_compile_spirv_from_source(src)
	if not spirv.compile_error_compute.is_empty():
		rd.free()
		return {"error": "postprocess shader: " + spirv.compile_error_compute}
	var shader := rd.shader_create_from_spirv(spirv)
	var pipeline := rd.compute_pipeline_create(shader)
	var size := color.get_size()
	# the levels Image expects: sizes halve (floored) to 1 x 1
	var levels := []  # [size, first texel]
	var total := 0
	var ls := size
	while true:
		levels.append([ls, total])
		total += ls.x * ls.y
		if ls == Vector2i.ONE:
			break
		ls = Vector2i(maxi(ls.x >> 1, 1), maxi(ls.y >> 1, 1))
	var n0 := size.x * size.y
	var slots := levels.size() * frames * frames
	var hist0 := PackedByteArray()
	hist0.resize(slots * 256 * 4)
	var bufs: Array[RID] = [
		rd.storage_buffer_create(n0 * 8, color.get_data()),
		rd.storage_buffer_create(n0 * 8, normal.get_data()),
		rd.storage_buffer_create(n0 * 8, data.get_data()),
		rd.storage_buffer_create(total * 8), rd.storage_buffer_create(total * 8), rd.storage_buffer_create(total * 4),
		rd.storage_buffer_create(n0 * 4), rd.storage_buffer_create(n0 * 4),
		rd.storage_buffer_create(hist0.size(), hist0), rd.storage_buffer_create(slots * 4),
		rd.storage_buffer_create(total * 4), rd.storage_buffer_create(total * 4)]
	var uniforms: Array[RDUniform] = []
	for b in bufs.size():
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		u.binding = b
		u.add_id(bufs[b])
		uniforms.append(u)
	var uset := rd.uniform_set_create(uniforms, shader, 0)
	var steps := []  # [mode, level, jump]
	steps.append([0, 0, 0])
	var j := 1
	while j * 2 < maxi(tile.x, tile.y):
		j *= 2
	var from_a := true
	while j >= 1:
		steps.append([1, 0, j if from_a else -j])
		from_a = not from_a
		j >>= 1
	steps.append([2, 0, 1 if from_a else -1])
	for l in range(1, levels.size()):
		steps.append([3, l, 0])
	if keep_coverage:
		for l in levels.size():
			steps.append([4, l, 0])
		for l in range(1, levels.size()):
			steps.append([5, l, 0])
	for l in levels.size():
		steps.append([6, l, 0])
	for st in steps:
		var lv: Array = levels[st[1]]
		var pv: Array = levels[maxi(st[1] - 1, 0)]
		var push := PackedInt32Array([size.x, size.y, tile.x, tile.y, lv[0].x, lv[0].y, pv[0].x, pv[0].y,
			lv[1], pv[1], st[0], frames, st[1], st[2], 0, 1 if keep_coverage else 0]).to_byte_array()
		push.encode_float(56, threshold)
		var groups: Vector2i = Vector2i(frames, frames) if st[0] == 5 else lv[0]
		var cl := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(cl, pipeline)
		rd.compute_list_bind_uniform_set(cl, uset, 0)
		rd.compute_list_set_push_constant(cl, push, push.size())
		rd.compute_list_dispatch(cl, ceili(groups.x / 8.0), ceili(groups.y / 8.0), 1)
		rd.compute_list_end()
	rd.submit()
	rd.sync()
	var out := {
		"albedo": Image.create_from_data(size.x, size.y, true, Image.FORMAT_RGBA8, rd.buffer_get_data(bufs[10])),
		"normal": Image.create_from_data(size.x, size.y, true, Image.FORMAT_RGBA8, rd.buffer_get_data(bufs[11]))}
	rd.free_rid(uset)
	for b in bufs:
		rd.free_rid(b)
	rd.free_rid(pipeline)
	rd.free_rid(shader)
	rd.free()
	return out
