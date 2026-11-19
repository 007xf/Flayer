// Flayer - port of the MPC-HC shader "denoise.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/denoise.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: denoise
// Flayer extensions: startRadius, radiusStep and iterations parameters (MPC-HC fixes 0.1, 0.1 and 16) with a loop capped at 32; with default values the result equals the MPC-HC shader.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer denoise

vec4 hook() {
float startRadius = 0.100000000;
    float radiusStep = 0.100000000;
    float iterations = 16.000000000;
    float texelW = HOOKED_pt.x;
    float texelH = HOOKED_pt.y;
    vec2 uv = HOOKED_pos;

    vec4 acc = HOOKED_tex( uv);
    float tap = startRadius;
    for (int i = 0; i < 32; ++i) {
        if (float(i) >= iterations) { break; }
        float dx = tap * texelW;
        float dy = tap * texelH;
        acc += HOOKED_tex( uv + vec2(-dx, -dy)) * 0.125;
        acc += HOOKED_tex( uv + vec2(0.0, -dy)) * 0.125;
        acc += HOOKED_tex( uv + vec2(-dx, 0.0)) * 0.125;
        acc += HOOKED_tex( uv + vec2(dx, 0.0)) * 0.125;
        acc += HOOKED_tex( uv + vec2(0.0, dy)) * 0.125;
        acc += HOOKED_tex( uv + vec2(dx, dy)) * 0.125;
        acc += HOOKED_tex( uv + vec2(-dx, dy)) * 0.125;
        acc += HOOKED_tex( uv + vec2(dx, -dy)) * 0.125;
        tap += radiusStep;
    }
    return acc / 16.0;

}
