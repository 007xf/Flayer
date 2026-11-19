// MetalEffectCatalog+Generated.swift
// GENERATED FILE - do not edit by hand; regenerate with the port-media
// classic effect port generator. Mirrors Resources/Shaders/*.metal.txt.
import Foundation

enum MetalShaderSources {
    static let bt601To709 = """
// Flayer original, GPL-3.0-or-later. Implements the ITU-R BT.601 → BT.709 matrix correction.
// Effect id: bt601To709
// Decodes R'G'B' to Y'CbCr with the BT.601 luma coefficients (Kr 0.299, Kb 0.114) and re-encodes to R'G'B' with the
// BT.709 coefficients (Kr 0.2126, Kb 0.0722). Full-range arithmetic on normalised values; alpha is preserved.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 c = source.sample(smp, in.texCoord);

    // Luma coefficients (Kr, Kg, Kb) of both standards; Kg = 1 - Kr - Kb.
    const float3 k601 = float3(0.299, 0.587, 0.114);
    const float3 k709 = float3(0.2126, 0.7152, 0.0722);

    // R'G'B' -> Y', Pb, Pr (BT.601).
    float y = dot(c.rgb, k601);
    float pb = (c.b - y) / (2.0 * (1.0 - k601.z));
    float pr = (c.r - y) / (2.0 * (1.0 - k601.x));

    // Y', Pb, Pr -> R'G'B' (BT.709).
    float r = y + 2.0 * (1.0 - k709.x) * pr;
    float b = y + 2.0 * (1.0 - k709.z) * pb;
    float g = (y - k709.x * r - k709.z * b) / k709.y;
    return float4(r, g, b, c.a);
}

"""

    static let contour = """
// Flayer - port of the MPC-HC shader "contour.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/contour.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: contour
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float offset = params[0].x;   // MPC-HC: 4 (pixels)
    float dx = params[0].y * offset;   // 4/width
    float dy = params[0].z * offset;   // 4/height
    float2 tex = in.texCoord;

    float4 c2 = source.sample(smp, tex + float2(0.0, -dy));
    float4 c4 = source.sample(smp, tex + float2(-dx, 0.0));
    float4 c5 = source.sample(smp, tex + float2(0.0, 0.0));
    float4 c6 = source.sample(smp, tex + float2(dx, 0.0));
    float4 c8 = source.sample(smp, tex + float2(0.0, dy));

    float4 c0 = (-c2 - c4 + c5 * 4.0 - c6 - c8);
    if (length(c0) < 1.0) {
        c0 = float4(0.0, 0.0, 0.0, 1.0);
    } else { c0 = float4(1.0, 1.0, 1.0, 1.0); }

    return c0;
}

"""

    static let deinterlaceBlend = """
// Flayer - port of the MPC-HC shader "deinterlace (blend).psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/deinterlace%20(blend).psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: deinterlaceBlend
// Flayer extensions: none; the result equals the MPC-HC shader.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float texelHeight = params[0].y;
    float2 uv = in.texCoord;
    float4 c0 = source.sample(smp, uv);
    float4 c1 = source.sample(smp, uv - float2(0.0, texelHeight));
    float4 c2 = source.sample(smp, uv + float2(0.0, texelHeight));
    return (c0 * 2.0 + c1 + c2) / 4.0;
}

"""

    static let denoise = """
// Flayer - port of the MPC-HC shader "denoise.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/denoise.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: denoise
// Flayer extensions: startRadius, radiusStep and iterations parameters (MPC-HC fixes 0.1, 0.1 and 16) with a loop capped at 32; with default values the result equals the MPC-HC shader.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float startRadius = params[0].x;
    float radiusStep = params[0].y;
    float iterations = params[0].z;
    float texelW = params[1].x;
    float texelH = params[1].y;
    float2 uv = in.texCoord;

    float4 acc = source.sample(smp, uv);
    float tap = startRadius;
    for (int i = 0; i < 32; ++i) {
        if (float(i) >= iterations) { break; }
        float dx = tap * texelW;
        float dy = tap * texelH;
        acc += source.sample(smp, uv + float2(-dx, -dy)) * 0.125;
        acc += source.sample(smp, uv + float2(0.0, -dy)) * 0.125;
        acc += source.sample(smp, uv + float2(-dx, 0.0)) * 0.125;
        acc += source.sample(smp, uv + float2(dx, 0.0)) * 0.125;
        acc += source.sample(smp, uv + float2(0.0, dy)) * 0.125;
        acc += source.sample(smp, uv + float2(dx, dy)) * 0.125;
        acc += source.sample(smp, uv + float2(-dx, dy)) * 0.125;
        acc += source.sample(smp, uv + float2(dx, -dy)) * 0.125;
        tap += radiusStep;
    }
    return acc / 16.0;
}

"""

