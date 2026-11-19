// Flayer - port of the MPC-HC shader "nightvision.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/nightvision.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: nightVision
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer nightVision

vec4 hook() {
    vec4 s = HOOKED_tex(HOOKED_pos);
    float c = dot(s, vec4(0.2, 0.6, 0.1, 0.1));
    return vec4(0.0, c, 0.0, s.a);
}
