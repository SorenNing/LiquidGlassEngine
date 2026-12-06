#import "LGEBackboardRegister.h"
#import "LGEBackboardResolver.h"
#import "LGEBackboardRender.h"
#import <CoreFoundation/CoreFoundation.h>
#import <os/lock.h>
#include <dlfcn.h>
#include <notify.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <math.h>
#include <unordered_map>
#include <unordered_set>

extern "C" {
void *LGECoreEdge = nullptr;
__attribute__((naked, noinline, used)) uintptr_t LGEEdgeForward(void) {
#if __has_feature(ptrauth_calls)
    __asm__ volatile(
        "adrp x16, _LGECoreEdge@PAGE\n"
        "ldr x16, [x16, _LGECoreEdge@PAGEOFF]\n"
        "cbz x16, 1f\n"
        "braaz x16\n"
        "1: mov x0, #0\n"
        "ret");
#else
    __asm__ volatile(
        "adrp x16, _LGECoreEdge@PAGE\n"
        "ldr x16, [x16, _LGECoreEdge@PAGEOFF]\n"
        "cbz x16, 1f\n"
        "br x16\n"
        "1: mov x0, #0\n"
        "ret");
#endif
}
}

namespace {

struct RouteEntry {
    LGERouteKind kind;
    uint8_t slotIndex;
    bool dark;
};

struct GuardRecord {
    uint32_t magic;
    uint32_t version;
    int64_t  boot;
    uint64_t lastMillis;
    uint32_t starts;
    uint32_t disabled;
};
static_assert(sizeof(GuardRecord) == 32, "GuardRecord size");

struct IdentityProbe {
    uint32_t magic;
    uint32_t version;
    uint64_t fingerprint;
    uint32_t stage;
    uint32_t reserved;
};
static_assert(sizeof(IdentityProbe) == 24, "IdentityProbe size");

LGEResolvedSymbols gSymbols{};
os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
bool gInstalled = false;
bool gHooksAttempted = false;
bool gHooksInstalled = false;
bool gDebugLog = false;
unsigned gMajor = 0;

// Live global preferences
bool gEngineEnabled = true;
LGEPerformanceTier gPerfTier = LGEPerformanceTierBalanced;
float gClarity = 0.55f;
float gRefraction = 2.40f;
float gDispersion = 1.20f;
float gRimGlow = 1.00f;
float gRimShade = 1.00f;

int gStatusToken = -1;
LGEBackendStatusCode gBackendStatus = LGEBackendStatusOffline;

using IdentityFn = uintptr_t (*)(void *, void *);
using HookFn = void (*)(void *, void *, void **);
IdentityFn gPrevIdentity = nullptr;
LGERender13Fn gPrevRender13 = nullptr;
LGERender14Fn gPrevRender14 = nullptr;
HookFn gHookFn = nullptr;

static std::unordered_map<uint32_t, RouteEntry> &Routes(void) {
    static auto *m = new std::unordered_map<uint32_t, RouteEntry>();
    return *m;
}

static std::unordered_set<uint32_t> &RegisteredAtoms(void) {
    static auto *s = new std::unordered_set<uint32_t>();
    return *s;
}

// Forward declarations (every static function declared before first use)
static void LogMsg(const char *msg);
static void PublishStatusSlot(LGEBackendStatusCode code);
static NSDictionary *LoadPrefsDict(void);
static float PrefFloat(NSDictionary *d, NSString *k, float fallback, float lo, float hi);
static void ReloadPreferences(void);
static bool CopyRoute(uint32_t atom, LGEResolvedRoute *out);
static uint32_t FilterAtom(void *filter);
static bool IsCustomAtom(void *filter);
static uintptr_t HookIdentity(void *self, void *filter);
static uintptr_t DirectIdentity(void *, void *);
static void HookRender13(void *s, void *f, uintptr_t o, void *c, float a, void *surf, float scale, uintptr_t flags, uintptr_t x, uintptr_t y, uintptr_t z);
static void HookRender14(void *s, void *f, uintptr_t o, void *c, float a, void *surf, float scale, double d, uintptr_t x, uintptr_t y, uintptr_t z);
static bool ReadGuard(GuardRecord &g);
static bool WriteAtomicFile(const char *path, const void *bytes, size_t len);
static bool StartCrashGuard(void);
static bool WriteIdentityProbe(uintptr_t target, uint32_t stage);
static bool ResolveHookBackend(void);
static bool InstallHooks(void);
static void PrefsNotificationCallback(CFNotificationCenterRef, void *, CFStringRef, const void *, CFDictionaryRef);
static void RegisterAtom(const char *name, const void *descriptor, RouteEntry entry);
static void RegisterFilterSet(void);

static void LogMsg(const char *msg) {
    if (!gDebugLog || !msg) return;
    FILE *f = fopen(LGE_BACKBOARD_LOG_PATH, "a");
    if (f) {
        fprintf(f, "[LiquidGlassEngine] %s\n", msg);
        fclose(f);
    }
}

static void PublishStatusSlot(LGEBackendStatusCode code) {
    gBackendStatus = code;
    if (gStatusToken < 0) {
        notify_register_check(LGE_STATUS_STATE_SLOT, &gStatusToken);
    }
    if (gStatusToken >= 0) {
        uint64_t packed = LGEPackStatusSlot(code, gPerfTier, (uint32_t)getpid());
        notify_set_state(gStatusToken, packed);
    }
}

static NSDictionary *LoadPrefsDict(void) {
    const char *plain = "/var/mobile/Library/Preferences/com.ning.liquidglass.engine.plist";
    using RootFn = const char *(*)(const char *);
    RootFn rootFn = (RootFn)dlsym(RTLD_DEFAULT, "jbroot");
    const char *resolved = rootFn ? rootFn(plain) : plain;
    NSDictionary *d = resolved ? [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithUTF8String:resolved]] : nil;
    if ([d isKindOfClass:NSDictionary.class]) return d;
    NSDictionary *fb = [NSDictionary dictionaryWithContentsOfFile:@"/var/jb/var/mobile/Library/Preferences/com.ning.liquidglass.engine.plist"];
    return [fb isKindOfClass:NSDictionary.class] ? fb : @{};
}

