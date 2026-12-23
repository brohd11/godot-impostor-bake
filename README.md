# impostor_bake

Octahedral impostors for foliage and other far-away props. One baked quad per prefab replaces the
mesh beyond a switch distance, and it works on `MeshInstance3D` and `MultiMeshInstance3D`.
ChunkSys bakes and caches them automatically (`world.json` → `impostors`). Other tools can call the
library directly.

```gdscript
var r = await ImpostorBake.Baker.bake(parts, ImpostorBake.Options.from_dict({"frames": 12, "frame_px": 128}))
if r.ok():
	ResourceSaver.save(r.mesh, "res://tree_impostor.res")   # QuadMesh + ShaderMaterial, use as last LOD
```
`parts` = `[{mesh, xform, material_override?, surface_materials?}]` in the prefab's space (its LOD0).

## How it works
- **Capture** (`capture.gd`): `frames × frames` small SubViewports share one World3D. Each has an orthographic camera on a hemi-octahedral (or full-sphere) direction, so every view renders in the same frame.
  - Pass 1 uses the real materials under white ambient with a linear tonemap (colour = albedo, cutouts kept).
  - Pass 2 writes the normal in each frame's view space, pass 3 translucency and depth toward the frame camera, with the source's alpha cutout. The viewports are linear half floats and hold the raw values, premultiplied by coverage: MSAA averages the true vectors and depths, and nothing is encoded until coverage is divided out. (Averaging sRGB or octahedral-encoded values tilts normals by several degrees and moves depth.)
  - `occlusion.gd` builds the self-shadow volume from triangle area, and `fit_density_scale` fits its density to the capture's own depth.
  - **Tiles fit the object** (`fit_extent`): a vertical cylinder around it (`extent`: horizontal radius, half height, tile half size), not the bounding sphere. Tiles are `tile_px` (not square) with the pixel count of `frame_px²`, so trees get finer texels and a tighter quad. `Octa.frame_half` / `imp_frame_half` give a view's half size: anything reading the atlas must use them. `extent` = 0 (older bakes): the sphere.
- **Postprocess** (`postprocess.gd`, GPU, local RenderingDevice): un-premultiplies, fills each tile's empty texels from its nearest covered one, then builds mips per tile: linear colour weighted by alpha, normals averaged as vectors, coverage preserved per view (so distant impostors don't turn into solid blobs). Normal atlas: RG octahedral normal, B depth, A translucency.
- **Brightness match** (`calibrate.gd`, `auto_match`): renders mesh and impostor at the switch distance under 9 suns and sky only, and solves `alpha_gain` / `alpha_gain_far` (coverage at the switch, and the same crown area at 8x the distance), then `transmit_scale`, `back_face_mix`, `occlusion_light_affect`, `occlusion_strength` and `albedo_tint` (clamped to 0.8-1.25, with a warning past that). Stored in the mesh meta `impostor_match`. Options given explicitly always win.
- **Shader** (`impostor.gdshaderinc`, included by `impostor.gdshader` and `impostor_shadow.gdshader`): rebuilds a camera-facing quad in object space and blends the three nearest views. Each view is sampled by projecting onto its capture plane.
  - The visible quad sits at the front of the sphere, scaled back to its true projected size.
  - **Per-pixel shadows.** Baked depth gives each texel its real 3D point.
    - Receiving: the main surface writes the point to `LIGHT_VERTEX`, so self, neighbour and terrain shadows land per pixel.
    - Casting (`cast_shadows` option): a second mesh surface, `impostor_shadow.gdshader`, draws only in shadow (orthographic) passes. It faces the light and writes the point to `DEPTH`, so the shadow map holds the crown's volume.
    - Each surface collapses in the other kind of pass. The caster is a separate shader because writing `DEPTH` disables early depth rejection: in the main pass that cost 3–4 ms in the 5× forest.
    - The `begin_distance` collapse uses `MAIN_CAM_INV_VIEW_MATRIX`, so impostors closer than the switch cast nothing and there are no double shadows.
  - **Sway hook**: a shader override that defines `IMPOSTOR_SWAY(point, model)` before including `impostor.gdshaderinc` leans the impostor with the project's wind. The quad has one row, so a curved bend draws as a slant.
  - `begin_distance` gives each instance an exact switch distance inside a MultiMesh.
  - **Cross-fade** (`fade_width`, metres before `begin_distance`; 0 = hard switch): the impostor dithers in while the mesh dithers out with the exact complement of the same screen-space pattern, so every pixel is one or the other: no holes, no double coverage, no blending. The mesh side is `impostor_fade.gdshaderinc`: `IMPOSTOR_FADE_VERTEX(VERTEX)` last in `vertex()`, `IMPOSTOR_FADE_FRAGMENT(FRAGCOORD.xy)` in `fragment()`, with the `impostor_fade` instance uniform set to (switch distance, width) on the mesh LOD nodes (ChunkSys does this when `impostors.fade_width` is set). Both sides measure each tree from its instance origin to the main camera, so mesh trees also end exactly at the switch, even inside a MultiMesh measured to its group centre.
  - Lighting stays live (sun, sky, SDFGI, time of day); only lighting-independent terms are baked. `light()` reproduces Godot's own per-light terms for the source material, so the impostor answers the sun like the mesh at every angle:
    - Burley diffuse (`diffuse_burley`)
    - `BACKLIGHT` the way Godot adds it, `backlight_color × (1/π − diffuse)`, scaled per texel by the baked translucency (leaves 1, bark 0)
    - GGX sun specular with Godot's F0/f90, widened by `specular_spread` / `specular_gain`, because one smooth texel normal stands in for many noisy card normals
    - With `match_material` (default), `backlight_color`, `roughness` and `specular` come from the source's foliage material.
  - **Self-shadow without shadow maps** (`occlusion`): a density + openness volume (RG8 3D, 32³ default) over the bake sphere. `light()` marches it toward each directional light from the texel's 3D point (`self_shadow_steps`, `occlusion_light_affect`). Ambient takes AO from the openness (`occlusion_strength`). It matches the mesh's real shadow-map self-shadowing better than the impostor's own caster does, and costs far less, so `cast_shadows` is optional.
