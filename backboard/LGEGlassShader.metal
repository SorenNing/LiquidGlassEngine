#include <metal_stdlib>
using namespace metal;

// Compact, 16-byte aligned uniform block shared with LGEBackboardRender.h
struct LGEUniforms {
    float2 resolution;           // 0x00 (source texture dims in px)
    float2 outputResolution;     // 0x08 (destination texture dims in px)
    float  radiusPx;             // 0x10 (corner radius in px for RoundedRect)
    float  bezelWidthPx;         // 0x14 (optical edge refraction band in px)
    float  glassThickness;       // 0x18 (lens curvature thickness)
    float  refractionScale;      // 0x1c (displacement multiplier)
    float  dispersionStrength;   // 0x20 (0 = off, >0 = lightweight 3-tap RGB prism split)
    float  clarityBoost;         // 0x24 (0..1 Rec.709 adaptive frost lift)
    float  rimGlowStrength;      // 0x28 (GPU inner highlight rim gain)
    float  rimShadeStrength;     // 0x2c (GPU outer/inner thickness shade gain)
    float  backdropZoom;         // 0x30 (default 1.0)
    float  sdfSpreadPx;          // 0x34 (half-range of R8Unorm SDF in SDF texture px)
    float  shapeKind;            // 0x38 (0=RoundedRect, 1=Capsule, 2=CustomSDF)
    float  isDark;               // 0x3c (0.0=Light, 1.0=Dark)
    float4 tintColor;            // 0x40 (RGBA premultiply-free tint)
};

static inline float lgeEdgeProfile(float distFromEdge, float refractionHeight) {
    float t = saturate(distFromEdge / max(refractionHeight, 0.001));
    return 1.0 - sqrt(t * (2.0 - t));
}

static inline float2 lgeSampleUV(float2 capturePx, constant LGEUniforms &u, float2 dispPx) {
    float2 sampleUV = (capturePx + dispPx) / max(u.resolution, float2(1.0));
    float zoom = max(u.backdropZoom, 0.01);
    sampleUV = float2(0.5) + (sampleUV - float2(0.5)) / zoom;
    return clamp(sampleUV, 0.0, 1.0);
}

static inline float lgeDirectionalHighlight(float distFromEdge,
                                            float bezel,
                                            float2 normal,
                                            float strength,
                                            float isDark) {
    if (strength <= 0.001) return 0.0;
    float ringWidth = clamp(bezel * 0.26, 1.2, 3.2);
    float outerCov = saturate(distFromEdge + 0.5);
    float innerCov = saturate((ringWidth - distFromEdge) + 0.5);
    float ring = outerCov * innerCov * (1.0 - saturate(distFromEdge / ringWidth));
    if (ring <= 0.0001) return 0.0;

    // Dual-lobe specular: primary top-left (-45 deg) + soft bottom-right (+135 deg) rim reflection
    float2 lightA = float2(0.70710678, -0.70710678);
    float2 lightB = float2(-0.70710678, 0.70710678);
    float dirA = saturate((dot(lightA, normal) - 0.12) / 0.88);
    float dirB = saturate((dot(lightB, normal) - 0.28) / 0.72) * 0.45;
    float directional = max(dirA, dirB);
    float h = ring * directional;
    h /= max(1.0 + (1.0 - h) * 1.25, 0.0001);
    float darkScale = mix(1.0, 1.18, isDark);
    return min(h * strength * 0.46 * darkScale, 0.34);
}

static inline float lgeRimShade(float sd, float2 normal, float strength, float isDark) {
    if (strength <= 0.001) return 0.0;
    float nx2 = normal.x * normal.x;
    float side = nx2 * nx2 * nx2;
    // Thin outer contact shadow band (sd in [0..2.2px]) + subtle interior side depth
    float outerBand = saturate(1.0 - abs(sd - 0.9) / 1.4) * step(-0.25, sd);
    float shade = outerBand * mix(0.11 + 0.19 * side, 0.48 * side + 0.08, isDark);
    if (sd < 0.0) {
        float depth = -sd;
        float innerFalloff = exp(-(depth * depth) / 120.0);
        shade += innerFalloff * (0.018 * nx2) * mix(1.0, 1.25, isDark);
    }
    return saturate(shade * strength);
}