static float PrefFloat(NSDictionary *d, NSString *k, float fallback, float lo, float hi) {
    id v = d[k];
    if (![v respondsToSelector:@selector(floatValue)]) return fallback;
    float f = [v floatValue];
    if (!isfinite(f)) return fallback;
    return fminf(fmaxf(f, lo), hi);
}

static void ReloadPreferences(void) {
    NSDictionary *d = LoadPrefsDict();
    bool enabled = [d[@"LGE.Enabled"] respondsToSelector:@selector(boolValue)]
        ? [d[@"LGE.Enabled"] boolValue] : true;
    int tierVal = [d[@"LGE.PerformanceTier"] respondsToSelector:@selector(intValue)]
        ? [d[@"LGE.PerformanceTier"] intValue] : (int)LGEPerformanceTierBalanced;
    if (tierVal < 0) tierVal = 0;
    if (tierVal > (int)LGEPerformanceTierHigh) tierVal = (int)LGEPerformanceTierHigh;
    bool dispOn = [d[@"LGE.Dispersion.Enabled"] respondsToSelector:@selector(boolValue)]
        ? [d[@"LGE.Dispersion.Enabled"] boolValue] : true;

    float clarity = PrefFloat(d, @"LGE.Clarity", 55.0f, 0.0f, 100.0f) / 100.0f;
    float refraction = PrefFloat(d, @"LGE.Refraction", 2.40f, 0.0f, 5.0f);
    float dispersion = dispOn ? PrefFloat(d, @"LGE.DispersionStrength", 1.20f, 0.0f, 4.0f) : 0.0f;
    float rimGlow = PrefFloat(d, @"LGE.RimGlow", 100.0f, 0.0f, 200.0f) / 100.0f;
    float rimShade = PrefFloat(d, @"LGE.RimShade", 100.0f, 0.0f, 200.0f) / 100.0f;
    bool debug = [d[@"LGE.DebugLog"] respondsToSelector:@selector(boolValue)]
        ? [d[@"LGE.DebugLog"] boolValue] : false;

    os_unfair_lock_lock(&gLock);
    gEngineEnabled = enabled;
    gPerfTier = (LGEPerformanceTier)tierVal;
    gClarity = clarity;
    gRefraction = refraction;
    gDispersion = dispersion;
    gRimGlow = rimGlow;
    gRimShade = rimShade;
    gDebugLog = debug;
    os_unfair_lock_unlock(&gLock);

    if (gInstalled) {
        PublishStatusSlot(enabled ? LGEBackendStatusReady : LGEBackendStatusDisabled);
    }
}