    static let edgeSharpenJimRo = """
// Flayer - port of the MPC-HC shader "EdgeSharpen.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/EdgeSharpen.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: edgeSharpenJimRo
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float Edge_threshold = params[0].x;   // MPC-HC: 0.2
    float Sharpen_val0 = params[0].y;     // MPC-HC: 2.0
    float Sharpen_val1 = params[0].z;     // MPC-HC: 0.125
    float NbPixel = params[0].w;          // MPC-HC: 1
    float dx = params[1].x * NbPixel;     // NbPixel/width
    float dy = params[1].y * NbPixel;     // NbPixel/height
    float2 tex = in.texCoord;
    float4 Res = 0;

    // Prewitt edge detection, 9 taps
    //   [ 1, 2, 3 ]
    //   [ 4, 0, 5 ]
    //   [ 6, 7, 8 ]
    float4 c0 = source.sample(smp, tex);
    float4 c1 = source.sample(smp, tex + float2(-dx, -dy));
    float4 c2 = source.sample(smp, tex + float2(0.0, -dy));
    float4 c3 = source.sample(smp, tex + float2(dx, -dy));
    float4 c4 = source.sample(smp, tex + float2(-dx, 0.0));
    float4 c5 = source.sample(smp, tex + float2(dx, 0.0));
    float4 c6 = source.sample(smp, tex + float2(-dx, dy));
    float4 c7 = source.sample(smp, tex + float2(0.0, dy));
    float4 c8 = source.sample(smp, tex + float2(dx, dy));

    float4 delta1 = (c6 + c4 + c1 - c3 - c5 - c8);
    float4 delta2 = (c4 + c1 + c2 - c5 - c8 - c7);
    float4 delta3 = (c1 + c2 + c3 - c8 - c7 - c6);
    float4 delta4 = (c2 + c3 + c5 - c7 - c6 - c4);

    float value = length(abs(delta1) + abs(delta2) + abs(delta3) + abs(delta4)) / 6;

    // On an edge (value > Edge_threshold) apply the sharpen filter
    if (value > Edge_threshold) {
        Res = c0 * Sharpen_val0 - (c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8) * Sharpen_val1;
        return Res;
    } else
    { return c0; }
}

"""

    static let emboss = """
// Flayer - port of the MPC-HC shader "emboss.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/emboss.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: emboss
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float dx = params[0].x;
    float dy = params[0].y;
    float2 tex = in.texCoord;

    float4 c1 = source.sample(smp, tex + float2(-dx, -dy));
    float4 c2 = source.sample(smp, tex + float2(0.0, -dy));
    float4 c4 = source.sample(smp, tex + float2(-dx, 0.0));
    float4 c6 = source.sample(smp, tex + float2(dx, 0.0));
    float4 c8 = source.sample(smp, tex + float2(0.0, dy));
    float4 c9 = source.sample(smp, tex + float2(dx, dy));

    float4 c0 = (-c1 - c2 - c4 + c6 + c8 + c9);
    c0 = float4(float3((c0.r + c0.g + c0.b) / 3.0 + 0.5), source.sample(smp, tex).a);

    return c0;
}

"""

    static let grayscale = """
// Flayer - port of the MPC-HC shader "grayscale.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/grayscale.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: grayscale
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 c = source.sample(smp, in.texCoord);
    float c0 = dot(c, float4(0.299, 0.587, 0.114, 0.0));

    return float4(float3(c0), c.a);
}

"""

    static let invert = """
// Flayer - port of the MPC-HC shader "invert.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/invert.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: invert
// Flayer extensions: the source alpha is kept where MPC-HC also inverts alpha; with default values the colour result equals the MPC-HC shader.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 c = source.sample(smp, in.texCoord);
    return float4(float3(1.0) - c.rgb, c.a);
}

"""

    static let letterbox = """
// Flayer - port of the MPC-HC shader "letterbox.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/letterbox.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: letterbox
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 ar = float2(params[0].x, params[0].y);
    float width = params[0].z;
    float height = params[0].w;
    float2 tex = in.texCoord;
    float4 c0 = float4(0.0, 0.0, 0.0, 1.0);

    float h = (1.0 - width / height * ar.y / ar.x) / 2.0;

    if (tex.y >= h && tex.y <= 1.0 - h) {
        c0 = source.sample(smp, tex);
    }

    return c0;
}

"""

