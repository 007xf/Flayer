// Flayer - port of the MPC-HC shader "YV12ChromaUpsampling.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/YV12ChromaUpsampling.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: yv12ChromaUpsampling
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
// YV12 chroma upsampling fixer
// by Kurt Bernhard 'Leak' Pruenner
//
// Use with YV12 output if the half-resolution chroma
// gets upsampled in hardware by doubling the values
// instead of interpolating between them.
//
// (i.e. if you're getting blocky red edges on dark
// backgrounds...)
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer yv12ChromaUpsampling

vec4 mpp_rgb2yuv(vec4 rgb) {
    // mul(coeffs, rgb): row-major matrix times column vector (row 4 is zero)
    return vec4(
         0.299 * rgb.x +  0.587 * rgb.y +  0.114 * rgb.z,
        -0.147 * rgb.x + -0.289 * rgb.y +  0.436 * rgb.z,
         0.615 * rgb.x + -0.515 * rgb.y + -0.100 * rgb.z,
         0.0);
}

vec4 mpp_yuv2rgb(vec4 yuv) {
    return vec4(
        1.000 * yuv.x +  0.000 * yuv.y +  1.140 * yuv.z,
        1.000 * yuv.x + -0.395 * yuv.y + -0.581 * yuv.z,
        1.000 * yuv.x +  2.032 * yuv.y +  0.000 * yuv.z,
        0.0);
}

vec4 hook() {
    float dx = HOOKED_pt.x;
    float dy = HOOKED_pt.y;
    vec2 tex = HOOKED_pos;

    vec4 yuv00 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(-dx, -dy)));
    vec4 yuv01 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(-dx, 0.0)));
    vec4 yuv02 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(-dx, dy)));
    vec4 yuv10 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(0.0, -dy)));
    vec4 yuv11 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(0.0, 0.0)));
    vec4 yuv12 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(0.0, dy)));
    vec4 yuv20 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(dx, -dy)));
    vec4 yuv21 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(dx, 0.0)));
    vec4 yuv22 = mpp_rgb2yuv(HOOKED_tex(tex + vec2(dx, dy)));

    vec4 yuv =
        (yuv00 * 1.0 + yuv01 * 2.0 + yuv02 * 1.0 +
         yuv10 * 2.0 + yuv11 * 4.0 + yuv12 * 2.0 +
         yuv20 * 1.0 + yuv21 * 2.0 + yuv22 * 1.0) / 16.0;

    yuv.x = yuv11.x;

    return vec4(mpp_yuv2rgb(yuv).rgb, HOOKED_tex(tex).a);
}