static bool CopyRoute(uint32_t atom, LGEResolvedRoute *out) {
    if (!out) return false;
    os_unfair_lock_lock(&gLock);
    auto it = Routes().find(atom);
    if (it == Routes().end()) {
        os_unfair_lock_unlock(&gLock);
        return false;
    }
    out->kind = it->second.kind;
    out->slotIndex = it->second.slotIndex;
    out->dark = it->second.dark;
    out->engineEnabled = gEngineEnabled;
    out->perfTier = (uint8_t)gPerfTier;
    out->globalClarity = gClarity;
    out->globalRefraction = gRefraction;
    out->globalDispersion = gDispersion;
    out->globalRimGlow = gRimGlow;
    out->globalRimShade = gRimShade;
    os_unfair_lock_unlock(&gLock);
    return true;
}

static uint32_t FilterAtom(void *filter) {
    uint32_t atom = 0;
    if (filter) memcpy(&atom, static_cast<const char *>(filter) + (gMajor < 15 ? 0x14 : 0x18), sizeof(atom));
    return atom;
}

static bool IsCustomAtom(void *filter) {
    uint32_t atom = FilterAtom(filter);
    os_unfair_lock_lock(&gLock);
    bool found = RegisteredAtoms().find(atom) != RegisteredAtoms().end();
    os_unfair_lock_unlock(&gLock);
    return found;
}

static uintptr_t HookIdentity(void *self, void *filter) {
    return IsCustomAtom(filter) ? 0 : (gPrevIdentity ? gPrevIdentity(self, filter) : 0);
}

static uintptr_t DirectIdentity(void *, void *) { return 0; }

static void HookRender13(void *s, void *f, uintptr_t o, void *c, float a, void *surf, float scale,
                         uintptr_t flags, uintptr_t x, uintptr_t y, uintptr_t z) {
    if (IsCustomAtom(f)) LGERender13(s, f, o, c, a, surf, scale, flags, x, y, z);
    else if (gPrevRender13) gPrevRender13(s, f, o, c, a, surf, scale, flags, x, y, z);
}

static void HookRender14(void *s, void *f, uintptr_t o, void *c, float a, void *surf, float scale,
                         double d, uintptr_t x, uintptr_t y, uintptr_t z) {
    if (IsCustomAtom(f)) LGERender14(s, f, o, c, a, surf, scale, d, x, y, z);
    else if (gPrevRender14) gPrevRender14(s, f, o, c, a, surf, scale, d, x, y, z);
}

static bool ReadGuard(GuardRecord &g) {
    int fd = open(LGE_BACKBOARD_GUARD_PATH, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t n = read(fd, &g, sizeof(g));
    close(fd);
    return n == (ssize_t)sizeof(g) && g.magic == 0x4C474744u && g.version == 1u;
}

static bool WriteAtomicFile(const char *path, const void *bytes, size_t len) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s.%d.tmp", path, getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return false;
    bool ok = write(fd, bytes, len) == (ssize_t)len;
    if (ok) fsync(fd);
    close(fd);
    if (ok && rename(tmp, path) == 0) return true;
    unlink(tmp);
    return false;
}

