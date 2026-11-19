// Flayer - port of the MPC-HC shader "levels2.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/levels2.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: levels2
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer levels2

vec4 hook() {
    float const_1 = 0.062745098;   // inputMin, default 16.0/255.0
    float const_2 = 255.0 / 219.0;
    float height = HOOKED_size.y;  // p0[1]

    // original pixel
    vec4 c0 = HOOKED_tex(HOOKED_pos);

    /* ATI driver only looks at the height */
    if (height >= 720.0) {
        return c0;
    } else {
        return vec4(((c0 - const_1) * const_2).rgb, c0.a);
    }
}
