#import "LGEBackboardRender.h"
#import <os/lock.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <math.h>
#include <string.h>

#define LGE_UOFF(f, n) static_assert(offsetof(LGEUniforms, f) == (n), #f)
LGE_UOFF(resolution, 0x00);
LGE_UOFF(outputResolution, 0x08);
LGE_UOFF(radiusPx, 0x10);
LGE_UOFF(bezelWidthPx, 0x14);
LGE_UOFF(glassThickness, 0x18);
LGE_UOFF(refractionScale, 0x1c);
LGE_UOFF(dispersionStrength, 0x20);
LGE_UOFF(clarityBoost, 0x24);
LGE_UOFF(rimGlowStrength, 0x28);
LGE_UOFF(rimShadeStrength, 0x2c);
LGE_UOFF(backdropZoom, 0x30);
LGE_UOFF(sdfSpreadPx, 0x34);
LGE_UOFF(shapeKind, 0x38);
LGE_UOFF(isDark, 0x3c);
LGE_UOFF(tintColor, 0x40);
static_assert(sizeof(LGEUniforms) == 0x50, "LGEUniforms size must be 80 bytes");
#undef LGE_UOFF

static const char kLGEShaderSource[] = {
#include "LGEGlassShader.inc"
    0
};

namespace {

struct SdfSlotCache {
    id<MTLTexture> texture;
    uint64_t generation;
    uint32_t width;
    uint32_t height;
    float pixelsPerPoint;
    float spreadPx;
    float bezelPx;
};

struct RenderCall {
    void *self, *filter;
    uintptr_t opaque2;
    void *context;
    float opacity;
    void *surface;
    float scale;
    uintptr_t flags, tail0, tail1, tail2;
    bool legacy;
    double opaqueD2;
};

LGERendererBindings gBindings{};
bool gConfigured = false;
os_unfair_lock gLibraryLock = OS_UNFAIR_LOCK_INIT;
os_unfair_lock gPoolLock = OS_UNFAIR_LOCK_INIT;
bool gLibraryAttempted = false;
id<MTLLibrary> gLibrary = nil;
NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *gPipelines = nil;
id<MTLTexture> gDummySdfTexture = nil;

// Shared memory mappings (read-only inside backboardd)
const LGEParamsPoolFile *gParamsMap = nullptr;
const uint8_t *gSdfMap = nullptr;
size_t gSdfMapSize = 0;
SdfSlotCache gSdfSlots[LGE_MAX_SDF_SLOTS]{};

struct Lock {
    os_unfair_lock *lock;
    explicit Lock(os_unfair_lock *p) : lock(p) { os_unfair_lock_lock(lock); }
    ~Lock() { os_unfair_lock_unlock(lock); }
    Lock(const Lock &) = delete;
    Lock &operator=(const Lock &) = delete;
};

// Forward declarations
static void Log(const char *msg);
static void LogError(NSString *prefix, NSError *error);
static void EnsureParamsMapping(void);
static void EnsureSdfMapping(void);
static bool ReadParamSlot(uint8_t slotIdx, LGESlotParams &out);
static id<MTLTexture> EnsureDummySdf(id<MTLDevice> device);
static id<MTLTexture> FetchSdfTexture(id<MTLDevice> device, int32_t slotIdx, float *outSpreadPx, float *outBezelPx, float *outPpp);
static void RunStock(const RenderCall &a);
static bool DimensionMatches(NSUInteger src, NSUInteger dst);
static id<MTLTexture> PopulateUniforms(LGEUniforms &u, const LGEResolvedRoute &route, float scale, id<MTLDevice> device);
static void ExecuteRender(const RenderCall &a);

template<class T>
static T ReadMem(const void *base, ptrdiff_t offset) {
    T val;
    memcpy(&val, static_cast<const uint8_t *>(base) + offset, sizeof(val));
    return val;
}

static id ReadObj(const void *base, ptrdiff_t offset) {
    return (__bridge id)ReadMem<void *>(base, offset);
}

static void Log(const char *msg) {
    if (gBindings.logMessage) gBindings.logMessage(msg);
}

static void LogError(NSString *prefix, NSError *error) {
    Log([[NSString stringWithFormat:@"%@: %@", prefix, error.localizedDescription] UTF8String]);
}

static void EnsureParamsMapping(void) {
    if (gParamsMap) return;
    int fd = open(LGE_PARAMS_POOL_PATH, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st{};
    if (fstat(fd, &st) == 0 && (size_t)st.st_size >= sizeof(LGEParamsPoolFile)) {
        void *p = mmap(nullptr, sizeof(LGEParamsPoolFile), PROT_READ, MAP_SHARED, fd, 0);
        if (p != MAP_FAILED) {
            const auto *hdr = static_cast<const LGEParamsPoolFile *>(p);
            if (hdr->magic == LGE_PARAMS_POOL_MAGIC && hdr->version == LGE_PROTOCOL_VERSION) {
                gParamsMap = hdr;
            } else {
                munmap(p, sizeof(LGEParamsPoolFile));
            }
        }
    }
    close(fd);
}

static void EnsureSdfMapping(void) {
    if (gSdfMap) return;
    int fd = open(LGE_SDF_POOL_PATH, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    struct stat st{};
    const size_t minSize = sizeof(LGESdfPoolHeader) + size_t(LGE_MAX_SDF_SLOTS) * LGE_SDF_SLOT_STRIDE;
    if (fstat(fd, &st) == 0 && (size_t)st.st_size >= minSize) {
        void *p = mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
        if (p != MAP_FAILED) {
            const auto *hdr = static_cast<const LGESdfPoolHeader *>(p);
            if (hdr->magic == LGE_SDF_POOL_MAGIC && hdr->version == LGE_PROTOCOL_VERSION &&
                hdr->slotCount == LGE_MAX_SDF_SLOTS && hdr->slotStride == LGE_SDF_SLOT_STRIDE) {
                gSdfMap = static_cast<const uint8_t *>(p);
                gSdfMapSize = (size_t)st.st_size;
            } else {
                munmap(p, (size_t)st.st_size);
            }
        }
    }
    close(fd);
}

static bool ReadParamSlot(uint8_t slotIdx, LGESlotParams &out) {
    if (slotIdx >= LGE_MAX_PARAM_SLOTS) return false;
    Lock guard(&gPoolLock);
    EnsureParamsMapping();
    if (!gParamsMap) return false;
    const LGESlotParams *src = &gParamsMap->slots[slotIdx];
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        uint64_t seq0 = __atomic_load_n(&src->sequence, __ATOMIC_ACQUIRE);
        if (!seq0 || (seq0 & 1ULL)) continue;
        memcpy(&out, src, sizeof(out));
        uint64_t seq1 = __atomic_load_n(&src->sequence, __ATOMIC_ACQUIRE);
        if (seq0 == seq1 && !(seq1 & 1ULL)) {
            return out.active != 0;
        }
    }
    return false;
}

static id<MTLTexture> EnsureDummySdf(id<MTLDevice> device) {
    Lock guard(&gLibraryLock);
    if (!gDummySdfTexture || gDummySdfTexture.device != device) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                        width:1
                                                                                       height:1
                                                                                    mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        gDummySdfTexture = [device newTextureWithDescriptor:desc];
        uint8_t zero = 0;
        if (gDummySdfTexture) {
            [gDummySdfTexture replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                               mipmapLevel:0
                                 withBytes:&zero
                               bytesPerRow:1];
        }
    }
    return gDummySdfTexture;
}

static id<MTLTexture> FetchSdfTexture(id<MTLDevice> device, int32_t slotIdx,
                                      float *outSpreadPx, float *outBezelPx, float *outPpp) {
    if (slotIdx < 0 || (uint32_t)slotIdx >= LGE_MAX_SDF_SLOTS) return nil;
    Lock guard(&gPoolLock);
    EnsureSdfMapping();
    if (!gSdfMap) return nil;

    const size_t offset = sizeof(LGESdfPoolHeader) + size_t(slotIdx) * LGE_SDF_SLOT_STRIDE;
    if (offset + LGE_SDF_SLOT_STRIDE > gSdfMapSize) return nil;
    const auto *hdr = reinterpret_cast<const LGESdfSlotHeader *>(gSdfMap + offset);
    const uint8_t *payload = gSdfMap + offset + sizeof(LGESdfSlotHeader);

    SdfSlotCache &cache = gSdfSlots[slotIdx];
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        uint64_t seq0 = __atomic_load_n(&hdr->sequence, __ATOMIC_ACQUIRE);
        if (!seq0 || (seq0 & 1ULL)) break;
        LGESdfSlotHeader h;
        memcpy(&h, hdr, sizeof(h));
        if (!h.width || !h.height || h.payloadBytes != h.width * h.height ||
            h.payloadBytes > LGE_SDF_SLOT_MAX_BYTES ||
            !isfinite(h.spreadPx) || h.spreadPx < 1.0f || h.spreadPx > 256.0f ||
            !isfinite(h.pixelsPerPoint) || h.pixelsPerPoint < 0.25f || h.pixelsPerPoint > 4.0f) {
            break;
        }
        if (cache.texture && cache.texture.device == device && cache.generation == h.generation &&
            cache.width == h.width && cache.height == h.height) {
            if (outSpreadPx) *outSpreadPx = cache.spreadPx;
            if (outBezelPx)  *outBezelPx  = cache.bezelPx;
            if (outPpp)      *outPpp      = cache.pixelsPerPoint;
            return cache.texture;
        }
        // Snapshot payload into local stack/heap buffer and validate seqlock before uploading to GPU
        NSMutableData *tmp = [NSMutableData dataWithBytes:payload length:h.payloadBytes];
        uint64_t seq1 = __atomic_load_n(&hdr->sequence, __ATOMIC_ACQUIRE);
        if (seq0 != seq1 || (seq1 & 1ULL)) continue;

        if (!cache.texture || cache.texture.device != device ||
            cache.width != h.width || cache.height != h.height) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                            width:h.width
                                                                                           height:h.height
                                                                                        mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            cache.texture = [device newTextureWithDescriptor:desc];
            cache.width = h.width;
            cache.height = h.height;
        }
        if (cache.texture) {
            [cache.texture replaceRegion:MTLRegionMake2D(0, 0, h.width, h.height)
                             mipmapLevel:0
                               withBytes:tmp.bytes
                             bytesPerRow:h.width];
            cache.generation = h.generation;
            cache.pixelsPerPoint = h.pixelsPerPoint;
            cache.spreadPx = h.spreadPx;
            cache.bezelPx = h.bezelPx;
        }
        break;
    }

    if (cache.texture) {
        if (outSpreadPx) *outSpreadPx = cache.spreadPx;
        if (outBezelPx)  *outBezelPx  = cache.bezelPx;
        if (outPpp)      *outPpp      = cache.pixelsPerPoint;
    }
    return cache.texture;
}

