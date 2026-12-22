extends RefCounted
#! namespace ImpostorBake class Options
## Settings for [code]Baker.bake[/code].

## Views per axis (frames x frames tiles in the atlas). Odd counts put a captured view exactly at the zenith
## (hemi) / poles; with an even count, looking straight down blends three views about 6 degrees off vertical, which
## smears the trunk and branches into a bright streak across the crown.
var frames := 13
## Pixels per tile; the atlas is frames * frame_px square.
var frame_px := 128
## Metres per atlas texel (0 = use frame_px): frame_px follows the object's size (bake sphere diameter / texel_size,
## multiple of 4, 32..512), so small props get small atlases and big trees large ones.
var texel_size := 0.0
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
## Dithered cross-fade with the mesh LOD over this many metres before begin_distance (0 = hard switch). The mesh
## side needs impostor_fade.gdshaderinc and its impostor_fade instance uniform set to (begin_distance, fade_width).
var fade_width := 0.0
## Rescale mip alpha so each level keeps the full-resolution cutout coverage (otherwise distant
## impostors turn into solid blobs as averaged alpha crosses the threshold).
var preserve_coverage := true
## Self-shadowing volume (occlusion.gd density_volume): leaf density + openness over the bake sphere
## (RG8 3D texture, res^3 * 2 bytes). The shader marches it toward each light for the crown's self-shadow
## (occlusion_light_affect) and takes AO from the openness (occlusion_strength), without shadow maps.
var occlusion := true
## Volume resolution over the bake sphere, sky directions, and how strongly leaf area blocks.
var occlusion_res := 32
var occlusion_dirs := 32
## Leaf area counts only where the card's alpha passes its cutout (Occlusion.opaque_faces), so 1.0 is the plain
## random-leaf extinction. 1.75: fitted once across english oak a-d, post oak, pine, vol3 oak and small tree
## (test_impostor_lit sweep at 60 m, Lambert-matched diffuse, impostor not casting as in ChunkSys worlds, against
## the meshes under shadow maps, which clump leaves into a denser shade than the leaf area alone): lit sides
## geometric mean 0.98x (1.35: 1.07x, 2.5: 0.87x). Not a per-species knob. Back-lit views stay about 0.65x at any
## value: the exponential march over-darkens deep paths (open as of 2026-12-22).
var occlusion_extinction := 1.75
## Fit the self-shadow density per object to its real visibility (Occlusion.fit_density_scale on the capture's
## frames, about 1 s): density_max = sigma_max * fitted scale * transmit_scale. occlusion_extinction then only sets
## the AO openness. Measured on english oaks a/d and a pine (camera-visible points, 35 deg sun): the fitted volume's
## light within 0.03 of the true visibility back-lit and 0.01-0.06 under it front-lit; the fixed extinction was up to
## 0.2 darker front-lit. Off: the extinction-based density.
var transmit_fit := true
## Global multiplier on the fitted density scale (1 = as fitted).
var transmit_scale := 1.0
## Voxels the self-shadow march starts toward the light (runtime, and the fit marches the same): the volume is
## blurred over about that much, so a leaf on the lit surface would shadow itself. 1.5: fitted visibility on the
## camera-visible points of english oaks a/d and a pine closest front-lit (0 left them 0.06-0.12 too dark).
var occlusion_offset := 1.5
## 0..1: how much of the openness reaches ambient light (AO).
var occlusion_strength := 0.2
## 0..1: how much the marched transmittance toward each light darkens it: the crown shadowing itself. With
## cast_shadows the impostor also receives its own shadow-map shadow: the darker of the two applies (not both), so
## the march still shadows the crown past the shadow distance.
var occlusion_light_affect := 1.0
## Depth taps per frame (runtime) that move each of the three blended views to where the view ray meets
## its baked surface. 0 = plain plane projection (the views ghost into a blur between frames).
var parallax_steps := 1
## March steps toward the light per pixel (runtime, 3D texture taps). 0 = no self-shadow.
var self_shadow_steps := 6
## Two-sided card foliage, runtime (0..1): share of each texel's diffuse lit with its normal reversed. Dense crossed
## cards mix front and back faces in every texel; the mesh averages their light, the atlas averages their normals
## (toward the camera), so back-lit impostors go dark and front-lit ones bright. Fit with test_impostor_lit sweeps.
var back_face_mix := 0.0
## Light let through from behind, as the source material's BACKLIGHT (sRGB colour, like the material
## property): Godot adds backlight_color * (1/PI - diffuse) per light, so foliage with a white backlight
## is lit from every side. Taken from the source material when match_material finds one.
var backlight_color := Color(0.5, 0.5, 0.5)
## Multiplies backlight_color (matched or not). 0 = off.
var backlight := 1.0
## Diffuse model of light(): Burley or Lambert. With match_material it is the source material's own (BaseMaterial3D
## diffuse_mode, or render_mode diffuse_burley in a shader: a ShaderMaterial without one lights with Lambert in
## Godot 4.8); this is the fallback. Burley on a crown is far off the Lambert meshes: about 1.8x front-lit and 0.7x
## back-lit (test_impostor_lit, shadows off).
var diffuse_burley := false
## Mip levels the runtime reads the normal atlas sharper than its footprint (negative = sharper). Mips average the
## texels' normals, which loses the spread of the leaves' normals: the crown lights too much from the front and too
## little from behind. -1 (test_impostor_lit, english oaks, 60 m, shadows off): front-lit excess over the mesh
## 1.14-1.22x -> 1.06-1.13x, back/front ratio 0.50-0.60 -> 0.55-0.65 (mesh 0.61-0.68); -2 adds nothing. Shimmer
## under rotation +0.1-0.2 points (1.5% -> 1.7% frame-to-frame at 60 m); no measurable GPU cost.
var normal_lod_bias := -1.0
## GGX sun specular in light() (roughness / specular below).
var direct_specular := true
## Added to the (matched) roughness, and multiplying the specular, for the sun specular: an impostor
## texel's single smooth normal stands for many noisy card normals, whose highlights spread wider and
## brighter (strong forward scatter against the sun). Measured on crossed-card oaks: +0.2, x1.65.
var specular_spread := 0.2
var specular_gain := 1.65
## Copy backlight_color, roughness and specular from the source material (the cutout / foliage
## material with the most triangles, else the largest): BaseMaterial3D properties or ShaderMaterial
## uniforms named backlight_color, roughness, specular (plus backlight_strength, scaling backlight_color, and
## backlight_from_albedo, back light = albedo * colour). Stored on the mesh, re-applied by apply_material.
var match_material := true
## Add the shadow-caster surface (per-pixel depth in shadow passes). The instance still needs
## cast_shadow on; without this surface an impostor casts nothing.
var cast_shadows := false
## Material response of the impostor surface.
var roughness := 0.9
var specular := 0.2
## Multiplies the atlas colour in the runtime shader, linear (brightness / hue correction, no recapture).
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


