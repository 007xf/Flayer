// Flayer - port of the MPC-HC shader "sphere.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/sphere.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sphere
//!HOOK MAIN
//!BIND HOOKED
//!DESC Flayer sphere
// Flayer - port of the MPC-HC shader "sphere.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/sphere.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sphere

vec4 hook() {
float clock = (float(frame) / 60.0);
    float r = 0.650000000;
    const float PI = acos(-1.0);
    vec2 uv = HOOKED_pos;

    vec3 pl = vec3(3.0, -3.0, -4.0);
    vec4 cl = vec4(0.4, 0.4, 0.4, 0.4);
    vec3 pc = vec3(0.0, 0.0, -1.0);
    vec3 ps = vec3(0.0, 0.0, 0.5);

    vec3 pd = normalize(vec3(uv.x - 0.5, uv.y - 0.5, 0.0) - pc);
    float A = 1.0;
    float B = 2.0 * dot(pd, pc - ps);
    float C = dot(pc - ps, pc - ps) - r * r;
    float D = B * B - 4.0 * A * C;
    vec4 c0 = vec4(0.0);

    if (D >= 0.0) {
        float t = (-B - sqrt(D)) / (2.0 * A);
        vec3 p = pc + pd * t;
        vec3 n = normalize(p - ps);
        vec3 l = normalize(pl - p);

        vec3 angles = acos(-n) / PI;
        vec2 stex = vec2(angles.x, angles.y);
        stex.x = fract(stex.x + fract(clock / 10.0));

        c0 = HOOKED_tex( stex) * dot(n, l)
           + cl * pow(max(dot(l, reflect(pd, n)), 0.0), 50.0);
    }
    return c0;

}
