#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Engine version and identifiers
#define LGE_ENGINE_VERSION_STRING "1.0.0"
#define LGE_ENGINE_DOMAIN         "com.ning.liquidglass.engine"
#define LGE_FILTER_PREFIX         "com.ning.lge."

// Darwin notifications & status slots
#define LGE_NOTIFY_PREFS_CHANGED  "com.ning.liquidglass.engine/PrefsChanged"
#define LGE_NOTIFY_PARAMS_RELOAD  "com.ning.liquidglass.engine/ParamsReloaded"
#define LGE_NOTIFY_SAFE_MODE      "com.ning.liquidglass.engine/SafeMode"
#define LGE_STATUS_STATE_SLOT     "com.ning.liquidglass.engine/StatusSlot"

// Shared files (under Accessibility so SpringBoard & backboardd share RW/RO cleanly)
#define LGE_PARAMS_POOL_PATH      "/var/mobile/Library/Accessibility/lge-params-pool.bin"
#define LGE_SDF_POOL_PATH         "/var/mobile/Library/Accessibility/lge-sdf-pool.bin"
#define LGE_BACKBOARD_GUARD_PATH  "/var/mobile/Library/Accessibility/lge-backboardd-guard.bin"
#define LGE_IDENTITY_PROBE_PATH   "/var/mobile/Library/Accessibility/lge-identity-probe.bin"
#define LGE_BACKBOARD_LOG_PATH    "/var/mobile/Library/Accessibility/lge-backboardd.log"

// Multi-slot capacities (compact memory footprint: ~4KB params + 2MB SDF pool vs 32MB legacy)
#define LGE_MAX_PARAM_SLOTS       16u
#define LGE_MAX_SDF_SLOTS         8u
#define LGE_SDF_SLOT_MAX_BYTES    (256u * 1024u)  // 256 KB per slot (e.g. 512x512 @ 0.5x)
#define LGE_SDF_SLOT_STRIDE       (LGE_SDF_SLOT_MAX_BYTES + 64u)

#define LGE_PARAMS_POOL_MAGIC     0x4C475031u     // 'LGP1'
#define LGE_SDF_POOL_MAGIC        0x4C475331u     // 'LGS1'
#define LGE_PROTOCOL_VERSION      1u

// Status slot bit layout in Darwin notify_set_state(LGE_STATUS_STATE_SLOT)
// bits [0..7]:   status code (0=offline, 1=ready, 2=safe_mode, 3=disabled)
// bits [8..15]:  performance tier (0=eco, 1=balanced, 2=high)
// bits [16..31]: protocol version
// bits [32..63]: backboardd pid
typedef enum LGEBackendStatusCode : uint32_t {
    LGEBackendStatusOffline  = 0,
    LGEBackendStatusReady    = 1,
    LGEBackendStatusSafeMode = 2,
    LGEBackendStatusDisabled = 3,
} LGEBackendStatusCode;

typedef enum LGEPerformanceTier : uint32_t {
    LGEPerformanceTierEco      = 0, // 0.5x backdrop, 0-tap dispersion (lowest GPU power)
    LGEPerformanceTierBalanced = 1, // 0.5x backdrop, 3-tap dispersion (default)
    LGEPerformanceTierHigh     = 2, // 0.75x backdrop, 3-tap wide dispersion
} LGEPerformanceTier;

typedef enum LGEShapeKind : uint32_t {
    LGEShapeKindRoundedRect = 0, // Analytic rounded rect SDF in GPU (0 mask, 0 IPC)
    LGEShapeKindCapsule     = 1, // Analytic capsule SDF (R = min(w,h)/2)
    LGEShapeKindCustomSDF   = 2, // Compact precomputed R8Unorm SDF texture (1~5 taps)
} LGEShapeKind;