    static let levels = """
// Flayer - port of the MPC-HC shader "levels.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/levels.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: levels
// Flayer extensions: inputMax, outputMin, outputMax and gamma parameters with clamping, and the source alpha is kept; with default values the colour result equals the MPC-HC shader.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float inputMin = params[0].x;
    float inputMax = params[0].y;
    float outputMin = params[0].z;
    float outputMax = params[0].w;
    float gamma = params[1].x;

    float4 c = source.sample(smp, in.texCoord);
    float3 v = clamp((c.rgb - float3(inputMin)) / max(inputMax - inputMin, 1e-5), 0.0, 1.0);
    v = pow(v, float3(max(gamma, 0.05)));
    return float4(v * (outputMax - outputMin) + outputMin, c.a);
}

"""

    static let levels2 = """
// Flayer - port of the MPC-HC shader "levels2.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/levels2.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: levels2
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    // The MPC-HC body has no height limit or input maximum parameters; none are exposed.
    float const_1 = params[0].x;   // inputMin, default 16.0/255.0
    float const_2 = 255.0 / 219.0;
    float height = params[0].y;    // p0[1], input height in pixels

    // original pixel
    float4 c0 = source.sample(smp, in.texCoord);

    /* ATI driver only looks at the height */
    if (height >= 720.0) {
        return c0;
    } else {
        return float4(((c0 - const_1) * const_2).rgb, c0.a);
    }
}

"""

    static let nightVision = """
// Flayer - port of the MPC-HC shader "nightvision.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/nightvision.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: nightVision
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 s = source.sample(smp, in.texCoord);
    float c = dot(s, float4(0.2, 0.6, 0.1, 0.1));
    return float4(0.0, c, 0.0, s.a);
}

"""

    static let procamp = """
// Flayer - port of the MPC-HC shader "procamp.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/procamp.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: procamp
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float Brightness = params[0].x;   // default 0.0
    float Contrast   = params[0].y;   // default 1.0
    float Hue        = params[0].z;   // default 0.0
    float Saturation = params[0].w;   // default 1.0
    float ymin       = params[1].x;   // default 16.0 / 255

    float PI = acos(-1.0);

    // HLSL initialiser lists fill rows; MSL float4x4/float2x2 constructors take columns,
    // so each matrix below is the transpose of the HLSL initialiser. M * v matches HLSL mul(M, v).
    // r2y rows: ( 0.299, 0.587, 0.114, 0) (-0.147, -0.289, 0.437, 0) (0.615, -0.515, -0.100, 0) (0, 0, 0, 0)
    const float4x4 r2y = float4x4(float4( 0.299, -0.147,  0.615, 0.0),
                                  float4( 0.587, -0.289, -0.515, 0.0),
                                  float4( 0.114,  0.437, -0.100, 0.0),
                                  float4( 0.000,  0.000,  0.000, 0.0));
    // y2r rows: (1, 0, 1.140, 0) (1, -0.394, -0.581, 0) (1, 2.028, 0, 0) (0, 0, 0, 0)
    const float4x4 y2r = float4x4(float4(1.0,  1.0, 1.0, 0.0),
                                  float4(0.0, -0.394, 2.028, 0.0),
                                  float4(1.140, -0.581, 0.0, 0.0),
                                  float4(0.0,  0.0, 0.0, 0.0));
    // HueMatrix rows: ( cos, sin) (-sin, cos)
    float2x2 HueMatrix = float2x2(float2(cos(Hue * PI / 180.0), -sin(Hue * PI / 180.0)),
                                  float2(sin(Hue * PI / 180.0),  cos(Hue * PI / 180.0)));

    float4 c0 = source.sample(smp, in.texCoord);
    float srcAlpha = c0.a;
    c0 = r2y * c0;
    c0.r = Contrast * (c0.r - ymin) + ymin + Brightness;
    c0.gb = (HueMatrix * c0.gb) * Saturation;
    c0 = y2r * c0;
    return float4(c0.rgb, srcAlpha);
}

"""

    static let sharpen = """
// Flayer - port of the MPC-HC shader "sharpen.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/sharpen.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpen
// Flayer extensions: none; the result equals the MPC-HC shader.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float effectWidth = params[0].x;
    float val0 = params[0].y;
    float val1 = params[0].z;
    float dx = params[0].w * effectWidth;
    float dy = params[1].x * effectWidth;
    float2 uv = in.texCoord;

    float4 c1 = source.sample(smp, uv + float2(-dx, -dy)) * val1;
    float4 c2 = source.sample(smp, uv + float2(0.0, -dy)) * val1;
    float4 c3 = source.sample(smp, uv + float2(-dx, 0.0)) * val1;
    float4 c4 = source.sample(smp, uv + float2(dx, 0.0)) * val1;
    float4 c5 = source.sample(smp, uv + float2(0.0, dy)) * val1;
    float4 c6 = source.sample(smp, uv + float2(dx, dy)) * val1;
    float4 c7 = source.sample(smp, uv + float2(-dx, dy)) * val1;
    float4 c8 = source.sample(smp, uv + float2(dx, -dy)) * val1;
    float4 c9 = source.sample(smp, uv) * val0;
    return c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8 + c9;
}

"""