static void RunStock(const RenderCall &a) {
    if (a.legacy && gBindings.previousRender14) {
        gBindings.previousRender14(a.self, a.filter, a.opaque2, a.context, a.opacity,
                                   a.surface, 0.0f, a.opaqueD2, a.tail0, a.tail1, a.tail2);
    } else if (gBindings.previousRender13) {
        gBindings.previousRender13(a.self, a.filter, a.opaque2, a.context, a.opacity,
                                   a.surface, 0.0f, a.flags, a.tail0, a.tail1, a.tail2);
    }
}

static bool DimensionMatches(NSUInteger src, NSUInteger dst) {
    return dst >= src ? (dst - src <= 64) : (src - dst <= 8);
}

static id<MTLTexture> PopulateUniforms(LGEUniforms &u, const LGEResolvedRoute &route,
                                       float scale, id<MTLDevice> device) {
    const float shortest = fminf(u.resolution.x, u.resolution.y);
    const float pxPerPt = fmaxf(scale * 2.0f, 0.5f);
    u.isDark = route.dark ? 1.0f : 0.0f;
    u.backdropZoom = 1.0f;
    u.sdfSpreadPx = 12.0f;
    u.tintColor = route.dark ? LGEFloat4{0.10f, 0.11f, 0.14f, 0.14f}
                             : LGEFloat4{0.96f, 0.97f, 1.00f, 0.12f};

    float dispScale = (route.perfTier == LGEPerformanceTierEco) ? 0.0f
                    : ((route.perfTier == LGEPerformanceTierHigh) ? 1.35f : 1.0f);

    if (route.kind == LGERouteCustomSlot) {
        LGESlotParams sp{};
        if (ReadParamSlot(route.slotIndex, sp)) {
            u.shapeKind = (float)sp.shapeKind;
            u.radiusPx = fminf(fmaxf(sp.cornerRadiusPt * pxPerPt, 0.0f), shortest * 0.5f);
            u.bezelWidthPx = fminf(fmaxf(sp.bezelWidthPt * pxPerPt, 2.0f), shortest * 0.5f);
            u.glassThickness = fmaxf(sp.glassThickness, 1.0f);
            u.refractionScale = fmaxf(sp.refractionScale, 0.0f);
            u.dispersionStrength = fmaxf(sp.dispersionStrength, 0.0f) * dispScale;
            u.clarityBoost = fminf(fmaxf(sp.clarityBoost, 0.0f), 1.0f);
            u.rimGlowStrength = fmaxf(sp.rimGlowStrength, 0.0f);
            u.rimShadeStrength = fmaxf(sp.rimShadeStrength, 0.0f);
            u.backdropZoom = (isfinite(sp.backdropZoom) && sp.backdropZoom > 0.1f) ? sp.backdropZoom : 1.0f;
            const float *t = route.dark ? sp.tintDark : sp.tintLight;
            u.tintColor = LGEFloat4{t[0], t[1], t[2], t[3]};

            if (sp.shapeKind == LGEShapeKindCustomSDF) {
                float spreadPx = 12.0f, bezelPx = 12.0f, ppp = 1.0f;
                id<MTLTexture> sdfTex = FetchSdfTexture(device, sp.sdfSlotIndex, &spreadPx, &bezelPx, &ppp);
                if (sdfTex) {
                    float pointsW = float(sdfTex.width) / ppp;
                    float pointsH = float(sdfTex.height) / ppp;
                    float sx = pointsW > 0.0f ? (u.resolution.x / pointsW) : 1.0f;
                    float sy = pointsH > 0.0f ? (u.resolution.y / pointsH) : 1.0f;
                    float sMin = fminf(sx, sy);
                    // Convert SDF-space spread & bezel into source-texture pixel space
                    u.sdfSpreadPx = fmaxf(spreadPx * (sMin / ppp), 2.0f);
                    u.bezelWidthPx = fmaxf(fmaxf(bezelPx / ppp, sp.bezelWidthPt) * sMin, 2.0f);
                    return sdfTex;
                }
                // Fallback safely to rounded rect if SDF slot is not yet populated
                u.shapeKind = (float)LGEShapeKindRoundedRect;
            }
            return EnsureDummySdf(device);
        }
    }

    // Zero-IPC analytic presets (work across all processes including sandboxed apps)
    u.clarityBoost = route.globalClarity;
    u.refractionScale = route.globalRefraction;
    u.dispersionStrength = route.globalDispersion * dispScale;
    u.rimGlowStrength = route.globalRimGlow;
    u.rimShadeStrength = route.globalRimShade;
    u.glassThickness = 16.0f;
    u.bezelWidthPx = fminf(14.0f * pxPerPt, shortest * 0.45f);

    if (route.kind == LGERoutePresetCapsule) {
        u.shapeKind = (float)LGEShapeKindCapsule;
        u.radiusPx = shortest * 0.5f;
    } else if (route.kind == LGERoutePresetClear) {
        u.shapeKind = (float)LGEShapeKindRoundedRect;
        u.radiusPx = fminf(24.0f * pxPerPt, shortest * 0.5f);
        u.clarityBoost *= 0.45f;
        u.tintColor.w *= 0.45f;
    } else {
        u.shapeKind = (float)LGEShapeKindRoundedRect;
        u.radiusPx = fminf(20.0f * pxPerPt, shortest * 0.5f);
    }
    return EnsureDummySdf(device);
}

