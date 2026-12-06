#include "LGEBackboardResolver.h"
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/vm_prot.h>
#include <dlfcn.h>
#include <string.h>
#include <ptrauth.h>

namespace {
struct Range { uintptr_t begin, end; vm_prot_t prot; };
Range gRanges[32] = {};
size_t gRangeCount = 0;
uintptr_t gText = 0, gTextEnd = 0;
bool gInitialized = false, gScannedCluster = false;
uintptr_t gAddFilter = 0, gGaussianDesc = 0, gFilterTableSlot = 0;
const char *gLastError = "not initialized";

// Forward declarations
static bool Fail(const char *err);
static bool InRange(uintptr_t a, size_t n, const Range &r);
static bool Readable(uintptr_t a, size_t n);
static bool Executable(uintptr_t a, size_t n);
static uint32_t ReadWord(uintptr_t a);
static uintptr_t ReadPtr(uintptr_t a);
static int64_t SignExtend(uint64_t value, unsigned bits);
static uintptr_t AdrpPage(uintptr_t pc, uint32_t insn);
static uintptr_t AdrpAdd(uintptr_t pc);
static uintptr_t AdrpLdr(uintptr_t pc);
static uintptr_t FindCString(const char *s);
static uintptr_t FindXref(uintptr_t target);
static uintptr_t FindPrologue(uintptr_t site, unsigned words);
static uintptr_t RegistrationCall(uintptr_t pc, uintptr_t end, uintptr_t *ctx);
static void ScanGaussianCluster(void);
static uintptr_t ResolveInternAtom(void);
static uintptr_t ResolveStopEncoders(void);
static ptrdiff_t ResolveMetalCmdBufOffset(void);
static int ResolveRenderVtableSlot(const uintptr_t *v, unsigned count);
static int ResolveEdgeInfoVtableSlot(const uintptr_t *v, unsigned count);

static bool Fail(const char *err) { gLastError = err; return false; }

static bool InRange(uintptr_t a, size_t n, const Range &r) {
    return a >= r.begin && a < r.end && n <= r.end - a;
}

static bool Readable(uintptr_t a, size_t n) {
    for (size_t i = 0; i < gRangeCount; ++i) {
        if ((gRanges[i].prot & VM_PROT_READ) && InRange(a, n, gRanges[i])) return true;
    }
    return false;
}

static bool Executable(uintptr_t a, size_t n) {
    for (size_t i = 0; i < gRangeCount; ++i) {
        if ((gRanges[i].prot & VM_PROT_EXECUTE) && InRange(a, n, gRanges[i])) return true;
    }
    return false;
}

static uint32_t ReadWord(uintptr_t a) {
    uint32_t w = 0;
    memcpy(&w, (const void *)a, sizeof(w));
    return w;
}

static uintptr_t ReadPtr(uintptr_t a) {
    uintptr_t p = 0;
    memcpy(&p, (const void *)a, sizeof(p));
    return p;
}

static int64_t SignExtend(uint64_t value, unsigned bits) {
    return (int64_t)(value << (64 - bits)) >> (64 - bits);
}

static uintptr_t AdrpPage(uintptr_t pc, uint32_t insn) {
    uint64_t imm = ((insn >> 5) & 0x7ffffu) * 4u + ((insn >> 29) & 3u);
    return (pc & ~(uintptr_t)0xfff) + SignExtend(imm, 21) * 4096;
}

static uintptr_t AdrpAdd(uintptr_t pc) {
    if (!Readable(pc, 8)) return 0;
    uint32_t a = ReadWord(pc), b = ReadWord(pc + 4);
    if ((a & 0x9f000000u) != 0x90000000u || (b & 0x7f800000u) != 0x11000000u) return 0;
    uintptr_t imm = (b >> 10) & 0xfff;
    if (b & 0x400000) imm <<= 12;
    return AdrpPage(pc, a) + imm;
}

static uintptr_t AdrpLdr(uintptr_t pc) {
    if (!Readable(pc, 8)) return 0;
    uint32_t a = ReadWord(pc), b = ReadWord(pc + 4);
    if ((a & 0x9f000000u) != 0x90000000u || (b >> 22) != 0x3e5) return 0;
    return AdrpPage(pc, a) + ((b >> 7) & 0x7ff8);
}

static uintptr_t FindCString(const char *s) {
    size_t n = strlen(s) + 1;
    if (!gInitialized || n > gTextEnd - gText) return 0;
    const char *p = (const char *)gText;
    const char *end = (const char *)(gTextEnd - n);
    while (p <= end) {
        p = (const char *)memchr(p, *s, (size_t)(end - p) + 1);
        if (!p) break;
        if (memcmp(p, s, n) == 0) return (uintptr_t)p;
        ++p;
    }
    return 0;
}

static uintptr_t FindXref(uintptr_t target) {
    if (!target) return 0;
    for (uintptr_t p = gText; p + 8 <= gTextEnd; p += 4) {
        if (AdrpAdd(p) == target) return p;
    }
    return 0;
}

static uintptr_t FindPrologue(uintptr_t site, unsigned words) {
    uintptr_t start = site - gText > words * 4u ? site - words * 4u : gText;
    for (uintptr_t p = site; ; p -= 4) {
        uint32_t w = ReadWord(p);
        if (w == 0xd503237f) return p;
        if ((w & 0xffe003e0u) == 0xa9a003e0u || (w & 0xff8003ffu) == 0xd10003ffu) {
            return (p > gText && ReadWord(p - 4) == 0xd503237f) ? (p - 4) : p;
        }
        if (p <= start) break;
    }
    return 0;
}

static uintptr_t RegistrationCall(uintptr_t pc, uintptr_t end, uintptr_t *ctx) {
    if ((ReadWord(pc) & 0xff80001fu) != 0x52800000u) return 0;
    uintptr_t descriptor = AdrpAdd(pc - 8);
    if (!descriptor || (descriptor & 7)) return 0;
    for (unsigned i = 1; i <= 4 && pc + i * 4 < end; ++i) {
        uint32_t w = ReadWord(pc + i * 4);
        if ((w >> 26) == 0x25) {
            *ctx = descriptor;
            return pc + i * 4 + SignExtend(w & 0x3ffffffu, 26) * 4;
        }
    }
    return 0;
}

static void ScanGaussianCluster(void) {
    if (gScannedCluster || !gInitialized) return;
    gScannedCluster = true;
    if (gTextEnd - gText < 40) return;
    uintptr_t end = gTextEnd - 32;
    for (uintptr_t p = gText + 8; p < end; p += 4) {
        uintptr_t contexts[8] = {};
        uintptr_t target = RegistrationCall(p, end, &contexts[0]);
        if (!target) continue;
        unsigned count = 1;
        uintptr_t cursor = p;
        while (count < 8) {
            uintptr_t limit = cursor + 64 < end ? cursor + 64 : end;
            uintptr_t ctx = 0;
            bool found = false;
            while ((cursor += 4) < limit) {
                if (RegistrationCall(cursor, end, &ctx) == target) {
                    contexts[count++] = ctx;
                    found = true;
                    break;
                }
            }
            if (!found) break;
        }
        if (count < 4) continue;
        uintptr_t table = 0;
        for (unsigned back = 2; back <= 25 && p >= gText + back * 4; ++back) {
            uintptr_t candidate = p - back * 4;
            if (candidate <= gText) break;
            table = AdrpLdr(candidate);
            if (table) break;
        }
        if (!Executable(target, 4) || !Readable(contexts[1], 8) || !Readable(table, 8)) {
            Fail("Gaussian cluster targets out of QuartzCore image");
            return;
        }
        gAddFilter = target;
        gGaussianDesc = contexts[1];
        gFilterTableSlot = table;
        return;
    }
    Fail("no four-call Gaussian registration cluster found");
}

static uintptr_t ResolveInternAtom(void) {
    uintptr_t exported = LGEStripCode((uintptr_t)dlsym(RTLD_DEFAULT, "CAInternAtomWithCString"));
    if (exported && Executable(exported, 4)) return exported;
    if (!gInitialized) return 0;
    for (uintptr_t p = gText; p + 28 <= gTextEnd; p += 4) {
        if (ReadWord(p) == 0xa9be4ff4 && ReadWord(p + 4) == 0xa9017bfd &&
            ReadWord(p + 8) == 0x910043fd && ReadWord(p + 12) == 0xaa0003f3 &&
            (ReadWord(p + 16) >> 26) == 0x25 && ReadWord(p + 20) == 0xaa0003f4 &&
            (ReadWord(p + 24) & 0x7f00001fu) == 0x35000000u) {
            return (p > gText && ReadWord(p - 4) == 0xd503237f) ? (p - 4) : p;
        }
    }
    Fail("CAInternAtomWithCString not found");
    return 0;
}

static uintptr_t ResolveStopEncoders(void) {
    uintptr_t site = FindXref(FindCString("!memoryless_in_use ()"));
    uintptr_t entry = site ? FindPrologue(site, 0x200) : 0;
    if (!entry) Fail("stop_encoders not found");
    return entry;
}

static ptrdiff_t ResolveMetalCmdBufOffset(void) {
    uintptr_t site = FindXref(FindCString("Command buffer allocation failed!\n"));
    uintptr_t entry = site ? FindPrologue(site, 0x400) : 0;
    if (!entry) {
        Fail("Metal commandBuffer offset anchor not found");
        return -1;
    }
    uint32_t aliases = 1;
    for (unsigned i = 0; i < 48 && entry + i * 4 + 4 <= gTextEnd; ++i) {
        uint32_t w = ReadWord(entry + i * 4);
        if ((w & 0xffe0ffe0u) == 0xaa0003e0u) {
            uint32_t bit = 1u << (w & 31);
            aliases = (aliases & (1u << ((w >> 16) & 31))) ? (aliases | bit) : (aliases & ~bit);
        } else if ((w >> 23) == 0x1f2) {
            uint32_t offset = (w >> 7) & 0x7ff8;
            if (offset >= 0x400 && (aliases & (1u << ((w >> 5) & 31)))) return (ptrdiff_t)offset;
            if (w & 0x400000) aliases &= ~(1u << (w & 31));
        }
    }
    Fail("command-buffer access absent in window");
    return -1;
}

static int ResolveRenderVtableSlot(const uintptr_t *v, unsigned count) {
    if (!v || count < 2 || !Readable((uintptr_t)v, count * 8)) return -1;
    for (unsigned slot = 0; slot + 1 < count; ++slot) {
        uintptr_t f = LGEStripCode(v[slot]);
        if (!Executable(f, 4)) continue;
        for (unsigned i = 0; i < 23 && Executable(f + i * 4, 4); ++i) {
            uint32_t w = ReadWord(f + i * 4);
            if (w == 0xd65f03c0) break;
            if (w == 0xf9400008 && Executable(f + (i + 1) * 4, 4)) {
                uint32_t load = ReadWord(f + (i + 1) * 4);
                uint32_t target = (load >> 10) & 0xfff;
                if ((load & 0xffc003ffu) == 0xf9400108u && target == slot + 1) {
                    for (unsigned k = i + 2; k < i + 16 && Executable(f + k * 4, 4); ++k) {
                        uint32_t b = ReadWord(f + k * 4);
                        if ((b & 0xffdfffffu) == 0xd61f0100u) return (int)target;
                        if (b == 0xd65f03c0) break;
                    }
                }
            } else if (w == 0xf9400010) {
                for (unsigned j = i + 1; j < 23 && j < i + 10 && Executable(f + j * 4, 4); ++j) {
                    uint32_t load = ReadWord(f + j * 4);
                    if ((load & 0xffe00fffu) != 0xf8400e08u) continue;
                    uint32_t target = (load >> 15) & 0x3f;
                    if (target != slot + 1) break;
                    for (unsigned k = j + 1; k <= 23 && k < j + 10 && Executable(f + k * 4, 4); ++k) {
                        uint32_t b = ReadWord(f + k * 4);
                        if (((b | 0x200000u) >> 11) == 0x1ae7e1) return (int)target;
                        if (b == 0xd65f03c0) break;
                    }
                    break;
                }
            }
        }
    }
    return -1;
}

static int ResolveEdgeInfoVtableSlot(const uintptr_t *v, unsigned count) {
    if (!v || !Readable((uintptr_t)v, count * 8)) return -1;
    for (unsigned slot = 0; slot < count; ++slot) {
        uintptr_t f = LGEStripCode(v[slot]);
        if (!Executable(f, 4)) continue;
        unsigned flags = 0;
        for (unsigned i = 0; i < 80 && Executable(f + i * 4, 4); ++i) {
            uint32_t w = ReadWord(f + i * 4);
            if (w == 0xaa0503f7) flags |= 1;
            if (w == 0xaa0603f4) flags |= 2;
            if (w == 0x2d0002e1) flags |= 4;
            if (w == 0x39000288) flags |= 8;
            if (w == 0xd65f0fff || w == 0xd65f03c0) break;
        }
        if (flags == 15) return (int)slot;
    }
    return -1;
}
} // namespace

