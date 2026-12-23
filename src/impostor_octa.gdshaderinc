// Octahedral helpers shared by the impostor shaders (impostor.gdshaderinc) and the ground-shadow ring
// (ChunkSys impostor_ground_shadow.gdshader). Any shader type. Frame grid coordinate c in 0..1 <-> view
// direction (unit, object space); hemi = upper hemisphere only.

vec3 imp_octa_decode(vec2 c, bool hemi) {
	vec3 p;
	if (hemi) {
		p = vec3(c.x - c.y, 0.0, -1.0 + c.x + c.y);
		p.y = 1.0 - abs(p.x) - abs(p.z);
	} else {
		vec2 q = (c - 0.5) * 2.0;
		p = vec3(q.x, 0.0, q.y);
		float ax = abs(p.x);
		float az = abs(p.z);
		p.y = 1.0 - ax - az;
		if (p.y < 0.0) {
			p.x = sign(p.x) * (1.0 - az);
			p.z = sign(p.z) * (1.0 - ax);
		}
	}
	return normalize(p);
}

vec2 imp_octa_encode(vec3 d, bool hemi) {
	if (hemi) {
		d.y = max(d.y, 0.0);
		vec3 o = d / max(abs(d.x) + abs(d.y) + abs(d.z), 1e-6);
		return (vec2(o.x + o.z, o.z - o.x) + 1.0) * 0.5;
	}
	vec3 octant = sign(d);
	vec3 o = d / max(dot(d, octant), 1e-6);
	if (o.y < 0.0) {
		vec3 a = abs(o);
		o.x = octant.x * (1.0 - a.z);
		o.z = octant.z * (1.0 - a.x);
	}
	return (o.xz + 1.0) * 0.5;
}

// Capture camera basis for view direction d: x right, y up, z = d (toward the camera).
mat3 imp_view_basis(vec3 d) {
	vec3 up = abs(d.y) > 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 x = normalize(cross(up, d));
	vec3 y = cross(d, x);
	return mat3(x, y, d);
}

// Half size (metres) of what view direction d shows of an object of extent (horizontal radius, half height, ...),
// a vertical cylinder around the pivot: the tight quad. extent.x <= 0: the bounding sphere.
vec2 imp_view_half(vec3 d, vec4 extent, float radius) {
	return extent.x > 0.0 ? vec2(extent.x, extent.y * sqrt(max(1.0 - d.y * d.y, 0.0)) + extent.x * abs(d.y)) : vec2(radius);
}

// Half size (metres) of the plane captured in the tile of view direction d (Octa.frame_half).
vec2 imp_frame_half(vec3 d, vec4 extent, float radius) {
	return extent.x > 0.0 ? extent.zw * max(1.0, imp_view_half(d, extent, radius).y / extent.w) : vec2(radius);
}
