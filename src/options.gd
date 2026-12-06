extends RefCounted
#! namespace ImpostorBake class Options
## Settings for [code]Baker.bake[/code].

## Views per axis (frames x frames tiles in the atlas).
var frames := 12
## Pixels per tile; the atlas is frames * frame_px square.
var frame_px := 128
## Hemi-octahedral (upper half only: trees, props on the ground) or full sphere.
var hemi := true
## Alpha threshold for the cutout in the runtime shader.
var alpha_scissor := 0.5
## Texels the colour is grown past cutout edges (stops mip / filter bleed of the background).
var dilate_px := 8
## "basis" (portable GPU-compressed), "lossy" (WebP) or "none".
var texture_compression := "basis"
var lossy_quality := 0.85
## Instances closer than this collapse in the shader (0 = off): exact per-tree switch distance
## even when a MultiMesh's visibility range is measured to its group centre.
var begin_distance := 0.0
## Rescale mip alpha so each level keeps the full-resolution cutout coverage (otherwise distant
## impostors turn into solid blobs as averaged alpha crosses the threshold).
var preserve_coverage := true
## Self-occlusion (occlusion.gd): baked into the normal atlas alpha, applied as AO.
var occlusion := true
## Occlusion grid resolution over the bake sphere, sky directions, and how strongly leaf area blocks.
var occlusion_res := 48
var occlusion_dirs := 32
var occlusion_extinction := 1.0
## 0..1: how much of the occlusion reaches ambient light (AO).
var occlusion_strength := 0.2
## 0..1: how much it also darkens direct light (AO_LIGHT_AFFECT): the crown shadowing itself.
var occlusion_light_affect := 0.8
## Light let through from behind (BACKLIGHT = albedo * backlight * openness): leaves and needles
## lit from behind. 0 = off.
var backlight := 0.5
## Add the shadow-caster surface (per-pixel depth in shadow passes). The instance still needs
## cast_shadow on; without this surface an impostor casts nothing.
var cast_shadows := false
## Material response of the impostor surface.
var roughness := 0.9
var specular := 0.2
## Multiplies the atlas colour in the runtime shader (brightness / hue correction, no recapture).
var albedo_tint := Color.WHITE

## 3D render scale of the capture (1 or 2, on top of 4x MSAA): sub-texel detail (leaf cards far
## smaller than a texel) survives as partial alpha instead of vanishing under the cutout.
var capture_supersample := 1
## Texture mipmap bias of the capture viewports (negative = sharper source textures; -2..0). Card
## foliage textures sampled at a far mip average their alpha below the cutout.
var capture_mip_bias := 0.0
## Cutout (leaf / twig card) normals bent toward "out of the crown" in the capture (0..1). Crossed
## cards have noisy normals that light as speckle; a rounder crown normal lights like the near mesh
## when the card shader bends its normals too (e.g. foliage_wind_cards normal_spherify).
var normal_spherify := 0.0
## Source Material -> Material drawn instead in the capture passes (e.g. a leaf variant with a lower
## alpha scissor). The normal pass takes its cutout from the replacement.
var capture_materials := {}
## Runtime shader overrides (null = the package's impostor.gdshader / impostor_shadow.gdshader).
## Overrides #include "res://addons/_lib/impostor_bake/src/impostor.gdshaderinc" like the stock ones
## (the shadow one with #define SHADOW_CASTER first).
var shader: Shader = null
var shadow_shader: Shader = null
## Extra uniforms set on the impostor materials (for override shaders): name -> value.
var shader_params := {}


func atlas_size() -> int:
	return frames * frame_px


## Keys that only change the runtime material (re-applied by Baker.apply_material, no recapture).
const MATERIAL_KEYS: Array[String] = ["alpha_scissor", "roughness", "specular", "begin_distance", "occlusion_strength",
	"occlusion_light_affect", "backlight", "albedo_tint", "shader", "shadow_shader", "shader_params"]


static func from_dict(d: Dictionary) -> RefCounted:
	var o = new()
	for k in d:
		if k in o:
			var v = d[k]
			if o.get(k) is Color and v is Array:
				v = Color(v[0], v[1], v[2], v[3] if v.size() > 3 else 1.0)  # JSON colour
			elif o.get(k) is int and (v is float or v is int):
				v = int(v)
			o.set(k, v)
	return o


func to_dict() -> Dictionary:
	return {"frames": frames, "frame_px": frame_px, "hemi": hemi, "alpha_scissor": alpha_scissor,
		"dilate_px": dilate_px, "texture_compression": texture_compression, "roughness": roughness,
		"specular": specular, "begin_distance": begin_distance, "preserve_coverage": preserve_coverage,
		"occlusion": occlusion, "occlusion_res": occlusion_res, "occlusion_dirs": occlusion_dirs,
		"occlusion_extinction": occlusion_extinction, "occlusion_strength": occlusion_strength,
		"occlusion_light_affect": occlusion_light_affect, "backlight": backlight, "cast_shadows": cast_shadows,
		"albedo_tint": albedo_tint, "capture_supersample": capture_supersample, "capture_mip_bias": capture_mip_bias,
		"normal_spherify": normal_spherify, "capture_materials": capture_materials, "shader": shader, "shadow_shader": shadow_shader,
		"shader_params": shader_params}