uintptr_t LGEStripCode(uintptr_t ptr) {
#if __has_feature(ptrauth_calls)
    return ptr ? (uintptr_t)ptrauth_strip((void *)ptr, ptrauth_key_asia) : 0;
#else
    return ptr;
#endif
}

uintptr_t LGEStripData(uintptr_t ptr) {
#if __has_feature(ptrauth_calls)
    return ptr ? (uintptr_t)ptrauth_strip((void *)ptr, ptrauth_key_asda) : 0;
#else
    return ptr;
#endif
}

void *LGEMakeCallable(uintptr_t ptr) {
    ptr = LGEStripCode(ptr);
#if __has_feature(ptrauth_calls)
    return ptr ? ptrauth_sign_unauthenticated((void *)ptr, ptrauth_key_asia, 0) : nullptr;
#else
    return (void *)ptr;
#endif
}

const char *LGEResolverLastError(void) {
    return gLastError;
}

bool LGEResolverInit(void) {
    if (gInitialized) return true;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "QuartzCore")) continue;
        const auto *h = (const mach_header_64 *)_dyld_get_image_header(i);
        if (!h || h->magic != MH_MAGIC_64) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        uintptr_t p = (uintptr_t)(h + 1), end = p + h->sizeofcmds;
        gRangeCount = 0;
        gText = gTextEnd = 0;
        for (uint32_t c = 0; c < h->ncmds && p + sizeof(load_command) <= end; ++c) {
            const auto *lc = (const load_command *)p;
            if (lc->cmdsize < sizeof(load_command) || lc->cmdsize > end - p)
                return Fail("invalid QuartzCore load command");
            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(segment_command_64)) {
                const auto *s = (const segment_command_64 *)p;
                if (s->vmsize && s->initprot) {
                    if (gRangeCount == 32) return Fail("too many QuartzCore segments");
                    uintptr_t a = s->vmaddr + slide;
                    if (s->vmsize > UINTPTR_MAX - a) return Fail("QuartzCore segment overflow");
                    gRanges[gRangeCount++] = {a, a + (uintptr_t)s->vmsize, s->initprot};
                    if (strncmp(s->segname, "__TEXT", 16) == 0) {
                        gText = a;
                        gTextEnd = a + (uintptr_t)s->vmsize;
                    }
                }
            }
            p += lc->cmdsize;
        }
        if (!gText || gTextEnd <= gText || !Readable(gText, gTextEnd - gText))
            return Fail("QuartzCore __TEXT unavailable");
        gInitialized = true;
        gLastError = "none";
        return true;
    }
    return Fail("QuartzCore image not loaded");
}