## frame_px for a bake sphere of this radius (texel_size, or frame_px when it is 0).
func frame_px_for(radius: float) -> int:
	if texel_size <= 0.0:
		return frame_px
	return clampi(int(round(radius * 2.0 / texel_size / 4.0)) * 4, 32, 512)


## Keys that only change the runtime material (re-applied by Baker.apply_material, no recapture).
const MATERIAL_KEYS: Array[String] = ["alpha_scissor", "roughness", "specular", "begin_distance", "fade_width", "occlusion_strength",
	"occlusion_light_affect", "self_shadow_steps", "parallax_steps", "specular_spread", "specular_gain", "backlight", "backlight_color", "diffuse_burley", "back_face_mix", "direct_specular", "match_material", "normal_lod_bias",
	"albedo_tint", "shader", "shadow_shader", "shader_params"]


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
	return {"frames": frames, "frame_px": frame_px, "texel_size": texel_size, "hemi": hemi, "alpha_scissor": alpha_scissor,
		"dilate_px": dilate_px, "texture_compression": texture_compression, "roughness": roughness,
		"specular": specular, "begin_distance": begin_distance, "fade_width": fade_width, "preserve_coverage": preserve_coverage,
		"occlusion": occlusion, "occlusion_res": occlusion_res, "occlusion_dirs": occlusion_dirs,
		"occlusion_extinction": occlusion_extinction, "transmit_fit": transmit_fit, "transmit_scale": transmit_scale,
		"occlusion_offset": occlusion_offset, "occlusion_strength": occlusion_strength,
		"occlusion_light_affect": occlusion_light_affect, "self_shadow_steps": self_shadow_steps, "parallax_steps": parallax_steps, "backlight": backlight, "backlight_color": backlight_color,
		"diffuse_burley": diffuse_burley, "normal_lod_bias": normal_lod_bias, "back_face_mix": back_face_mix, "direct_specular": direct_specular, "specular_spread": specular_spread,
		"specular_gain": specular_gain, "match_material": match_material,
		"cast_shadows": cast_shadows,
		"albedo_tint": albedo_tint, "capture_supersample": capture_supersample, "capture_mip_bias": capture_mip_bias,
		"normal_spherify": normal_spherify, "capture_materials": capture_materials, "shader": shader, "shadow_shader": shadow_shader,
		"shader_params": shader_params}
