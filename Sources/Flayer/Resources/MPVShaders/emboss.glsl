// Flayer - port of the MPC-HC shader "emboss.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/emboss.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: emboss
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer emboss

vec4 hook() {
    float dx = HOOKED_pt.x;
    float dy = HOOKED_pt.y;
    vec2 tex = HOOKED_pos;

    vec4 c1 = HOOKED_tex(tex + vec2(-dx, -dy));
    vec4 c2 = HOOKED_tex(tex + vec2(0.0, -dy));
    vec4 c4 = HOOKED_tex(tex + vec2(-dx, 0.0));
    vec4 c6 = HOOKED_tex(tex + vec2(dx, 0.0));
    vec4 c8 = HOOKED_tex(tex + vec2(0.0, dy));
    vec4 c9 = HOOKED_tex(tex + vec2(dx, dy));

    vec4 c0 = (-c1 - c2 - c4 + c6 + c8 + c9);
    c0 = vec4(vec3((c0.r + c0.g + c0.b) / 3.0 + 0.5), HOOKED_tex(tex).a);

    return c0;
}
