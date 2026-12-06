#import "LGEGlassIPC.h"
#import "../common/LGESdfGenerator.h"
#import <os/lock.h>
#include <notify.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <math.h>
#include <string.h>
#include <vector>

namespace {

os_unfair_lock gIpcLock = OS_UNFAIR_LOCK_INIT;
LGEParamsPoolFile *gParamsPool = nullptr;
uint8_t *gSdfPool = nullptr;
size_t gSdfPoolSize = 0;
uint32_t gLocalParamMask = 0;
uint32_t gLocalSdfMask = 0;
uint64_t gParamGen = 0;
uint64_t gSdfGen = 0;
int gStatusToken = -1;

// Forward declarations
static bool EnsureParamsPoolWritable(void);
static bool EnsureSdfPoolWritable(void);

static bool EnsureParamsPoolWritable(void) {
    if (gParamsPool) return true;
    int fd = open(LGE_PARAMS_POOL_PATH, O_RDWR | O_CREAT | O_CLOEXEC, 0666);
    if (fd < 0) return false;
    const size_t total = sizeof(LGEParamsPoolFile);
    struct stat st{};
    bool needInit = (fstat(fd, &st) != 0 || (size_t)st.st_size < total);
    if (needInit) {
        if (ftruncate(fd, (off_t)total) != 0) {
            close(fd);
            return false;
        }
        fchmod(fd, 0666);
    }
    void *p = mmap(nullptr, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return false;
    auto *pool = static_cast<LGEParamsPoolFile *>(p);
    if (needInit || pool->magic != LGE_PARAMS_POOL_MAGIC || pool->version != LGE_PROTOCOL_VERSION) {
        memset(pool, 0, total);
        pool->magic = LGE_PARAMS_POOL_MAGIC;
        pool->version = LGE_PROTOCOL_VERSION;
        pool->slotCount = LGE_MAX_PARAM_SLOTS;
    }
    gParamsPool = pool;
    return true;
}

static bool EnsureSdfPoolWritable(void) {
    if (gSdfPool) return true;
    int fd = open(LGE_SDF_POOL_PATH, O_RDWR | O_CREAT | O_CLOEXEC, 0666);
    if (fd < 0) return false;
    const size_t total = sizeof(LGESdfPoolHeader) + size_t(LGE_MAX_SDF_SLOTS) * LGE_SDF_SLOT_STRIDE;
    struct stat st{};
    bool needInit = (fstat(fd, &st) != 0 || (size_t)st.st_size < total);
    if (needInit) {
        if (ftruncate(fd, (off_t)total) != 0) {
            close(fd);
            return false;
        }
        fchmod(fd, 0666);
    }
    void *p = mmap(nullptr, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return false;
    auto *hdr = static_cast<LGESdfPoolHeader *>(p);
    if (needInit || hdr->magic != LGE_SDF_POOL_MAGIC || hdr->version != LGE_PROTOCOL_VERSION ||
        hdr->slotCount != LGE_MAX_SDF_SLOTS || hdr->slotStride != LGE_SDF_SLOT_STRIDE) {
        memset(p, 0, sizeof(LGESdfPoolHeader));
        for (uint32_t i = 0; i < LGE_MAX_SDF_SLOTS; ++i) {
            auto *sh = reinterpret_cast<LGESdfSlotHeader *>(
                static_cast<uint8_t *>(p) + sizeof(LGESdfPoolHeader) + size_t(i) * LGE_SDF_SLOT_STRIDE);
            memset(sh, 0, sizeof(*sh));
        }
        hdr->magic = LGE_SDF_POOL_MAGIC;
        hdr->version = LGE_PROTOCOL_VERSION;
        hdr->slotCount = LGE_MAX_SDF_SLOTS;
        hdr->slotStride = LGE_SDF_SLOT_STRIDE;
    }
    gSdfPool = static_cast<uint8_t *>(p);
    gSdfPoolSize = total;
    return true;
}

} // namespace

bool LGEQueryBackendStatus(LGEBackendStatusCode *outCode, LGEPerformanceTier *outTier, uint32_t *outPid) {
    os_unfair_lock_lock(&gIpcLock);
    if (gStatusToken < 0) {
        notify_register_check(LGE_STATUS_STATE_SLOT, &gStatusToken);
    }
    int tok = gStatusToken;
    os_unfair_lock_unlock(&gIpcLock);
    if (tok < 0) {
        if (outCode) *outCode = LGEBackendStatusOffline;
        if (outTier) *outTier = LGEPerformanceTierBalanced;
        if (outPid)  *outPid  = 0;
        return false;
    }
    uint64_t raw = 0;
    if (notify_get_state(tok, &raw) != NOTIFY_STATUS_OK) {
        if (outCode) *outCode = LGEBackendStatusOffline;
        if (outTier) *outTier = LGEPerformanceTierBalanced;
        if (outPid)  *outPid  = 0;
        return false;
    }
    return LGEUnpackStatusSlot(raw, outCode, outTier, outPid);
}

int32_t LGEAcquireParamSlot(void) {
    os_unfair_lock_lock(&gIpcLock);
    int32_t found = -1;
    for (uint32_t i = 0; i < LGE_MAX_PARAM_SLOTS; ++i) {
        if ((gLocalParamMask & (1u << i)) == 0) {
            gLocalParamMask |= (1u << i);
            found = (int32_t)i;
            break;
        }
    }
    os_unfair_lock_unlock(&gIpcLock);
    return found;
}

void LGEReleaseParamSlot(int32_t slotIndex) {
    if (slotIndex < 0 || (uint32_t)slotIndex >= LGE_MAX_PARAM_SLOTS) return;
    os_unfair_lock_lock(&gIpcLock);
    gLocalParamMask &= ~(1u << (uint32_t)slotIndex);
    if (gParamsPool) {
        LGESlotParams *dst = &gParamsPool->slots[slotIndex];
        uint64_t seq = dst->sequence + (dst->sequence & 1ULL);
        __atomic_store_n(&dst->sequence, seq + 1ULL, __ATOMIC_RELEASE);
        dst->active = 0;
        dst->sdfSlotIndex = -1;
        __atomic_store_n(&dst->sequence, seq + 2ULL, __ATOMIC_RELEASE);
    }
    os_unfair_lock_unlock(&gIpcLock);
}

bool LGEWriteParamSlot(int32_t slotIndex, const LGESlotParams *params) {
    if (!params || slotIndex < 0 || (uint32_t)slotIndex >= LGE_MAX_PARAM_SLOTS) return false;
    os_unfair_lock_lock(&gIpcLock);
    if (!EnsureParamsPoolWritable()) {
        os_unfair_lock_unlock(&gIpcLock);
        return false;
    }
    LGESlotParams *dst = &gParamsPool->slots[slotIndex];
    uint64_t seq = dst->sequence + (dst->sequence & 1ULL);
    __atomic_store_n(&dst->sequence, seq + 1ULL, __ATOMIC_RELEASE);
    LGESlotParams copy = *params;
    copy.sequence = seq + 1ULL;
    copy.generation = ++gParamGen;
    copy.active = 1u;
    copy.ownerPid = (uint32_t)getpid();
    memcpy(dst, &copy, sizeof(copy));
    __atomic_store_n(&dst->sequence, seq + 2ULL, __ATOMIC_RELEASE);
    os_unfair_lock_unlock(&gIpcLock);
    return true;
}

int32_t LGEAcquireSdfSlot(void) {
    os_unfair_lock_lock(&gIpcLock);
    int32_t found = -1;
    for (uint32_t i = 0; i < LGE_MAX_SDF_SLOTS; ++i) {
        if ((gLocalSdfMask & (1u << i)) == 0) {
            gLocalSdfMask |= (1u << i);
            found = (int32_t)i;
            break;
        }
    }
    os_unfair_lock_unlock(&gIpcLock);
    return found;
}

void LGEReleaseSdfSlot(int32_t slotIndex) {
    if (slotIndex < 0 || (uint32_t)slotIndex >= LGE_MAX_SDF_SLOTS) return;
    os_unfair_lock_lock(&gIpcLock);
    gLocalSdfMask &= ~(1u << (uint32_t)slotIndex);
    os_unfair_lock_unlock(&gIpcLock);
}

bool LGEPublishCompactPathSdf(int32_t slotIndex,
                              CGPathRef path,
                              CGSize viewSizePoints,
                              float renderScale,
                              float bezelPoints,
                              uint64_t *inOutLastHash) {
    if (!path || slotIndex < 0 || (uint32_t)slotIndex >= LGE_MAX_SDF_SLOTS) return false;
    if (!(viewSizePoints.width > 1.0) || !(viewSizePoints.height > 1.0)) return false;

    // Compact 0.5x~1.0x raster budget automatically capped to LGE_SDF_SLOT_MAX_BYTES (256KB)
    float scale = (isfinite(renderScale) && renderScale >= 0.25f && renderScale <= 2.0f) ? renderScale : 0.5f;
    double rawW = ceil(viewSizePoints.width * scale);
    double rawH = ceil(viewSizePoints.height * scale);
    if (rawW * rawH > (double)LGE_SDF_SLOT_MAX_BYTES) {
        double shrink = sqrt((double)LGE_SDF_SLOT_MAX_BYTES / (rawW * rawH));
        scale = (float)fmax(scale * shrink, 0.25);
        rawW = floor(viewSizePoints.width * scale);
        rawH = floor(viewSizePoints.height * scale);
    }
    uint32_t w = (uint32_t)fmax(rawW, 4.0);
    uint32_t h = (uint32_t)fmax(rawH, 4.0);
    uint32_t payloadBytes = w * h;
    if (!payloadBytes || payloadBytes > LGE_SDF_SLOT_MAX_BYTES) return false;

    std::vector<uint8_t> alpha(payloadBytes, 0);
    CGContextRef ctx = CGBitmapContextCreate(alpha.data(), w, h, 8, w, NULL, kCGImageAlphaOnly);
    if (!ctx) return false;
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)h);
    CGContextScaleCTM(ctx, (CGFloat)scale, -(CGFloat)scale);
    CGContextSetShouldAntialias(ctx, true);
    CGContextAddPath(ctx, path);
    CGContextSetGrayFillColor(ctx, 1.0, 1.0);
    CGContextFillPath(ctx);
    CGContextRelease(ctx);

