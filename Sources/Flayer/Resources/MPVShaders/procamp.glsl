// Flayer - port of the MPC-HC shader "procamp.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/procamp.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: procamp
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer procamp

vec4 hook() {
    float Brightness = 0.000000000;   // default 0.0
    float Contrast   = 1.000000000;   // default 1.0
    float Hue        = 0.000000000;   // default 0.0
    float Saturation = 1.000000000;   // default 1.0
    float ymin       = 0.062745098;   // default 16.0 / 255

    float PI = acos(-1.0);

    // HLSL initialiser lists fill rows; GLSL mat constructors take columns,
    // so each matrix below is the transpose of the HLSL initialiser. M * v matches HLSL mul(M, v).
    // r2y rows: ( 0.299, 0.587, 0.114, 0) (-0.147, -0.289, 0.437, 0) (0.615, -0.515, -0.100, 0) (0, 0, 0, 0)
    const mat4 r2y = mat4(vec4( 0.299, -0.147,  0.615, 0.0),
                          vec4( 0.587, -0.289, -0.515, 0.0),
                          vec4( 0.114,  0.437, -0.100, 0.0),
                          vec4( 0.000,  0.000,  0.000, 0.0));
    // y2r rows: (1, 0, 1.140, 0) (1, -0.394, -0.581, 0) (1, 2.028, 0, 0) (0, 0, 0, 0)
    const mat4 y2r = mat4(vec4(1.0,  1.0, 1.0, 0.0),
                          vec4(0.0, -0.394, 2.028, 0.0),
                          vec4(1.140, -0.581, 0.0, 0.0),
                          vec4(0.0,  0.0, 0.0, 0.0));
    // HueMatrix rows: ( cos, sin) (-sin, cos)
    mat2 HueMatrix = mat2(vec2(cos(Hue * PI / 180.0), -sin(Hue * PI / 180.0)),
                          vec2(sin(Hue * PI / 180.0),  cos(Hue * PI / 180.0)));

    vec4 c0 = HOOKED_tex(HOOKED_pos);
    float srcAlpha = c0.a;
    c0 = r2y * c0;
    c0.r = Contrast * (c0.r - ymin) + ymin + Brightness;
    c0.gb = (HueMatrix * c0.gb) * Saturation;
    c0 = y2r * c0;
    return vec4(c0.rgb, srcAlpha);
}
