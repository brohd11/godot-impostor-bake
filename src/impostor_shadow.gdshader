// Octahedral impostor, shadow-caster surface: draws only in shadow (orthographic) passes and writes
// the baked per-texel depth, so the shadow map holds the crown's volume. Body in impostor.gdshaderinc.
shader_type spatial;
render_mode cull_disabled, unshaded;

#define SHADOW_CASTER
#include "impostor.gdshaderinc"