static bool StartCrashGuard(void) {
    struct timeval boot{};
    size_t size = sizeof(boot);
    int mib[] = {CTL_KERN, KERN_BOOTTIME};
    int64_t epoch = sysctl(mib, 2, &boot, &size, nullptr, 0) == 0 ? boot.tv_sec : 0;
    struct timespec ts{};
    uint64_t now = 0;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        now = uint64_t(ts.tv_sec) * 1000ull + uint64_t(ts.tv_nsec) / 1000000ull;
    }
    GuardRecord g{};
    if (!ReadGuard(g) || !epoch || g.boot != epoch) {
        g = {0x4C474744u, 1u, epoch, 0, 0, 0};
    } else if (g.disabled) {
        PublishStatusSlot(LGEBackendStatusSafeMode);
        return false;
    }
    g.starts = (!g.lastMillis || now < g.lastMillis || now - g.lastMillis > 60000ull) ? 1u : (g.starts + 1u);
    g.lastMillis = now;
    if (g.starts > 2u) {
        g.disabled = 1u;
        WriteAtomicFile(LGE_BACKBOARD_GUARD_PATH, &g, sizeof(g));
        PublishStatusSlot(LGEBackendStatusSafeMode);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR(LGE_NOTIFY_SAFE_MODE), nullptr, nullptr, true);
        LogMsg("Safe mode triggered after 3 rapid backboardd restarts");
        return false;
    }
    WriteAtomicFile(LGE_BACKBOARD_GUARD_PATH, &g, sizeof(g));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45000000000ll),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        GuardRecord cur{};
        if (ReadGuard(cur) && cur.boot == epoch && !cur.disabled) {
            cur.starts = 0;
            cur.lastMillis = 0;
            WriteAtomicFile(LGE_BACKBOARD_GUARD_PATH, &cur, sizeof(cur));
        }
    });
    return true;
}

static bool WriteIdentityProbe(uintptr_t target, uint32_t stage) {
    uintptr_t raw = LGEStripCode(target);
    uint64_t hash = raw ? 0x14650fb0739d0383ull : 0;
    if (raw) {
        for (unsigned i = 0; i < 32; ++i) {
            hash = (hash ^ ((const unsigned char *)raw)[i]) * 0x100000001b3ull;
        }
    }
    IdentityProbe p{0x4C474950u, 1u, hash, stage, 0};
    return WriteAtomicFile(LGE_IDENTITY_PROBE_PATH, &p, sizeof(p));
}

static bool ResolveHookBackend(void) {
    gHookFn = (HookFn)dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (gHookFn) return true;
    const char *paths[] = {
        "/usr/lib/libellekit.dylib",
        "/usr/lib/libsubstrate.dylib",
        "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate",
        "/var/jb/usr/lib/libellekit.dylib",
        "/var/jb/usr/lib/libsubstrate.dylib",
        "libellekit.dylib",
        "libsubstrate.dylib",
    };
    using RootFn = const char *(*)(const char *);
    RootFn rootFn = (RootFn)dlsym(RTLD_DEFAULT, "jbroot");
    for (const char *path : paths) {
        const char *resolved = (path[0] == '/' && rootFn) ? rootFn(path) : path;
        if (!resolved) continue;
        void *handle = dlopen(resolved, RTLD_NOW | RTLD_GLOBAL);
        if (handle) gHookFn = (HookFn)dlsym(handle, "MSHookFunction");
        if (gHookFn) return true;
    }
    return false;
}

