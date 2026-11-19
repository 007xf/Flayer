// Flayer - port of the MPC-HC shader "letterbox.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/letterbox.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: letterbox
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer letterbox

vec4 hook() {
    vec4 c0 = vec4(0.0, 0.0, 0.0, 1.0);

    vec2 ar = vec2(16.0, 9.0);
    float width = HOOKED_size.x;
    float height = HOOKED_size.y;
    vec2 tex = HOOKED_pos;
    float h = (1.0 - width / height * ar.y / ar.x) / 2.0;

    if (tex.y >= h && tex.y <= 1.0 - h) {
        c0 = HOOKED_tex(tex);
    }

    return c0;
}
