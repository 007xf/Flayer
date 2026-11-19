// Flayer - port of the MPC-HC shader "levels.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/levels.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: levels
// Flayer extensions: inputMax, outputMin, outputMax and gamma parameters with clamping, and the source alpha is kept; with default values the colour result equals the MPC-HC shader.
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer levels

vec4 hook() {
float inputMin = 0.062745100;
    float inputMax = 0.921568600;
    float outputMin = 0.000000000;
    float outputMax = 1.000000000;
    float gamma = 1.000000000;

    vec4 c = HOOKED_tex( HOOKED_pos);
    vec3 v = clamp((c.rgb - vec3(inputMin)) / max(inputMax - inputMin, 1e-5), 0.0, 1.0);
    v = pow(v, vec3(max(gamma, 0.05)));
    return vec4(v * (outputMax - outputMin) + outputMin, c.a);

}