static bool InstallHooks(void) {
    if (gHooksAttempted) return gHooksInstalled;
    gHooksAttempted = true;
    if (!ResolveHookBackend()) {
        LogMsg("MSHookFunction unavailable");
        return false;
    }
    uintptr_t identity = gSymbols.gaussianVtable[0];
    uintptr_t render = gSymbols.gaussianVtable[gSymbols.renderSlot];
    bool skipAll = access(LGE_IDENTITY_PROBE_PATH, F_OK) == 0;

    void *prev = nullptr;
    if (!skipAll && WriteIdentityProbe(identity, 0)) {
        gHookFn((void *)LGEStripCode(identity), (void *)LGEStripCode((uintptr_t)&HookIdentity), &prev);
        unlink(LGE_IDENTITY_PROBE_PATH);
        gPrevIdentity = (IdentityFn)LGEMakeCallable((uintptr_t)prev);
    } else {
        gPrevIdentity = (IdentityFn)LGEMakeCallable(identity);
    }
    if (!gPrevIdentity) return false;

    // Only hook edgeInfoSlot if it was cleanly resolved (tolerates coexistence with other tweaks)
    if (gSymbols.edgeInfoSlot >= 0) {
        uintptr_t edge = gSymbols.gaussianVtable[gSymbols.edgeInfoSlot];
        prev = nullptr;
        if (!skipAll && WriteIdentityProbe(edge, 1)) {
            gHookFn((void *)LGEStripCode(edge), (void *)LGEStripCode((uintptr_t)&LGEEdgeForward), &prev);
            unlink(LGE_IDENTITY_PROBE_PATH);
            LGECoreEdge = LGEMakeCallable((uintptr_t)prev);
        } else {
            LGECoreEdge = LGEMakeCallable(edge);
        }
    }

    prev = nullptr;
    if (!skipAll && WriteIdentityProbe(render, 2)) {
        uintptr_t replacement = (gMajor < 15) ? (uintptr_t)&HookRender14 : (uintptr_t)&HookRender13;
        gHookFn((void *)LGEStripCode(render), (void *)LGEStripCode(replacement), &prev);
        unlink(LGE_IDENTITY_PROBE_PATH);
        prev = LGEMakeCallable((uintptr_t)prev);
    } else {
        prev = LGEMakeCallable(render);
    }
    if (gMajor < 15) gPrevRender14 = (LGERender14Fn)prev;
    else gPrevRender13 = (LGERender13Fn)prev;
    gHooksInstalled = (prev != nullptr);
    return gHooksInstalled;
}

static void PrefsNotificationCallback(CFNotificationCenterRef, void *, CFStringRef, const void *, CFDictionaryRef) {
    ReloadPreferences();
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR(LGE_NOTIFY_PARAMS_RELOAD), nullptr, nullptr, true);
}

static void RegisterAtom(const char *name, const void *descriptor, RouteEntry entry) {
    if (!name || !descriptor || !gSymbols.internAtom || !gSymbols.addFilter) return;
    uint32_t atom = gSymbols.internAtom(name);
    if (!atom) return;
    os_unfair_lock_lock(&gLock);
    Routes()[atom] = entry;
    bool first = RegisteredAtoms().insert(atom).second;
    os_unfair_lock_unlock(&gLock);
    if (first) gSymbols.addFilter(atom, descriptor);
}