    uint64_t contentHash = LGESdfGenerator::fnv1a64(alpha.data(), alpha.size());
    contentHash ^= ((uint64_t)w << 32) ^ (uint64_t)h;
    if (inOutLastHash && *inOutLastHash == contentHash) {
        return true; // Identical rasterized silhouette -> zero SDF recompute & zero IPC copy
    }

    float bezelPx = fmaxf(bezelPoints * scale, 2.0f);
    float spreadPx = fminf(fmaxf(bezelPx + 4.0f, 8.0f), 64.0f);
    std::vector<uint8_t> sdf(payloadBytes, 0);
    if (!LGESdfGenerator::generateR8Sdf(alpha.data(), (int)w, (int)h, spreadPx, sdf.data())) {
        return false;
    }

    os_unfair_lock_lock(&gIpcLock);
    if (!EnsureSdfPoolWritable()) {
        os_unfair_lock_unlock(&gIpcLock);
        return false;
    }
    const size_t offset = sizeof(LGESdfPoolHeader) + size_t(slotIndex) * LGE_SDF_SLOT_STRIDE;
    auto *hdr = reinterpret_cast<LGESdfSlotHeader *>(gSdfPool + offset);
    uint8_t *dstPayload = gSdfPool + offset + sizeof(LGESdfSlotHeader);

    uint64_t seq = hdr->sequence + (hdr->sequence & 1ULL);
    __atomic_store_n(&hdr->sequence, seq + 1ULL, __ATOMIC_RELEASE);
    hdr->generation = ++gSdfGen;
    hdr->contentHash = contentHash;
    hdr->width = w;
    hdr->height = h;
    hdr->payloadBytes = payloadBytes;
    hdr->ownerPid = (uint32_t)getpid();
    hdr->pixelsPerPoint = scale;
    hdr->spreadPx = spreadPx;
    hdr->bezelPx = bezelPx;
    memcpy(dstPayload, sdf.data(), payloadBytes);
    __atomic_store_n(&hdr->sequence, seq + 2ULL, __ATOMIC_RELEASE);
    os_unfair_lock_unlock(&gIpcLock);

    if (inOutLastHash) *inOutLastHash = contentHash;
    return true;
}