static void ExecuteRender(const RenderCall &a) {
    if (!gConfigured) return;
    const LGERendererLayout &layout = gBindings.layout;
    if (layout.commandBufferOffset < 0 || layout.sourceTextureOffset < 0) {
        RunStock(a);
        return;
    }

    uint32_t atom = a.filter ? ReadMem<uint32_t>(a.filter, layout.filterAtomOffset) : 0;
    LGEResolvedRoute route{};
    if (!gBindings.copyRoute || !gBindings.copyRoute(atom, &route) || !route.engineEnabled) {
        RunStock(a);
        return;
    }

    id<MTLCommandBuffer> initialCommand = ReadObj(a.context, layout.commandBufferOffset);
    id<MTLTexture> source = ReadObj(a.surface, layout.sourceTextureOffset);
    if (!initialCommand || !source || !source.device || !source.width || !source.height) {
        RunStock(a);
        return;
    }
    id<MTLDevice> device = source.device;
    if (!LGERenderEnsureLibrary(device)) {
        RunStock(a);
        return;
    }

    LGEUniforms uniforms{};
    uniforms.resolution = {float(source.width), float(source.height)};
    uniforms.outputResolution = uniforms.resolution;
    id<MTLTexture> sdfTex = PopulateUniforms(uniforms, route, a.scale, device);

    RunStock(a);
    if (layout.contextDestinationOffset < 0 || layout.destinationTextureOffset < 0) return;
    void *destSurface = ReadMem<void *>(a.context, layout.contextDestinationOffset);
    if (reinterpret_cast<uintptr_t>(destSurface) < 0x10000) return;
    id<MTLTexture> destination = ReadObj(destSurface, layout.destinationTextureOffset);
    if (!destination || destination.device != device ||
        !(destination.usage & MTLTextureUsageRenderTarget) ||
        !DimensionMatches(source.width, destination.width) ||
        !DimensionMatches(source.height, destination.height)) {
        return;
    }
    uniforms.outputResolution = {float(destination.width), float(destination.height)};

    if (!gBindings.stopEncoders) return;
    gBindings.stopEncoders(a.context);

    id<MTLCommandBuffer> command = ReadObj(a.context, layout.commandBufferOffset);
    if (!command) return;
    id<MTLRenderPipelineState> pipeline = LGERenderPipeline(device, destination.pixelFormat);
    if (!pipeline) return;

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = destination;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return;

    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder setFragmentTexture:(sdfTex ?: EnsureDummySdf(device)) atIndex:1];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}

} // namespace

