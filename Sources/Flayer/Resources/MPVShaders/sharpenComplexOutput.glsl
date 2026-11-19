// Flayer - port of the MPC-HC shader "SharpenComplex.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/SharpenComplex.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplexOutput
// Modified by Flayer, 2026-11-11: strength control and overshoot limiter (STRENGTH, LIMIT_MARGIN, LIMIT_SOFT); the defaults reproduce the MPC-HC result; runs on the OUTPUT hook, after scaling.
//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Flayer sharpenComplexOutput
// Flayer - port of the MPC-HC shader "SharpenComplex.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/SharpenComplex.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplexOutput

// STRENGTH scales the sharpening amount: result = original + STRENGTH * (sharpened - original).
//   0 = no change, 1 = the unmodified MPC-HC behaviour (bit-identical), above 1 = stronger.
#define STRENGTH 1.0
// LIMIT_MARGIN: below 0 the limiter is off (the unmodified behaviour). From 0 up, the result is limited to the
// minimum and maximum of the local 3x3 source neighbourhood, expanded by this margin (signal units, 0..1).
#define LIMIT_MARGIN -1.0
// LIMIT_SOFT: 1 = smooth roll-off (small excursions pass almost unchanged, the excursion never exceeds the margin);
// 0 = hard clamp to the expanded range.
#define LIMIT_SOFT 1

vec3 flayerLimit(vec3 v, vec3 lo, vec3 hi) {
    float m = max(LIMIT_MARGIN, 0.0);
#if LIMIT_SOFT
    float k = max(m, 1e-4);
    vec3 over = max(v - hi, 0.0);
    vec3 under = max(lo - v, 0.0);
    return v - over + k * (1.0 - exp(-over / k)) + under - k * (1.0 - exp(-under / k));
#else
    return clamp(v, lo - m, hi + m);
#endif
}

vec4 hook() {
float threshold = 0.300000000;
    float sval0 = 2.000000000;
    float sval1 = 0.125000000;
    float dx = HOOKED_pt.x;
    float dy = HOOKED_pt.y;
    vec2 uv = HOOKED_pos;

    vec4 ori = HOOKED_tex( uv);
    vec4 c1 = HOOKED_tex( uv + vec2(-dx, -dy));
    vec4 c2 = HOOKED_tex( uv + vec2(0.0, -dy));
    vec4 c3 = HOOKED_tex( uv + vec2(dx, -dy));
    vec4 c4 = HOOKED_tex( uv + vec2(-dx, 0.0));
    vec4 c5 = HOOKED_tex( uv + vec2(dx, 0.0));
    vec4 c6 = HOOKED_tex( uv + vec2(-dx, dy));
    vec4 c7 = HOOKED_tex( uv + vec2(0.0, dy));
    vec4 c8 = HOOKED_tex( uv + vec2(dx, dy));

    vec4 flou = (c1 + c3 + c6 + c8 + 2.0 * (c2 + c4 + c5 + c7) + 4.0 * ori) * 0.0625;
    vec4 cori = 2.0 * ori - flou;

    float d1 = ((c3 + 2.0 * c5 + c8) - (c1 + 2.0 * c4 + c6)).x;
    float d2 = ((c6 + 2.0 * c7 + c8) - (c1 + 2.0 * c2 + c3)).x;
    float value = sqrt(d1 * d1 + d2 * d2);
    vec4 sharpened = cori;
    if (value > threshold) {
        sharpened = ori * sval0 - (c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8) * sval1;
    }
    vec4 res = sharpened;
    if (STRENGTH != 1.0) {
        res = ori + STRENGTH * (res - ori);
    }
    if (LIMIT_MARGIN >= 0.0) {
        vec3 lo = min(min(min(min(min(min(min(min(c1.rgb, c2.rgb), c3.rgb), c4.rgb), c5.rgb), c6.rgb), c7.rgb), c8.rgb), ori.rgb);
        vec3 hi = max(max(max(max(max(max(max(max(c1.rgb, c2.rgb), c3.rgb), c4.rgb), c5.rgb), c6.rgb), c7.rgb), c8.rgb), ori.rgb);
        res.rgb = flayerLimit(res.rgb, lo, hi);
    }
    return res;

}
