// Flayer - port of the MPC-HC shader "spotlight.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/spotlight.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: spotlight
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer spotlight
// Flayer - port of the MPC-HC shader "spotlight.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/spotlight.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: spotlight

vec4 hook() {
float clock = (float(frame) / 60.0);
    const float PI = acos(-1.0);
    vec2 uv = HOOKED_pos;
    vec4 c0 = HOOKED_tex( uv);
    vec3 lightsrc = vec3(sin(clock * PI / 1.5) / 2.0 + 0.5, cos(clock * PI) / 2.0 + 0.5, 1.0);
    vec3 light = normalize(lightsrc - vec3(uv.x, uv.y, 0.0));
    c0 *= pow(dot(light, vec3(0.0, 0.0, 1.0)), 50.0);
    return c0;

}