    static let sharpenComplex = """
// Flayer - port of the MPC-HC shader "SharpenComplex.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/SharpenComplex.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplex
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float threshold = params[0].x;
    float sval0 = params[0].y;
    float sval1 = params[0].z;
    float dx = params[0].w;
    float dy = params[1].x;
    float2 uv = in.texCoord;

    float4 ori = source.sample(smp, uv);
    float4 c1 = source.sample(smp, uv + float2(-dx, -dy));
    float4 c2 = source.sample(smp, uv + float2(0.0, -dy));
    float4 c3 = source.sample(smp, uv + float2(dx, -dy));
    float4 c4 = source.sample(smp, uv + float2(-dx, 0.0));
    float4 c5 = source.sample(smp, uv + float2(dx, 0.0));
    float4 c6 = source.sample(smp, uv + float2(-dx, dy));
    float4 c7 = source.sample(smp, uv + float2(0.0, dy));
    float4 c8 = source.sample(smp, uv + float2(dx, dy));

    float4 flou = (c1 + c3 + c6 + c8 + 2.0 * (c2 + c4 + c5 + c7) + 4.0 * ori) * 0.0625;
    float4 cori = 2.0 * ori - flou;

    float d1 = ((c3 + 2.0 * c5 + c8) - (c1 + 2.0 * c4 + c6)).x;
    float d2 = ((c6 + 2.0 * c7 + c8) - (c1 + 2.0 * c2 + c3)).x;
    float value = sqrt(d1 * d1 + d2 * d2);
    if (value > threshold) {
        return ori * sval0 - (c1 + c2 + c3 + c4 + c5 + c6 + c7 + c8) * sval1;
    }
    return cori;
}

"""

    static let sharpenComplex2 = """
// Flayer - port of the MPC-HC shader "SharpenComplex2.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/SharpenComplex2.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sharpenComplex2
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float mean = params[0].x;
    float coefBlur = params[0].y;
    float sharpenEdge = params[0].z;
    float sval0 = params[0].w;
    float texelW = params[1].x;
    float texelH = params[1].y;
    float dx = mean * texelW;
    float dy = mean * texelH;
    float2 uv = in.texCoord;

    float4 orig = source.sample(smp, uv);
    float4 c1 = source.sample(smp, uv + float2(-dx, -dy));
    float4 c2 = source.sample(smp, uv + float2(0.0, -dy));
    float4 c3 = source.sample(smp, uv + float2(dx, -dy));
    float4 c4 = source.sample(smp, uv + float2(-dx, 0.0));
    float4 c5 = source.sample(smp, uv + float2(dx, 0.0));
    float4 c6 = source.sample(smp, uv + float2(-dx, dy));
    float4 c7 = source.sample(smp, uv + float2(0.0, dy));
    float4 c8 = source.sample(smp, uv + float2(dx, dy));

    float4 flou = (c1 + c3 + c6 + c8 + 2.0 * (c2 + c4 + c5 + c7) + 4.0 * orig) * 0.0625;
    float4 corrected = (1.0 + coefBlur) * orig - coefBlur * flou;

    c1 = source.sample(smp, uv + float2(-texelW, -texelH));
    c2 = source.sample(smp, uv + float2(0.0, -texelH));
    c3 = source.sample(smp, uv + float2(texelW, -texelH));
    c4 = source.sample(smp, uv + float2(-texelW, 0.0));
    c5 = source.sample(smp, uv + float2(texelW, 0.0));
    c6 = source.sample(smp, uv + float2(-texelW, texelH));
    c7 = source.sample(smp, uv + float2(0.0, texelH));
    c8 = source.sample(smp, uv + float2(texelW, texelH));

    float d1 = ((c3 + 2.0 * c5 + c8) - (c1 + 2.0 * c4 + c6)).x;
    c1 += c3;
    c6 += c8;
    float d2 = ((c6 + 2.0 * c7) - (c1 + 2.0 * c2)).x;
    float sval1 = (sval0 - 1.0) / 8.0;
    if (sqrt(d1 * d1 + d2 * d2) > sharpenEdge) {
        return orig * sval0 - (c1 + c2 + c4 + c5 + c6 + c7) * sval1;
    }
    return corrected;
}

"""

