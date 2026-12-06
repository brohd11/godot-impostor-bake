extends RefCounted
#! namespace ImpostorBake class Result
## Output of [code]Baker.bake[/code].

## QuadMesh with the impostor ShaderMaterial and a custom AABB covering the bake sphere; use it as
## the last LOD (MeshInstance3D or MultiMesh).
var mesh: Mesh
var material: ShaderMaterial
var albedo: Image
var normal: Image
## Directional transmittance volume (occlusion option), also bound to the material as `volume`.
var volume: Texture3D
## Bounding sphere of the source in object space.
var pivot := Vector3.ZERO
var radius := 0.0
## frames, frame_px, atlas, parts, time_ms {capture, dilate, compress}, error?, warning?
var stats := {}


func ok() -> bool:
	return mesh != null and not stats.has("error")