static inline float4 lgeRenderPixel(texture2d<float, access::sample> src,
                                    texture2d<float, access::sample> sdfTex,
                                    constant LGEUniforms &u,
                                    uint2 gid,
                                    uint2 dims) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 localUV = (float2(gid) + 0.5) / float2(dims);
    float2 capturePx = localUV * u.resolution;
    float bezel = max(u.bezelWidthPx, 1.0);

    float sd = 0.0;
    float2 dir = float2(0.0, -1.0);
    bool customSdf = (u.shapeKind > 1.5);

    if (customSdf) {
        // 1-tap early-out: completely skip background pixels outside shape + shade band!
        float centerSample = sdfTex.sample(s, localUV).r;
        float spread = max(u.sdfSpreadPx, 2.0);
        sd = (0.5 - centerSample) * (2.0 * spread);
        if (sd > 2.8) {
            return float4(0.0);
        }
        // Smooth 360-deg normal via 4-tap central difference (5 total taps vs 108 legacy ray-march taps)
        float2 texel = float2(1.0) / max(float2(sdfTex.get_width(), sdfTex.get_height()), float2(1.0));
        float sxR = sdfTex.sample(s, clamp(localUV + float2(texel.x, 0.0), 0.0, 1.0)).r;
        float sxL = sdfTex.sample(s, clamp(localUV - float2(texel.x, 0.0), 0.0, 1.0)).r;
        float syB = sdfTex.sample(s, clamp(localUV + float2(0.0, texel.y), 0.0, 1.0)).r;
        float syT = sdfTex.sample(s, clamp(localUV - float2(0.0, texel.y), 0.0, 1.0)).r;
        // Since encoded SDF increases inward, outward normal points along -grad(encoded)
        float2 grad = float2(sxL - sxR, syT - syB);
        float gLen = length(grad);
        dir = (gLen > 0.0005) ? (grad / gLen) : float2(0.0, -1.0);
    } else {
        // Analytic RoundedRect / Capsule SDF (0 extra texture fetches)
        float2 halfSize = u.resolution * 0.5;
        float2 p = capturePx - halfSize;
        float shortest = min(u.resolution.x, u.resolution.y);
        float R = (u.shapeKind > 0.5)
            ? (shortest * 0.5)
            : clamp(u.radiusPx, 0.0, shortest * 0.5);
        float2 core = max(halfSize - float2(R), float2(0.0));
        float2 q = abs(p) - core;
        sd = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - R;
        if (sd > 2.5) {
            return src.sample(s, localUV);
        }
        float2 delta = p - clamp(p, -core, core);
        float dLen = length(delta);
        if (dLen > 0.001) {
            dir = delta / dLen;
        } else {
            dir = (q.x > q.y) ? float2(p.x >= 0.0 ? 1.0 : -1.0, 0.0)
                              : float2(0.0, p.y >= 0.0 ? 1.0 : -1.0);
        }
    }

    float edgeOpacity = saturate(0.5 - sd);
    float rimShade = lgeRimShade(sd, dir, u.rimShadeStrength, u.isDark);

    // Outer shade halo only (outside glass body, inside 2.5px contact shadow)
    if (edgeOpacity <= 0.001) {
        if (customSdf) {
            return float4(0.0, 0.0, 0.0, rimShade);
        }
        float4 passBg = src.sample(s, localUV);
        return float4(passBg.rgb * (1.0 - rimShade), passBg.a);
    }

    float distFromEdge = max(0.0, -sd);
    float normDisp = (distFromEdge < bezel)
        ? lgeEdgeProfile(distFromEdge, min(max(u.glassThickness, 1.0), bezel))
        : 0.0;

    float2 dispPx = -dir * normDisp * bezel * u.refractionScale * edgeOpacity;
    float2 centerUV = lgeSampleUV(capturePx, u, dispPx);
    float4 bg = src.sample(s, centerUV);
    if (bg.a < 0.01) {
        bg = src.sample(s, localUV);
    }
    if (bg.a < 0.01) {
        return float4(0.0);
    }

    // Lightweight 3-tap chromatic dispersion (only active inside curved bezel ring)
    float dispersion = clamp(u.dispersionStrength, 0.0, 8.0);
    if (dispersion > 0.001 && normDisp > 0.01) {
        float2 abPx = -dir * normDisp * dispersion * 4.5 * edgeOpacity;
        float4 rSamp = src.sample(s, lgeSampleUV(capturePx, u, dispPx + abPx));
        float4 bSamp = src.sample(s, lgeSampleUV(capturePx, u, dispPx - abPx));
        if (rSamp.a < 0.01) rSamp = bg;
        if (bSamp.a < 0.01) bSamp = bg;
        bg.r = rSamp.r;
        bg.b = bSamp.b;
    }

    // Rec.709 adaptive crystal luma lift + optional tint
    float luma = dot(bg.rgb, float3(0.2126, 0.7152, 0.0722));
    float clarity = clamp(u.clarityBoost, 0.0, 1.0);
    float3 frostTarget = mix(float3(1.0), float3(0.86), u.isDark);
    float liftFactor = clarity * mix(0.24, 0.10, luma) * mix(1.0, 0.75, u.isDark);
    float3 outRGB = mix(bg.rgb, frostTarget, liftFactor);
    outRGB = mix(outRGB, u.tintColor.rgb, saturate(u.tintColor.a));

    // Apply GPU-fused inner highlight rim & subtle thickness shade
    outRGB *= (1.0 - rimShade * 0.55);
    float highlight = lgeDirectionalHighlight(distFromEdge, bezel, dir, u.rimGlowStrength, u.isDark) * edgeOpacity;
    float outLuma = dot(outRGB, float3(0.2126, 0.7152, 0.0722));
    highlight *= mix(0.40, 1.0, outLuma);
    outRGB = 1.0 - (1.0 - outRGB) * (1.0 - highlight);

    if (!customSdf && edgeOpacity < 0.999) {
        float4 origBg = src.sample(s, localUV);
        outRGB = mix(origBg.rgb * (1.0 - rimShade), outRGB, edgeOpacity);
        return float4(outRGB, origBg.a);
    }

    return float4(outRGB, edgeOpacity);
}

struct LGEVertexOut {
    float4 position [[position]];
};

vertex LGEVertexOut lgeGlassVertex(uint vertexID [[vertex_id]]) {
    constexpr float2 positions[] = {
        float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)
    };
    LGEVertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    return out;
}

fragment float4 lgeGlassFragment(
    LGEVertexOut in [[stage_in]],
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::sample> sdfTex [[texture(1)]],
    constant LGEUniforms &u [[buffer(0)]])
{
    uint2 dims(src.get_width(), src.get_height());
    float2 sourcePos = in.position.xy - (u.outputResolution - u.resolution) * 0.5;
    if (any(sourcePos < float2(0.0)) || any(sourcePos >= u.resolution)) {
        return float4(0.0);
    }
    uint2 gid = min(uint2(sourcePos), dims - 1);
    return lgeRenderPixel(src, sdfTex, u, gid, dims);
}