    static let sphere = """
// Flayer - port of the MPC-HC shader "sphere.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/sphere.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: sphere
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float clock = params[0].x;
    float r = params[0].y;
    const float PI = acos(-1.0);
    float2 uv = in.texCoord;

    float3 pl = float3(3.0, -3.0, -4.0);
    float4 cl = float4(0.4, 0.4, 0.4, 0.4);
    float3 pc = float3(0.0, 0.0, -1.0);
    float3 ps = float3(0.0, 0.0, 0.5);

    float3 pd = normalize(float3(uv.x - 0.5, uv.y - 0.5, 0.0) - pc);
    float A = 1.0;
    float B = 2.0 * dot(pd, pc - ps);
    float C = dot(pc - ps, pc - ps) - r * r;
    float D = B * B - 4.0 * A * C;
    float4 c0 = float4(0.0);

    if (D >= 0.0) {
        float t = (-B - sqrt(D)) / (2.0 * A);
        float3 p = pc + pd * t;
        float3 n = normalize(p - ps);
        float3 l = normalize(pl - p);

        float3 angles = acos(-n) / PI;
        float2 stex = float2(angles.x, angles.y);
        stex.x = fract(stex.x + fract(clock / 10.0));

        c0 = source.sample(smp, stex) * dot(n, l)
           + cl * pow(max(dot(l, reflect(pd, n)), 0.0), 50.0);
    }
    return c0;
}

"""

    static let spotlight = """
// Flayer - port of the MPC-HC shader "spotlight.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/spotlight.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: spotlight
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float clock = params[0].x;
    const float PI = acos(-1.0);
    float2 uv = in.texCoord;
    float4 c0 = source.sample(smp, uv);
    float3 lightsrc = float3(sin(clock * PI / 1.5) / 2.0 + 0.5, cos(clock * PI) / 2.0 + 0.5, 1.0);
    float3 light = normalize(lightsrc - float3(uv.x, uv.y, 0.0));
    c0 *= pow(dot(light, float3(0.0, 0.0, 1.0)), 50.0);
    return c0;
}

"""

    static let wave = """
// Flayer - port of the MPC-HC shader "wave.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/da6407dd4522973ce5e6b152b4264d88acac7595/src/apps/mplayerc/res/shaders/wave.psh  (MPC-HC release_v1_5_2_3456)
// Copyright (C) the MPC-HC project authors (author list: src/apps/mplayerc/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: wave
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
#include <metal_stdlib>
using namespace metal;

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float clock = params[0].x;
    float amplitude = params[0].y;   // MPC-HC: 1/20 (literal "/20")
    float period = params[0].z;      // MPC-HC: 0.3 (literal "/0.3")
    float2 tex = in.texCoord;
    float4 c0 = float4(0.0, 0.0, 0.0, 1.0);

    tex.x += sin(tex.x + clock / period) * amplitude;
    tex.y += sin(tex.x + clock / period) * amplitude;

    if (tex.x >= 0.0 && tex.x <= 1.0 && tex.y >= 0.0 && tex.y <= 1.0) {
        c0 = source.sample(smp, tex);
    }

    return c0;
}

"""

    static let yv12ChromaUpsampling = """
// Flayer - port of the MPC-HC shader "YV12ChromaUpsampling.psh"
// Upstream: https://github.com/mpc-hc/mpc-hc/blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/src/mpc-hc/res/shaders/YV12ChromaUpsampling.psh  (MPC-HC 1.6.8)
// Copyright (C) the MPC-HC project authors (author list: docs/Authors.txt at the commit above)
// SPDX-License-Identifier: GPL-3.0-or-later
// Effect id: yv12ChromaUpsampling
// Flayer adaptation: output alpha is kept from the source (opaque for generated pixels); MPC-HC's Direct3D 9 path ignored alpha.
// YV12 chroma upsampling fixer
// by Kurt Bernhard 'Leak' Pruenner
//
// Use with YV12 output if the half-resolution chroma
// gets upsampled in hardware by doubling the values
// instead of interpolating between them.
//
// (i.e. if you're getting blocky red edges on dark
// backgrounds...)
#include <metal_stdlib>
using namespace metal;

inline float4 mpp_rgb2yuv(float4 rgb) {
    // mul(coeffs, rgb): row-major matrix times column vector (row 4 is zero)
    return float4(
         0.299 * rgb.x +  0.587 * rgb.y +  0.114 * rgb.z,
        -0.147 * rgb.x + -0.289 * rgb.y +  0.436 * rgb.z,
         0.615 * rgb.x + -0.515 * rgb.y + -0.100 * rgb.z,
         0.0);
}

inline float4 mpp_yuv2rgb(float4 yuv) {
    return float4(
        1.000 * yuv.x +  0.000 * yuv.y +  1.140 * yuv.z,
        1.000 * yuv.x + -0.395 * yuv.y + -0.581 * yuv.z,
        1.000 * yuv.x +  2.032 * yuv.y +  0.000 * yuv.z,
        0.0);
}

struct VSOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VSOut vs_passthrough(uint vid [[vertex_id]]) {
    const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    const float2 texcoords[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    VSOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.texCoord = texcoords[vid];
    return out;
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> source [[texture(0)]],
                        constant float4 *params [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float dx = params[0].x;   // 1 / width
    float dy = params[0].y;   // 1 / height
    float2 tex = in.texCoord;

    float4 yuv00 = mpp_rgb2yuv(source.sample(smp, tex + float2(-dx, -dy)));
    float4 yuv01 = mpp_rgb2yuv(source.sample(smp, tex + float2(-dx, 0.0)));
    float4 yuv02 = mpp_rgb2yuv(source.sample(smp, tex + float2(-dx, dy)));
    float4 yuv10 = mpp_rgb2yuv(source.sample(smp, tex + float2(0.0, -dy)));
    float4 yuv11 = mpp_rgb2yuv(source.sample(smp, tex + float2(0.0, 0.0)));
    float4 yuv12 = mpp_rgb2yuv(source.sample(smp, tex + float2(0.0, dy)));
    float4 yuv20 = mpp_rgb2yuv(source.sample(smp, tex + float2(dx, -dy)));
    float4 yuv21 = mpp_rgb2yuv(source.sample(smp, tex + float2(dx, 0.0)));
    float4 yuv22 = mpp_rgb2yuv(source.sample(smp, tex + float2(dx, dy)));

    float4 yuv =
        (yuv00 * 1.0 + yuv01 * 2.0 + yuv02 * 1.0 +
         yuv10 * 2.0 + yuv11 * 4.0 + yuv12 * 2.0 +
         yuv20 * 1.0 + yuv21 * 2.0 + yuv22 * 1.0) / 16.0;

    yuv.x = yuv11.x;

    return float4(mpp_yuv2rgb(yuv).rgb, source.sample(smp, tex).a);
}

"""

}