bool LGEResolveSymbols(LGEResolvedSymbols *out, unsigned osMajor) {
    if (!out) return Fail("null resolution output");
    memset(out, 0, sizeof(*out));
    out->renderSlot = -1;
    out->edgeInfoSlot = -1;
    out->commandBufferOffset = -1;
    if (!LGEResolverInit()) return false;

    uintptr_t atom = ResolveInternAtom();
    ScanGaussianCluster();
    uintptr_t stop = ResolveStopEncoders();
    if (!atom || !gAddFilter || !stop || !gGaussianDesc || !gFilterTableSlot) return false;

    uintptr_t vtableAddr = LGEStripData(ReadPtr(gGaussianDesc));
    if (!vtableAddr || !Readable(vtableAddr, 22 * 8)) return Fail("Gaussian vtable unreadable");
    out->gaussianVtable = (const uintptr_t *)vtableAddr;

    // Coexistence-safe: tolerate edgeInfoSlot == -1 when another tweak hooked edgeInfo first.
    out->edgeInfoSlot = ResolveEdgeInfoVtableSlot(out->gaussianVtable, 22);
    out->renderSlot = ResolveRenderVtableSlot(out->gaussianVtable, 22);
    if (out->renderSlot < 0 && osMajor < 15 && out->edgeInfoSlot > 2 &&
        Executable(LGEStripCode(out->gaussianVtable[out->edgeInfoSlot - 3]), 4)) {
        out->renderSlot = out->edgeInfoSlot - 3;
    }
    if (out->renderSlot < 0 || out->renderSlot >= 22 ||
        (out->edgeInfoSlot >= 0 && out->renderSlot == out->edgeInfoSlot)) {
        return Fail("invalid Gaussian render vtable slot");
    }

    out->internAtom = (LGEInternAtomFn)LGEMakeCallable(atom);
    out->addFilter = (LGEAddFilterFn)LGEMakeCallable(gAddFilter);
    out->stopEncoders = (LGEStopEncodersFn)LGEMakeCallable(stop);
    out->gaussianDescriptor = (const void *)gGaussianDesc;
    out->filterTableSlot = (const uintptr_t *)gFilterTableSlot;
    out->commandBufferOffset = ResolveMetalCmdBufOffset();
    if (out->commandBufferOffset < 0) return false;

    gLastError = "none";
    return true;
}
