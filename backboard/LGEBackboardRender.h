#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "../common/LGEProtocol.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LGEFloat2 { float x, y; } LGEFloat2;
typedef struct __attribute__((aligned(16))) LGEFloat4 { float x, y, z, w; } LGEFloat4;

typedef struct LGEUniforms {
    LGEFloat2 resolution;          // 0x00
    LGEFloat2 outputResolution;    // 0x08
    float     radiusPx;            // 0x10
    float     bezelWidthPx;        // 0x14
    float     glassThickness;      // 0x18
    float     refractionScale;     // 0x1c
    float     dispersionStrength;  // 0x20
    float     clarityBoost;        // 0x24
    float     rimGlowStrength;     // 0x28
    float     rimShadeStrength;    // 0x2c
    float     backdropZoom;        // 0x30
    float     sdfSpreadPx;         // 0x34
    float     shapeKind;           // 0x38
    float     isDark;              // 0x3c
    LGEFloat4 tintColor;           // 0x40
} LGEUniforms;

typedef enum LGERouteKind : uint8_t {
    LGERoutePresetRect    = 0,
    LGERoutePresetCapsule = 1,
    LGERoutePresetClear   = 2,
    LGERouteCustomSlot    = 3,
} LGERouteKind;

typedef struct LGEResolvedRoute {
    LGERouteKind kind;
    uint8_t      slotIndex;     // 0..LGE_MAX_PARAM_SLOTS-1 when kind == LGERouteCustomSlot
    bool         dark;
    bool         engineEnabled;
    uint8_t      perfTier;      // LGEPerformanceTier
    float        globalClarity;
    float        globalRefraction;
    float        globalDispersion;
    float        globalRimGlow;
    float        globalRimShade;
} LGEResolvedRoute;

typedef struct LGERendererLayout {
    ptrdiff_t filterAtomOffset;
    ptrdiff_t sourceTextureOffset;
    ptrdiff_t destinationTextureOffset;
    ptrdiff_t contextDestinationOffset;
    ptrdiff_t commandBufferOffset;
} LGERendererLayout;

typedef bool (*LGECopyRouteFn)(uint32_t atom, LGEResolvedRoute *out);
typedef void (*LGERender13Fn)(void *, void *, uintptr_t, void *, float, void *, float, uintptr_t, uintptr_t, uintptr_t, uintptr_t);
typedef void (*LGERender14Fn)(void *, void *, uintptr_t, void *, float, void *, float, double, uintptr_t, uintptr_t, uintptr_t);
typedef void (*LGEStopEncodersFn)(void *);
typedef void (*LGELogFn)(const char *);

typedef struct LGERendererBindings {
    LGERendererLayout layout;
    LGECopyRouteFn    copyRoute;
    LGERender13Fn     previousRender13;
    LGERender14Fn     previousRender14;
    LGEStopEncodersFn stopEncoders;
    LGELogFn          logMessage;
} LGERendererBindings;

LGERendererLayout LGERenderLayoutForOS(unsigned major, ptrdiff_t commandBufferOffset);
bool LGERenderConfigure(const LGERendererBindings *bindings);
bool LGERenderEnsureLibrary(id<MTLDevice> device);
id<MTLRenderPipelineState> LGERenderPipeline(id<MTLDevice> device, MTLPixelFormat format);

void LGERender13(void *self, void *filter, uintptr_t opaque2, void *context, float opacity,
                 void *surface, float scale, uintptr_t flags, uintptr_t a, uintptr_t b, uintptr_t c);
void LGERender14(void *self, void *filter, uintptr_t opaque2, void *context, float opacity,
                 void *surface, float scale, double d2, uintptr_t a, uintptr_t b, uintptr_t c);

#ifdef __cplusplus
}
#endif
