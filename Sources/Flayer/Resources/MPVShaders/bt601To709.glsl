// Flayer original, GPL-3.0-or-later. Implements the ITU-R BT.601 → BT.709 matrix correction.
// Effect id: bt601To709
// Decodes R'G'B' to Y'CbCr with the BT.601 luma coefficients (Kr 0.299, Kb 0.114) and re-encodes to R'G'B' with the
// BT.709 coefficients (Kr 0.2126, Kb 0.0722). Full-range arithmetic on normalised values; alpha is preserved.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer bt601To709

vec4 hook() {
    vec4 c = HOOKED_tex(HOOKED_pos);

    // Luma coefficients (Kr, Kg, Kb) of both standards; Kg = 1 - Kr - Kb.
    const vec3 k601 = vec3(0.299, 0.587, 0.114);
    const vec3 k709 = vec3(0.2126, 0.7152, 0.0722);

    // R'G'B' -> Y', Pb, Pr (BT.601).
    float y = dot(c.rgb, k601);
    float pb = (c.b - y) / (2.0 * (1.0 - k601.z));
    float pr = (c.r - y) / (2.0 * (1.0 - k601.x));

    // Y', Pb, Pr -> R'G'B' (BT.709).
    float r = y + 2.0 * (1.0 - k709.x) * pr;
    float b = y + 2.0 * (1.0 - k709.z) * pb;
    float g = (y - k709.x * r - k709.z * b) / k709.y;
    return vec4(r, g, b, c.a);
}