- **Capture hook** (`capture_hook.gdshaderinc`, optional): a source shader that includes it and ends `fragment()` with `IMPOSTOR_CAPTURE(backlight_rgb)` is captured through its own code: exact cutout, bent normals, back-face handling, per-texel translucency. Spatial shader materials without the hook are **hooked automatically** (`Capture.auto_hook_shader`): a capture-only copy of the shader with the include added, `IMPOSTOR_CAPTURE_AUTO` at the end of `fragment()` (its own `BACKLIGHT`, `NORMAL_MAP` applied), and `TIME` = 0. Back light is stored relative to the albedo, so per-texel `BACKLIGHT` expressions (generated UE materials) come through. Shaders it can't edit (no `fragment()`, an early `return`, relative includes, compile failure) and BaseMaterial3D fall back to an override shader that mirrors their cutout.
- **Surface pass**: a 4th capture pass takes the coverage-weighted mean AO, roughness and specular of hooked materials. AO becomes the impostor's `texture_ao` (the atlas albedo has none); roughness and specular stand in for unmatched material uniforms.
- **Two-sided foliage** (`back_face_mix`, runtime): dense crossed cards put front and back faces in every texel, and an averaged normal loses the light reaching the far faces (back-lit impostors go dark, front-lit bright). This lights that share of the diffuse with the normal reversed. Fit it per species with the lit harness sweep.
- Normals are stored octahedral (full sphere): card foliage that keeps the crown normal on both faces has visible normals pointing away from the camera, and rebuilding z as positive biased every impostor toward front light.
  - Runs in Forward+, Mobile and Compatibility (web).
- **Storage**: Basis Universal `PortableCompressedTexture2D`, transcoded at load, so VRAM stays compressed on every platform.

## Requirements and caveats
- `Baker.bake` is a coroutine and needs a renderer (editor or windowed run). Bake with Forward+ or Mobile; Compatibility capture colours are off (a warning is added).
- **Turn off `shadow_contact_shadows_allow` on the sun** when the project enables contact shadows (Godot's default allows them per light). With the sun behind a tree their screen-space ray runs behind the impostor's flat quad and hits it: about 80% of the back light goes, and no shader setting brings it back.
- With `cast_shadows` on, the impostor also receives its own shadow-map shadow; lower `occlusion_light_affect` (about 0.5) then.
- Measure with `test_impostor_lit.gd` and `"harness_sweep": true`: a 12-angle sun sweep, measured by compositing over black and white, so anti-aliased edges don't mix in the sky (that bias made earlier impostors look about 25% too dark). Run it at 1080p: coverage reads lower at 720p. At a 50 m switch, four oaks, a pine, a post oak and a VOL3 oak are within 0.79-1.08 of the mesh at every angle, coverage 0.98-1.00.
- Alpha-tested source meshes thin out at a distance (far mips average the alpha below the cutout), so at the switch distance the mesh can show far less foliage than its impostor. Fix that on the mesh side (alpha mip scaling / coverage-preserving mips).
- Use an odd `frames` (default 13): only then is a view captured straight down. With 12, top views blend three views 6° off
  vertical, which smears trunk and branches into a bright streak (crowns read as donuts from above).
- Bake from the LOD the impostor replaces (ChunkSys `source_lod: "switch"`): reduced LODs are often much sparser than LOD0, and an LOD0 impostor reads denser at the swap.

## Test
`godot --path . --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor_encoding.gd`
checks normals and depth in the atlases against the truth (sphere, random cards); exits 1 past its limits.

`godot --path . --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor.gd -- <prefab.tscn> [out_dir] [options json]`
writes the atlases, `impostor.res` and `sheet.png` (source on the left, impostor on the right, same camera, 8 views).

`godot --path . --resolution 1920x1080 --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor_lit.gd -- [out_dir] [options json] [prefab.tscn ...]`
lit A/B under a stream_test-like sky. It shows the prefab (with its LOD switching) and its impostor at 90 m under high sun, back light and sky only, and prints the mean-luminance and coverage ratios plus `lit_sheet.png`.

## License
MIT. The octahedral mapping and 3-frame blending are adapted from
[godot-imposter](https://github.com/zhangjt93/godot-imposter) (MIT, Zhang Juntao), which credits
[Godot-Octahedral-Impostors](https://github.com/wojtekpil/Godot-Octahedral-Impostors) (wojtekpil).
