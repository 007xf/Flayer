// Flayer - port of the MPC-HC shader "deinterlace (blend).psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/deinterlace%20(blend).psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: deinterlaceBlend
// Flayer extensions: none; the result equals the MPC-HC shader.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer deinterlaceBlend

vec4 hook() {
float texelHeight = HOOKED_pt.y;
    vec2 uv = HOOKED_pos;
    vec4 c0 = HOOKED_tex( uv);
    vec4 c1 = HOOKED_tex( uv - vec2(0.0, texelHeight));
    vec4 c2 = HOOKED_tex( uv + vec2(0.0, texelHeight));
    return (c0 * 2.0 + c1 + c2) / 4.0;

}
