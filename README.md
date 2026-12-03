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
  - Pass 2 writes the normal in each frame's view space (RG) and the depth toward the frame camera (B), with the source's alpha cutout for `BaseMaterial3D`.
  - Pass 3 writes self-occlusion: `occlusion.gd` turns triangle area into a porous density grid over the bake sphere, takes mean transmittance toward the sky (native `GeomNative.occlusion_field`, coarse GDScript fallback), and samples it at each visible point. It's stored in the normal atlas alpha, so the normal atlas is RG normal, B depth, A occlusion in one Basis texture.
  - The bounding sphere is fitted to the vertices.
- **Dilate** (GPU): captures are MSAA-resolved over a transparent background, so partly covered texels hold colour × coverage. Thin geometry (twigs, needles) is mostly such texels, so they're un-premultiplied first; without that, bare trees bake almost black. Colour then grows past cutout edges. **Coverage-preserving mipmaps** stop distant impostors turning into solid blobs.
- **Shader** (`impostor.gdshaderinc`, included by `impostor.gdshader` and `impostor_shadow.gdshader`): rebuilds a camera-facing quad in object space and blends the three nearest views. Each view is sampled by projecting onto its capture plane.
  - The visible quad sits at the front of the sphere, scaled back to its true projected size.
  - **Per-pixel shadows.** Baked depth gives each texel its real 3D point.
    - Receiving: the main surface writes the point to `LIGHT_VERTEX`, so self, neighbour and terrain shadows land per pixel.
    - Casting (`cast_shadows` option): a second mesh surface, `impostor_shadow.gdshader`, draws only in shadow (orthographic) passes. It faces the light and writes the point to `DEPTH`, so the shadow map holds the crown's volume.
    - Each surface collapses in the other kind of pass. The caster is a separate shader because writing `DEPTH` disables early depth rejection: in the main pass that cost 3–4 ms in the 5× forest.
    - The `begin_distance` collapse uses `MAIN_CAM_INV_VIEW_MATRIX`, so impostors closer than the switch cast nothing and there are no double shadows.
  - `begin_distance` gives each instance an exact switch distance inside a MultiMesh.
  - Lighting stays live (sun, sky, SDFGI, time of day); only lighting-independent terms are baked. Ambient gets `AO = mix(1, occlusion, occlusion_strength)`. A small `light()` applies Lambert × `mix(1, occlusion, occlusion_light_affect)` (the crown shadowing itself) plus `backlight` transmission through the open outer leaves. No specular.
  - Runs in Forward+, Mobile and Compatibility (web).
- **Storage**: Basis Universal `PortableCompressedTexture2D`, transcoded at load, so VRAM stays compressed on every platform.

## Requirements and caveats
- `Baker.bake` is a coroutine and needs a renderer (editor or windowed run). Bake with Forward+ or Mobile; Compatibility capture colours are off (a warning is added).
- No depth parallax yet: parts far off the billboard plane shift slightly between blended views at low angles.
- Real shadows can't resolve needle-scale self-shading at distance, so the baked occlusion stays on with shadows (lowering `occlusion_light_affect` made pines 1.26× too bright). Real shadows mostly fix the back-lit case.
- In an orthographic editor view the main surface collapses and the unshaded caster surface shows.
- Self-shadow from occlusion is not directional: sun angle doesn't move shadows inside the crown. Defaults (0.2 / 0.8 / 0.5) were fitted with `test_impostor_lit.gd`: mean brightness within about ±15% of the mesh in high sun, back light and sky-only.
- Bake from the LOD the impostor replaces (ChunkSys `source_lod: "switch"`): reduced LODs are often much sparser than LOD0, and an LOD0 impostor reads denser at the swap.

## Test
`godot --path . --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor.gd -- <prefab.tscn> [out_dir] [options json]`
writes the atlases, `impostor.res` and `sheet.png` (source on the left, impostor on the right, same camera, 8 views).

`godot --path . --resolution 1280x720 --script res://addons/_lib/impostor_bake/_export_ignore/test/test_impostor_lit.gd -- [out_dir] [options json] [prefab.tscn ...]`
lit A/B under a stream_test-like sky. It shows the prefab (with its LOD switching) and its impostor at 90 m under high sun, back light and sky only, and prints the mean-luminance and coverage ratios plus `lit_sheet.png`.

## License
MIT. The octahedral mapping and 3-frame blending are adapted from
[godot-imposter](https://github.com/zhangjt93/godot-imposter) (MIT, Zhang Juntao), which credits
[Godot-Octahedral-Impostors](https://github.com/wojtekpil/Godot-Octahedral-Impostors) (wojtekpil).