// MARK: - Built-in Metal effect catalog (the classic effect set)

enum MetalEffectCatalog {
    static func makeBuiltins() -> [MetalEffect] {
        var effects: [MetalEffect] = []
        effects.append(MetalEffect(
            id: "bt601To709",
            displayName: "BT.601 to BT.709 matrix",
            purpose: "Rec.601 to Rec.709 colour matrix conversion.",
            originalShaderFile: "",
            shaderProfile: "none",
            portNotes: "Flayer original, GPL-3.0-or-later. Implemented from the ITU-R BT.601 and BT.709 luma coefficients; there is no upstream shader.",
            source: MetalShaderSources.bt601To709,
            parameters: [
            ]
        ))
        effects.append(MetalEffect(
            id: "contour",
            displayName: "Contour (edge detect)",
            purpose: "Binary contour/edge detection via 4-neighbour Laplacian.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/contour.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader contour.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.contour,
            parameters: [
                MetalEffectParameter(key: "offsetPixels", displayName: "Neighbour offset in pixels", kind: .float, defaultValue: 4.0, minimum: 0.5, maximum: 16.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "deinterlaceBlend",
            displayName: "Deinterlace (blend)",
            purpose: "Vertical 3-tap blend deinterlacer.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/deinterlace (blend).psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader deinterlace (blend).psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Extra Flayer parameters default to the MPC-HC values.",
            source: MetalShaderSources.deinterlaceBlend,
            parameters: [
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "denoise",
            displayName: "Denoise",
            purpose: "Iterative 8-neighbour averaging denoiser.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/denoise.psh",
            shaderProfile: "ps_3_0",
            portNotes: "Port of the MPC-HC shader denoise.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Extra Flayer parameters default to the MPC-HC values.",
            source: MetalShaderSources.denoise,
            parameters: [
                MetalEffectParameter(key: "startRadius", displayName: "Initial tap radius in pixels", kind: .float, defaultValue: 0.1, minimum: 0.0, maximum: 4.0),
                MetalEffectParameter(key: "radiusStep", displayName: "Radius increment per iteration", kind: .float, defaultValue: 0.1, minimum: 0.0, maximum: 4.0),
                MetalEffectParameter(key: "iterations", displayName: "Number of averaging iterations", kind: .float, defaultValue: 16.0, minimum: 1.0, maximum: 32.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "edgeSharpenJimRo",
            displayName: "EdgeSharpen v1.1 (jim.ro)",
            purpose: "Prewitt edge detector + 8-neighbour sharpening.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/EdgeSharpen.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader EdgeSharpen.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file.",
            source: MetalShaderSources.edgeSharpenJimRo,
            parameters: [
                MetalEffectParameter(key: "edgeThreshold", displayName: "Prewitt edge threshold", kind: .float, defaultValue: 0.2, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "sharpenVal0", displayName: "Centre tap gain", kind: .float, defaultValue: 2.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "sharpenVal1", displayName: "Neighbour tap gain", kind: .float, defaultValue: 0.125, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "nbPixel", displayName: "Kernel radius in pixels", kind: .float, defaultValue: 1.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "emboss",
            displayName: "Emboss",
            purpose: "3x3 directional emboss relief.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/emboss.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader emboss.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.emboss,
            parameters: [
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "grayscale",
            displayName: "Grayscale",
            purpose: "SD/HD luma-weighted grayscale conversion.",
            originalShaderFile: "src/mpc-hc/res/shaders/grayscale.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader grayscale.psh (1.6.8), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.grayscale,
            parameters: [
            ]
        ))
        effects.append(MetalEffect(
            id: "invert",
            displayName: "Invert",
            purpose: "Photographic negative.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/invert.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader invert.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Extra Flayer parameters default to the MPC-HC values.",
            source: MetalShaderSources.invert,
            parameters: [
            ]
        ))
        effects.append(MetalEffect(
            id: "letterbox",
            displayName: "Letterbox",
            purpose: "Draw black letterbox bars for a target display aspect.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/letterbox.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader letterbox.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.letterbox,
            parameters: [
                MetalEffectParameter(key: "targetAspectWidth", displayName: "Target aspect width", kind: .float, defaultValue: 16.0, minimum: 1.0, maximum: 64.0),
                MetalEffectParameter(key: "targetAspectHeight", displayName: "Target aspect height", kind: .float, defaultValue: 9.0, minimum: 1.0, maximum: 64.0),
                MetalEffectParameter(key: "imageWidth", displayName: "auto: input width in pixels", kind: .imageWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "imageHeight", displayName: "auto: input height in pixels", kind: .imageHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "levels",
            displayName: "Levels (16-235 remap)",
            purpose: "BTB/WTW level remap, generalized to arbitrary input/output ranges.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/levels.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader levels.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Extra Flayer parameters default to the MPC-HC values.",
            source: MetalShaderSources.levels,
            parameters: [
                MetalEffectParameter(key: "inputMin", displayName: "Input black point", kind: .float, defaultValue: 0.0627451, minimum: 0.0, maximum: 1.0),
                MetalEffectParameter(key: "inputMax", displayName: "Input white point", kind: .float, defaultValue: 0.9215686, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "outputMin", displayName: "Output black point", kind: .float, defaultValue: 0.0, minimum: 0.0, maximum: 1.0),
                MetalEffectParameter(key: "outputMax", displayName: "Output white point", kind: .float, defaultValue: 1.0, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "gamma", displayName: "Gamma applied after the range remap", kind: .float, defaultValue: 1.0, minimum: 0.1, maximum: 4.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "levels2",
            displayName: "Levels (SD only)",
            purpose: "Levels remap that is skipped for HD sources.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/levels2.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader levels2.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.levels2,
            parameters: [
                MetalEffectParameter(key: "inputMin", displayName: "Input black point", kind: .float, defaultValue: 0.0627451, minimum: 0.0, maximum: 1.0),
                MetalEffectParameter(key: "imageHeight", displayName: "auto: input height in pixels", kind: .imageHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "nightVision",
            displayName: "Night vision",
            purpose: "Green-channel-only luma image.",
            originalShaderFile: "src/mpc-hc/res/shaders/nightvision.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader nightvision.psh (1.6.8), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.nightVision,
            parameters: [
            ]
        ))
        effects.append(MetalEffect(
            id: "procamp",
            displayName: "ProcAmp",
            purpose: "YUV-domain brightness/contrast/hue/saturation.",
            originalShaderFile: "src/mpc-hc/res/shaders/procamp.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader procamp.psh (1.6.8), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.procamp,
            parameters: [
                MetalEffectParameter(key: "brightness", displayName: "Luma brightness offset", kind: .float, defaultValue: 0.0, minimum: -1.0, maximum: 1.0),
                MetalEffectParameter(key: "contrast", displayName: "Luma contrast", kind: .float, defaultValue: 1.0, minimum: 0.0, maximum: 10.0),
                MetalEffectParameter(key: "hue", displayName: "Chroma hue rotation in degrees", kind: .float, defaultValue: 0.0, minimum: -180.0, maximum: 180.0),
                MetalEffectParameter(key: "saturation", displayName: "Chroma saturation", kind: .float, defaultValue: 1.0, minimum: 0.0, maximum: 10.0),
                MetalEffectParameter(key: "ymin", displayName: "Luma black point (16/255)", kind: .float, defaultValue: 0.0627451, minimum: 0.0, maximum: 1.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "sharpen",
            displayName: "Sharpen (3x3)",
            purpose: "Classic 9-tap sharpen kernel.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/sharpen.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader sharpen.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Extra Flayer parameters default to the MPC-HC values.",
            source: MetalShaderSources.sharpen,
            parameters: [
                MetalEffectParameter(key: "effectWidth", displayName: "Kernel radius in pixels", kind: .float, defaultValue: 1.6, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "val0", displayName: "Centre tap gain", kind: .float, defaultValue: 2.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "val1", displayName: "Neighbour tap gain (usually negative)", kind: .float, defaultValue: -0.125, minimum: -2.0, maximum: 0.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "sharpenComplex",
            displayName: "SharpenComplex (jim.ro)",
            purpose: "Gaussian blur subtraction with Sobel-gated hard sharpen.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/SharpenComplex.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader SharpenComplex.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file.",
            source: MetalShaderSources.sharpenComplex,
            parameters: [
                MetalEffectParameter(key: "edgeThreshold", displayName: "Sobel edge threshold", kind: .float, defaultValue: 0.3, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "sharpenVal0", displayName: "Sharpened centre gain", kind: .float, defaultValue: 2.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "sharpenVal1", displayName: "Sharpened neighbour gain", kind: .float, defaultValue: 0.125, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "sharpenComplex2",
            displayName: "SharpenComplex2",
            purpose: "Blur-corrected image with Sobel-gated sharpen.",
            originalShaderFile: "src/mpc-hc/res/shaders/SharpenComplex2.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader SharpenComplex2.psh (1.6.8), GPL-3.0-or-later; see the header of the source file.",
            source: MetalShaderSources.sharpenComplex2,
            parameters: [
                MetalEffectParameter(key: "mean", displayName: "Blur radius scale", kind: .float, defaultValue: 0.6, minimum: 0.0, maximum: 4.0),
                MetalEffectParameter(key: "coefBlur", displayName: "Blur subtraction gain", kind: .float, defaultValue: 2.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "sharpenEdge", displayName: "Sobel edge threshold", kind: .float, defaultValue: 0.2, minimum: 0.0, maximum: 2.0),
                MetalEffectParameter(key: "sharpenVal0", displayName: "Sharpened centre gain", kind: .float, defaultValue: 2.0, minimum: 0.0, maximum: 8.0),
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "sphere",
            displayName: "Sphere (ray-traced)",
            purpose: "Single-sphere ray tracer mapping the video onto a rotating sphere.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/sphere.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader sphere.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file.",
            source: MetalShaderSources.sphere,
            parameters: [
                MetalEffectParameter(key: "time", displayName: "auto: composition time in seconds", kind: .time, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "radius", displayName: "Sphere radius", kind: .float, defaultValue: 0.65, minimum: 0.05, maximum: 1.5),
            ]
        ))
        effects.append(MetalEffect(
            id: "spotlight",
            displayName: "Spotlight",
            purpose: "Animated moving spotlight.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/spotlight.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader spotlight.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file.",
            source: MetalShaderSources.spotlight,
            parameters: [
                MetalEffectParameter(key: "time", displayName: "auto: composition time in seconds", kind: .time, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "wave",
            displayName: "Wave",
            purpose: "Animated sine-wave distortion.",
            originalShaderFile: "src/apps/mplayerc/res/shaders/wave.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader wave.psh (release_v1_5_2_3456), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.wave,
            parameters: [
                MetalEffectParameter(key: "time", displayName: "auto: composition time in seconds", kind: .time, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "amplitude", displayName: "Wave amplitude in normalized units", kind: .float, defaultValue: 0.05, minimum: 0.0, maximum: 0.5),
                MetalEffectParameter(key: "period", displayName: "Clock time scale", kind: .float, defaultValue: 0.3, minimum: 0.01, maximum: 10.0),
            ]
        ))
        effects.append(MetalEffect(
            id: "yv12ChromaUpsampling",
            displayName: "YV12 chroma upsampling fix",
            purpose: "Bilinear chroma repair for badly upsampled YV12 sources.",
            originalShaderFile: "src/mpc-hc/res/shaders/YV12ChromaUpsampling.psh",
            shaderProfile: "ps_2_0",
            portNotes: "Port of the MPC-HC shader YV12ChromaUpsampling.psh (1.6.8), GPL-3.0-or-later; see the header of the source file. Output alpha follows the source.",
            source: MetalShaderSources.yv12ChromaUpsampling,
            parameters: [
                MetalEffectParameter(key: "texelWidth", displayName: "auto: 1 / input width", kind: .texelWidth, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
                MetalEffectParameter(key: "texelHeight", displayName: "auto: 1 / input height", kind: .texelHeight, defaultValue: 0.0, minimum: 0.0, maximum: 0.0),
            ]
        ))
        return effects
    }
}
