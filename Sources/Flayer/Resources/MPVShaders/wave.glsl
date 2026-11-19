// Flayer - port of the MPC-HC shader "wave.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/wave.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: wave
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer wave

vec4 hook() {
float clock = (float(frame) / 60.0);
    float amplitude = 0.050000000;
    float period = 0.300000000;
    vec2 tex = HOOKED_pos;
    vec4 c0 = vec4(0.0, 0.0, 0.0, 1.0);

    tex.x += sin(tex.x + clock / period) * amplitude;
    tex.y += sin(tex.x + clock / period) * amplitude;

    if (tex.x >= 0.0 && tex.x <= 1.0 && tex.y >= 0.0 && tex.y <= 1.0) {
        c0 = HOOKED_tex( tex);
    }

    return c0;

}
