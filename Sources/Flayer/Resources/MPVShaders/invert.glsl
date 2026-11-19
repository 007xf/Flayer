// Flayer - port of the MPC-HC shader "invert.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/invert.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: invert
// Flayer extensions: the source alpha is kept where MPC-HC also inverts alpha; with default values the colour result equals the MPC-HC shader.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer invert

vec4 hook() {
vec4 c = HOOKED_tex( HOOKED_pos);
    return vec4(vec3(1.0) - c.rgb, c.a);

}