LGERendererLayout LGERenderLayoutForOS(unsigned major, ptrdiff_t commandBufferOffset) {
    LGERendererLayout l{};
    l.filterAtomOffset = major < 15 ? 0x14 : 0x18;
    l.sourceTextureOffset = l.destinationTextureOffset = major < 17 ? 0x58 : 0x60;
    l.contextDestinationOffset = major == 16 ? 0x110 :
        ((major >= 18 || major == 15) ? 0x108 : 0xf8);
    l.commandBufferOffset = commandBufferOffset;
    return l;
}

bool LGERenderConfigure(const LGERendererBindings *bindings) {
    if (!bindings || !bindings->copyRoute ||
        (!bindings->previousRender13 && !bindings->previousRender14) ||
        !bindings->stopEncoders || bindings->layout.filterAtomOffset < 0 ||
        bindings->layout.sourceTextureOffset < 0 ||
        bindings->layout.destinationTextureOffset < 0 ||
        bindings->layout.contextDestinationOffset < 0) {
        return false;
    }
    gBindings = *bindings;
    gPipelines = [NSMutableDictionary dictionary];
    gConfigured = true;
    return true;
}

bool LGERenderEnsureLibrary(id<MTLDevice> device) {
    Lock guard(&gLibraryLock);
    if (!gLibraryAttempted) {
        gLibraryAttempted = true;
        NSString *source = [NSString stringWithUTF8String:kLGEShaderSource];
        NSError *error = nil;
        gLibrary = [device newLibraryWithSource:source options:nil error:&error];
        if (!gLibrary) LogError(@"Metal shader compile failed", error);
        else Log("LiquidGlassEngine shader library ready");
    }
    return gLibrary != nil;
}

