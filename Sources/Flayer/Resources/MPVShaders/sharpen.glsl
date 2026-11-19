// Flayer - port of the MPC-HC shader "sharpen.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/sharpen.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpen
// Modified by Flayer, 2026-11-11: strength control and overshoot limiter (STRENGTH, LIMIT_MARGIN, LIMIT_SOFT); the defaults reproduce the MPC-HC result.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer sharpen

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
float effectWidth = 1.600000000;
    float val0 = 2.000000000;
    float val1 = -0.125000000;
    float dx = HOOKED_pt.x * effectWidth;
    float dy = HOOKED_pt.y * effectWidth;
    vec2 uv = HOOKED_pos;

    vec4 c1 = HOOKED_tex( uv + vec2(-dx, -dy)) * val1;
    vec4 c2 = HOOKED_tex( uv + vec2(0.0, -dy)) * val1;
    vec4 c3 = HOOKED_tex( uv + vec2(-dx, 0.0)) * val1;
    vec4 c4 = HOOKED_tex( uv + vec2(dx, 0.0)) * val1;
    vec4 c5 = HOOKED_tex( uv + vec2(0.0, dy)) * val1;
    vec4 c6 = HOOKED_tex( uv + vec2(dx, dy)) * val1;
    vec4 c7 = HOOKED_tex( uv + vec2(-dx, dy)) * val1;
    vec4 c8 = HOOKED_tex( uv + vec2(dx, -dy)) * val1;
    vec4 c9 = HOOKED_tex( uv) * val0;
    vec4 res = c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8 + c9;
    if (STRENGTH != 1.0) {
        res = HOOKED_tex(uv) + STRENGTH * (res - HOOKED_tex(uv));
    }
    if (LIMIT_MARGIN >= 0.0) {
        vec4 n0 = HOOKED_tex(uv + vec2(-HOOKED_pt.x, -HOOKED_pt.y));
        vec4 n1 = HOOKED_tex(uv + vec2(0.0, -HOOKED_pt.y));
        vec4 n2 = HOOKED_tex(uv + vec2(HOOKED_pt.x, -HOOKED_pt.y));
        vec4 n3 = HOOKED_tex(uv + vec2(-HOOKED_pt.x, 0.0));
        vec4 n4 = HOOKED_tex(uv);
        vec4 n5 = HOOKED_tex(uv + vec2(HOOKED_pt.x, 0.0));
        vec4 n6 = HOOKED_tex(uv + vec2(-HOOKED_pt.x, HOOKED_pt.y));
        vec4 n7 = HOOKED_tex(uv + vec2(0.0, HOOKED_pt.y));
        vec4 n8 = HOOKED_tex(uv + vec2(HOOKED_pt.x, HOOKED_pt.y));
        vec3 lo = min(min(min(min(min(min(min(min(n0.rgb, n1.rgb), n2.rgb), n3.rgb), n4.rgb), n5.rgb), n6.rgb), n7.rgb), n8.rgb);
        vec3 hi = max(max(max(max(max(max(max(max(n0.rgb, n1.rgb), n2.rgb), n3.rgb), n4.rgb), n5.rgb), n6.rgb), n7.rgb), n8.rgb);
        res.rgb = flayerLimit(res.rgb, lo, hi);
    }
    return res;

}
