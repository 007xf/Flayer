// Flayer - port of the MPC-HC shader "grayscale.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/grayscale.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: grayscale
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer grayscale

vec4 hook() {
    vec4 c = HOOKED_tex(HOOKED_pos);
    float c0 = dot(c, vec4(0.299, 0.587, 0.114, 0.0));

    return vec4(vec3(c0), c.a);
}