typedef struct LGESlotParams {
    uint64_t sequence;            // seqlock: odd=writing, even=stable
    uint64_t generation;          // monotonic revision
    uint32_t active;              // 1 if slot is occupied
    uint32_t shapeKind;           // LGEShapeKind
    int32_t  sdfSlotIndex;        // -1 for analytic shapes, 0..LGE_MAX_SDF_SLOTS-1 for CustomSDF
    uint32_t ownerPid;            // owning process pid
    float    cornerRadiusPt;      // corner radius in points (RoundedRect)
    float    bezelWidthPt;        // refraction bezel width in points
    float    glassThickness;      // optical edge curvature thickness
    float    refractionScale;     // refraction displacement multiplier
    float    dispersionStrength;  // 0.0 = off, >0 = 3-tap RGB prism split
    float    clarityBoost;        // 0.0..1.0 Rec.709 adaptive frost boost
    float    rimGlowStrength;     // 0.0..2.0 GPU inner highlight rim
    float    rimShadeStrength;    // 0.0..2.0 GPU outer/inner thickness shade
    float    backdropZoom;        // 1.0 default
    float    reserved0;
    float    tintLight[4];        // RGBA tint in light appearance
    float    tintDark[4];         // RGBA tint in dark appearance
    uint64_t reservedTail[3];
} LGESlotParams;

typedef struct LGEParamsPoolFile {
    uint32_t      magic;
    uint32_t      version;
    uint32_t      slotCount;
    uint32_t      reserved0;
    uint64_t      reserved1[2];
    LGESlotParams slots[LGE_MAX_PARAM_SLOTS];
} LGEParamsPoolFile;

typedef struct LGESdfSlotHeader {
    uint64_t sequence;            // seqlock: odd=writing, even=stable
    uint64_t generation;          // monotonic revision
    uint64_t contentHash;         // FNV-1a hash for deduplication
    uint32_t width;               // texture width in px
    uint32_t height;              // texture height in px
    uint32_t payloadBytes;        // width * height (R8Unorm)
    uint32_t ownerPid;
    float    pixelsPerPoint;      // e.g. 0.5 .. 2.0
    float    spreadPx;            // SDF half-range in SDF texture pixels
    float    bezelPx;             // refraction bezel width in SDF texture pixels
    float    reserved0;
    uint64_t reserved1;
} LGESdfSlotHeader;

typedef struct LGESdfPoolHeader {
    uint32_t magic;
    uint32_t version;
    uint32_t slotCount;
    uint32_t slotStride;
    uint64_t reserved[2];
} LGESdfPoolHeader;

#ifdef __cplusplus
static_assert(sizeof(LGESlotParams) == 128, "LGESlotParams must be 128 bytes");
static_assert(sizeof(LGEParamsPoolFile) == 32 + 128 * LGE_MAX_PARAM_SLOTS, "LGEParamsPoolFile size");
static_assert(sizeof(LGESdfSlotHeader) == 64, "LGESdfSlotHeader must be 64 bytes");
static_assert(sizeof(LGESdfPoolHeader) == 32, "LGESdfPoolHeader must be 32 bytes");
static_assert(LGE_SDF_SLOT_STRIDE == sizeof(LGESdfSlotHeader) + LGE_SDF_SLOT_MAX_BYTES, "SDF stride");

static inline uint64_t LGEPackStatusSlot(LGEBackendStatusCode code, LGEPerformanceTier tier, uint32_t pid) {
    return ((uint64_t)(code & 0xFFu)) |
           (((uint64_t)(tier & 0xFFu)) << 8) |
           (((uint64_t)(LGE_PROTOCOL_VERSION & 0xFFFFu)) << 16) |
           (((uint64_t)pid) << 32);
}

static inline bool LGEUnpackStatusSlot(uint64_t raw, LGEBackendStatusCode *outCode, LGEPerformanceTier *outTier, uint32_t *outPid) {
    uint32_t ver = (uint32_t)((raw >> 16) & 0xFFFFu);
    if (ver != LGE_PROTOCOL_VERSION) return false;
    uint32_t c = (uint32_t)(raw & 0xFFu);
    uint32_t t = (uint32_t)((raw >> 8) & 0xFFu);
    if (c > LGEBackendStatusDisabled || t > LGEPerformanceTierHigh) return false;
    if (outCode) *outCode = (LGEBackendStatusCode)c;
    if (outTier) *outTier = (LGEPerformanceTier)t;
    if (outPid)  *outPid  = (uint32_t)(raw >> 32);
    return true;
}
#endif

#ifdef __cplusplus
}
#endif