static void RegisterFilterSet(void) {
    if (gInstalled) return;
    if (!gSymbols.filterTableSlot || !gSymbols.gaussianVtable) return;
#if __has_feature(ptrauth_calls)
    const bool hookMode = true;
#else
    const bool hookMode = (gMajor < 15 || gMajor >= 17 || gSymbols.edgeInfoSlot < 0);
#endif
    if (hookMode && !InstallHooks()) {
        LogMsg("Hook installation failed");
        return;
    }
    if (!*gSymbols.filterTableSlot) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250000000ll),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            RegisterFilterSet();
        });
        return;
    }

    const void *descriptor = gSymbols.gaussianDescriptor;
    if (!hookMode) {
        gPrevRender13 = (LGERender13Fn)LGEMakeCallable(gSymbols.gaussianVtable[gSymbols.renderSlot]);
        LGECoreEdge = LGEMakeCallable(gSymbols.gaussianVtable[gSymbols.edgeInfoSlot]);
        if (!gPrevRender13 || !LGECoreEdge) return;
        uintptr_t *vtable = (uintptr_t *)mmap(nullptr, 0xb0, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (vtable == MAP_FAILED) return;
        memcpy(vtable, gSymbols.gaussianVtable, 0xb0);
        vtable[0] = LGEStripCode((uintptr_t)&DirectIdentity);
        vtable[gSymbols.edgeInfoSlot] = LGEStripCode((uintptr_t)&LGEEdgeForward);
        vtable[gSymbols.renderSlot] = LGEStripCode((uintptr_t)&LGERender13);
        uintptr_t *ctx = (uintptr_t *)mmap(nullptr, 0x100, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (ctx == MAP_FAILED) { munmap(vtable, 0xb0); return; }
        ctx[0] = (uintptr_t)vtable;
        descriptor = ctx;
    }

    LGERendererBindings bindings{};
    bindings.layout = LGERenderLayoutForOS(gMajor, gSymbols.commandBufferOffset);
    bindings.copyRoute = &CopyRoute;
    bindings.previousRender13 = gPrevRender13;
    bindings.previousRender14 = gPrevRender14;
    bindings.stopEncoders = gSymbols.stopEncoders;
    bindings.logMessage = &LogMsg;
    if (!LGERenderConfigure(&bindings)) return;

    // 1. Register zero-IPC analytic presets (light/dark + .r refresh variants)
    const struct { const char *base; LGERouteKind kind; } presets[] = {
        { LGE_FILTER_PREFIX "rect",    LGERoutePresetRect },
        { LGE_FILTER_PREFIX "capsule", LGERoutePresetCapsule },
        { LGE_FILTER_PREFIX "clear",   LGERoutePresetClear },
    };
    char buf[128];
    for (const auto &p : presets) {
        snprintf(buf, sizeof(buf), "%s.light", p.base);
        RegisterAtom(buf, descriptor, {p.kind, 0, false});
        snprintf(buf, sizeof(buf), "%s.light.r", p.base);
        RegisterAtom(buf, descriptor, {p.kind, 0, false});
        snprintf(buf, sizeof(buf), "%s.dark", p.base);
        RegisterAtom(buf, descriptor, {p.kind, 0, true});
        snprintf(buf, sizeof(buf), "%s.dark.r", p.base);
        RegisterAtom(buf, descriptor, {p.kind, 0, true});
    }

    // 2. Register 16 independent customizable parameter/SDF slots
    for (uint8_t s = 0; s < LGE_MAX_PARAM_SLOTS; ++s) {
        snprintf(buf, sizeof(buf), LGE_FILTER_PREFIX "slot.%u.light", (unsigned)s);
        RegisterAtom(buf, descriptor, {LGERouteCustomSlot, s, false});
        snprintf(buf, sizeof(buf), LGE_FILTER_PREFIX "slot.%u.light.r", (unsigned)s);
        RegisterAtom(buf, descriptor, {LGERouteCustomSlot, s, false});
        snprintf(buf, sizeof(buf), LGE_FILTER_PREFIX "slot.%u.dark", (unsigned)s);
        RegisterAtom(buf, descriptor, {LGERouteCustomSlot, s, true});
        snprintf(buf, sizeof(buf), LGE_FILTER_PREFIX "slot.%u.dark.r", (unsigned)s);
        RegisterAtom(buf, descriptor, {LGERouteCustomSlot, s, true});
    }

    gInstalled = true;
    PublishStatusSlot(gEngineEnabled ? LGEBackendStatusReady : LGEBackendStatusDisabled);
    LogMsg("LiquidGlassEngine registered all presets and 16 slots");
}

} // namespace

void LGEBackboardRegisterBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *proc = NSProcessInfo.processInfo.processName;
        if (![proc isEqualToString:@"backboardd"]) return;
        gMajor = (unsigned)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
        ReloadPreferences();
        if (!StartCrashGuard()) return;
        if (!LGEResolveSymbols(&gSymbols, gMajor)) {
            LogMsg(LGEResolverLastError());
            PublishStatusSlot(LGEBackendStatusOffline);
            return;
        }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nullptr,
            &PrefsNotificationCallback,
            CFSTR(LGE_NOTIFY_PREFS_CHANGED),
            nullptr,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        RegisterFilterSet();
    });
}

__attribute__((constructor))
static void LGEBackboardEntry(void) {
    @autoreleasepool {
        LGEBackboardRegisterBootstrap();
    }
}
