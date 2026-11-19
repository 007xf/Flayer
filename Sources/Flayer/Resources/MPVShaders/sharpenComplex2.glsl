// Flayer - port of the MPC-HC shader "SharpenComplex2.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/SharpenComplex2.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplex2
// Modified by Flayer, 2026-11-11: strength control and overshoot limiter (STRENGTH, LIMIT_MARGIN, LIMIT_SOFT); the defaults reproduce the MPC-HC result.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer sharpenComplex2
// Flayer - port of the MPC-HC shader "SharpenComplex2.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/SharpenComplex2.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplex2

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
float mean = 0.600000000;
    float coefBlur = 2.000000000;
    float sharpenEdge = 0.200000000;
    float sval0 = 2.000000000;
    float texelW = HOOKED_pt.x;
    float texelH = HOOKED_pt.y;
    float dx = mean * texelW;
    float dy = mean * texelH;
    vec2 uv = HOOKED_pos;

    vec4 orig = HOOKED_tex( uv);
    vec4 c1 = HOOKED_tex( uv + vec2(-dx, -dy));
    vec4 c2 = HOOKED_tex( uv + vec2(0.0, -dy));
    vec4 c3 = HOOKED_tex( uv + vec2(dx, -dy));
    vec4 c4 = HOOKED_tex( uv + vec2(-dx, 0.0));
    vec4 c5 = HOOKED_tex( uv + vec2(dx, 0.0));
    vec4 c6 = HOOKED_tex( uv + vec2(-dx, dy));
    vec4 c7 = HOOKED_tex( uv + vec2(0.0, dy));
    vec4 c8 = HOOKED_tex( uv + vec2(dx, dy));

    vec4 flou = (c1 + c3 + c6 + c8 + 2.0 * (c2 + c4 + c5 + c7) + 4.0 * orig) * 0.0625;
    vec4 corrected = (1.0 + coefBlur) * orig - coefBlur * flou;

    c1 = HOOKED_tex( uv + vec2(-texelW, -texelH));
    c2 = HOOKED_tex( uv + vec2(0.0, -texelH));
    c3 = HOOKED_tex( uv + vec2(texelW, -texelH));
    c4 = HOOKED_tex( uv + vec2(-texelW, 0.0));
    c5 = HOOKED_tex( uv + vec2(texelW, 0.0));
    c6 = HOOKED_tex( uv + vec2(-texelW, texelH));
    c7 = HOOKED_tex( uv + vec2(0.0, texelH));
    c8 = HOOKED_tex( uv + vec2(texelW, texelH));

    float d1 = ((c3 + 2.0 * c5 + c8) - (c1 + 2.0 * c4 + c6)).x;
    c1 += c3;
    c6 += c8;
    float d2 = ((c6 + 2.0 * c7) - (c1 + 2.0 * c2)).x;
    float sval1 = (sval0 - 1.0) / 8.0;
    vec4 sharpened = corrected;
    if (sqrt(d1 * d1 + d2 * d2) > sharpenEdge) {
        sharpened = orig * sval0 - (c1 + c2 + c4 + c5 + c6 + c7) * sval1;
    }
    vec4 res = sharpened;
    if (STRENGTH != 1.0) {
        res = orig + STRENGTH * (res - orig);
    }
    if (LIMIT_MARGIN >= 0.0) {
        vec4 m1 = HOOKED_tex(uv + vec2(-texelW, -texelH));
        vec4 m2 = HOOKED_tex(uv + vec2(0.0, -texelH));
        vec4 m3 = HOOKED_tex(uv + vec2(texelW, -texelH));
        vec4 m4 = HOOKED_tex(uv + vec2(-texelW, 0.0));
        vec4 m5 = HOOKED_tex(uv + vec2(texelW, 0.0));
        vec4 m6 = HOOKED_tex(uv + vec2(-texelW, texelH));
        vec4 m7 = HOOKED_tex(uv + vec2(0.0, texelH));
        vec4 m8 = HOOKED_tex(uv + vec2(texelW, texelH));
        vec3 lo = min(min(min(min(min(min(min(min(m1.rgb, m2.rgb), m3.rgb), m4.rgb), m5.rgb), m6.rgb), m7.rgb), m8.rgb), orig.rgb);
        vec3 hi = max(max(max(max(max(max(max(max(m1.rgb, m2.rgb), m3.rgb), m4.rgb), m5.rgb), m6.rgb), m7.rgb), m8.rgb), orig.rgb);
        res.rgb = flayerLimit(res.rgb, lo, hi);
    }
    return res;

}
