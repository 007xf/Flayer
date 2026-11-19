// Flayer - port of the MPC-HC shader "contour.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/contour.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: contour
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer contour
// Flayer - port of the MPC-HC shader "contour.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/contour.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: contour

vec4 hook() {
    float offset = 4.000000000;
    float dx = HOOKED_pt.x * offset;
    float dy = HOOKED_pt.y * offset;
    vec2 tex = HOOKED_pos;

    vec4 c2 = HOOKED_tex(tex + vec2(0.0, -dy));
    vec4 c4 = HOOKED_tex(tex + vec2(-dx, 0.0));
    vec4 c5 = HOOKED_tex(tex + vec2(0.0, 0.0));
    vec4 c6 = HOOKED_tex(tex + vec2(dx, 0.0));
    vec4 c8 = HOOKED_tex(tex + vec2(0.0, dy));

    vec4 c0 = (-c2 - c4 + c5 * 4.0 - c6 - c8);
    if (length(c0) < 1.0) {
        c0 = vec4(0.0, 0.0, 0.0, 1.0);
    } else { c0 = vec4(1.0, 1.0, 1.0, 1.0); }

    return c0;
}
