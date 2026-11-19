// Flayer - port of the MPC-HC shader "EdgeSharpen.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/EdgeSharpen.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: edgeSharpenJimRo
// Modified by Flayer, 2026-11-11: strength control and overshoot limiter (STRENGTH, LIMIT_MARGIN, LIMIT_SOFT); the defaults reproduce the MPC-HC result.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer edgeSharpenJimRo
// Flayer - port of the MPC-HC shader "EdgeSharpen.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/EdgeSharpen.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: edgeSharpenJimRo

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
    float Edge_threshold = 0.200000000;
    float Sharpen_val0 = 2.000000000;
    float Sharpen_val1 = 0.125000000;
    float NbPixel = 1.000000000;
    float dx = HOOKED_pt.x * NbPixel;
    float dy = HOOKED_pt.y * NbPixel;
    vec2 tex = HOOKED_pos;

    // Prewitt edge detection, 9 taps
    //   [ 1, 2, 3 ]
    //   [ 4, 0, 5 ]
    //   [ 6, 7, 8 ]
    vec4 c0 = HOOKED_tex(tex);
    vec4 c1 = HOOKED_tex(tex + vec2(-dx, -dy));
    vec4 c2 = HOOKED_tex(tex + vec2(0.0, -dy));
    vec4 c3 = HOOKED_tex(tex + vec2(dx, -dy));
    vec4 c4 = HOOKED_tex(tex + vec2(-dx, 0.0));
    vec4 c5 = HOOKED_tex(tex + vec2(dx, 0.0));
    vec4 c6 = HOOKED_tex(tex + vec2(-dx, dy));
    vec4 c7 = HOOKED_tex(tex + vec2(0.0, dy));
    vec4 c8 = HOOKED_tex(tex + vec2(dx, dy));

    vec4 delta1 = (c6 + c4 + c1 - c3 - c5 - c8);
    vec4 delta2 = (c4 + c1 + c2 - c5 - c8 - c7);
    vec4 delta3 = (c1 + c2 + c3 - c8 - c7 - c6);
    vec4 delta4 = (c2 + c3 + c5 - c7 - c6 - c4);

    float value = length(abs(delta1) + abs(delta2) + abs(delta3) + abs(delta4)) / 6.0;

    // On an edge (value > Edge_threshold) apply the sharpen filter
    vec4 sharpened = c0;
    if (value > Edge_threshold) {
        sharpened = c0 * Sharpen_val0 - (c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8) * Sharpen_val1;
    }
    vec4 res = sharpened;
    if (STRENGTH != 1.0) {
        res = c0 + STRENGTH * (res - c0);
    }
    if (LIMIT_MARGIN >= 0.0) {
        vec3 lo = min(min(min(min(min(min(min(min(c1.rgb, c2.rgb), c3.rgb), c4.rgb), c5.rgb), c6.rgb), c7.rgb), c8.rgb), c0.rgb);
        vec3 hi = max(max(max(max(max(max(max(max(c1.rgb, c2.rgb), c3.rgb), c4.rgb), c5.rgb), c6.rgb), c7.rgb), c8.rgb), c0.rgb);
        res.rgb = flayerLimit(res.rgb, lo, hi);
    }
    return res;
}