id<MTLRenderPipelineState> LGERenderPipeline(id<MTLDevice> device, MTLPixelFormat format) {
    if (!LGERenderEnsureLibrary(device)) return nil;
    Lock guard(&gLibraryLock);
    if (!gPipelines) return nil;
    id<MTLRenderPipelineState> pipeline = gPipelines[@(format)];
    if (pipeline) return pipeline;

    id<MTLFunction> vtx = [gLibrary newFunctionWithName:@"lgeGlassVertex"];
    id<MTLFunction> frg = [gLibrary newFunctionWithName:@"lgeGlassFragment"];
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vtx;
    desc.fragmentFunction = frg;
    desc.colorAttachments[0].pixelFormat = format;
    NSError *error = nil;
    pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (pipeline) gPipelines[@(format)] = pipeline;
    else LogError([NSString stringWithFormat:@"Pipeline error fmt=%lu", (unsigned long)format], error);
    return pipeline;
}

void LGERender13(void *self, void *filter, uintptr_t opaque2, void *context, float opacity,
                 void *surface, float scale, uintptr_t flags, uintptr_t a, uintptr_t b, uintptr_t c) {
    RenderCall call{self, filter, opaque2, context, opacity, surface, scale, flags, a, b, c, false, 0.0};
    ExecuteRender(call);
}

void LGERender14(void *self, void *filter, uintptr_t opaque2, void *context, float opacity,
                 void *surface, float scale, double d2, uintptr_t a, uintptr_t b, uintptr_t c) {
    RenderCall call{self, filter, opaque2, context, opacity, surface, scale, 0, a, b, c, true, d2};
    ExecuteRender(call);
}
