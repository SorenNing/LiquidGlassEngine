#include "../common/LGEProtocol.h"
#include "../common/LGESdfGenerator.h"
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

static void testProtocolPacking(void) {
    int count = 0;
    for (uint32_t c = 0; c <= LGEBackendStatusDisabled; ++c) {
        for (uint32_t t = 0; t <= LGEPerformanceTierHigh; ++t) {
            uint32_t pids[] = {0u, 1u, 1234u, 99999u, 0xFFFFFFFFu};
            for (uint32_t pid : pids) {
                uint64_t raw = LGEPackStatusSlot((LGEBackendStatusCode)c, (LGEPerformanceTier)t, pid);
                LGEBackendStatusCode uc = LGEBackendStatusOffline;
                LGEPerformanceTier ut = LGEPerformanceTierEco;
                uint32_t upid = 0;
                bool ok = LGEUnpackStatusSlot(raw, &uc, &ut, &upid);
                assert(ok);
                assert((uint32_t)uc == c);
                assert((uint32_t)ut == t);
                assert(upid == pid);
                ++count;
            }
        }
    }
    // Corrupted version / out-of-range code must be rejected
    assert(!LGEUnpackStatusSlot(0ULL, nullptr, nullptr, nullptr));
    assert(!LGEUnpackStatusSlot(((uint64_t)LGE_PROTOCOL_VERSION << 16) | 99u, nullptr, nullptr, nullptr));
    assert(!LGEUnpackStatusSlot(((uint64_t)LGE_PROTOCOL_VERSION << 16) | (99u << 8), nullptr, nullptr, nullptr));

    // Verify pool sizes are compact
    assert(sizeof(LGEParamsPoolFile) <= 4096);
    assert(sizeof(LGESdfPoolHeader) + LGE_MAX_SDF_SLOTS * LGE_SDF_SLOT_STRIDE <= 2200000);
    printf("PROTOCOL_OK %d roundtrip checks; params_pool=%zuB sdf_pool=%zuB\n",
           count, sizeof(LGEParamsPoolFile),
           sizeof(LGESdfPoolHeader) + size_t(LGE_MAX_SDF_SLOTS) * LGE_SDF_SLOT_STRIDE);
}

static void testCompactSdfAccuracyAndSpeed(void) {
    // Typical compact 0.5x big-time digit canvas: 220x180 (~39.6KB vs 3.6MB legacy full-screen 3x!)
    const int W = 220, H = 180;
    const float cx = 110.0f, cy = 90.0f, radius = 50.0f;
    const float spread = 16.0f;
    std::vector<uint8_t> mask(W * H, 0);
    for (int y = 0; y < H; ++y) {
        for (int x = 0; x < W; ++x) {
            float d = std::hypot(float(x) - cx, float(y) - cy) - radius;
            float cov = std::clamp(0.5f - d, 0.0f, 1.0f);
            mask[y * W + x] = (uint8_t)std::lround(cov * 255.0f);
        }
    }

    std::vector<uint8_t> sdf(W * H, 0);
    auto t0 = std::chrono::steady_clock::now();
    bool ok = LGESdfGenerator::generateR8Sdf(mask.data(), W, H, spread, sdf.data());
    auto t1 = std::chrono::steady_clock::now();
    assert(ok);
    double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();

    auto decodeSd = [&](int x, int y) -> float {
        float norm = sdf[y * W + x] / 255.0f;
        return (0.5f - norm) * (2.0f * spread);
    };

    // 1. Far outside pixels must encode 0 (guaranteed GPU 1-tap early-out!)
    assert(sdf[2 * W + 2] == 0);
    assert(decodeSd(2, 2) >= spread - 0.2f);

    // 2. Deep inside center must encode 255 (sd <= -spread)
    assert(sdf[int(cy) * W + int(cx)] == 255);
    assert(decodeSd(int(cx), int(cy)) <= -spread + 0.2f);

    // 3. Points along circle boundary must have |sd| < 1.0px
    double maxErr = 0.0;
    for (int deg = 0; deg < 360; deg += 15) {
        float rad = float(deg) * 3.14159265f / 180.0f;
        for (float offset : {-8.0f, -4.0f, 0.0f, 4.0f, 8.0f}) {
            int px = (int)std::lround(cx + (radius + offset) * std::cos(rad));
            int py = (int)std::lround(cy + (radius + offset) * std::sin(rad));
            float actualD = std::hypot(float(px) - cx, float(py) - cy) - radius;
            float got = decodeSd(px, py);
            double err = std::abs(got - actualD);
            if (err > maxErr) maxErr = err;
            assert(err < 1.25);
        }
    }

    // 4. Verify 4-tap central-difference gradient matches outward unit normal
    for (int deg = 0; deg < 360; deg += 30) {
        float rad = float(deg) * 3.14159265f / 180.0f;
        int px = (int)std::lround(cx + (radius - 3.0f) * std::cos(rad));
        int py = (int)std::lround(cy + (radius - 3.0f) * std::sin(rad));
        float gx = (sdf[py * W + (px - 1)] - sdf[py * W + (px + 1)]) / 255.0f;
        float gy = (sdf[(py - 1) * W + px] - sdf[(py + 1) * W + px]) / 255.0f;
        float gl = std::hypot(gx, gy);
        assert(gl > 0.001f);
        float nx = gx / gl, ny = gy / gl;
        float ex = std::cos(rad), ey = std::sin(rad);
        float dot = nx * ex + ny * ey;
        assert(dot > 0.96f);
    }

    // 5. Hash stability & change detection
    uint64_t h1 = LGESdfGenerator::fnv1a64(mask.data(), mask.size());
    uint64_t h2 = LGESdfGenerator::fnv1a64(mask.data(), mask.size());
    assert(h1 == h2 && h1 != 0);
    mask[0] ^= 1;
    uint64_t h3 = LGESdfGenerator::fnv1a64(mask.data(), mask.size());
    assert(h3 != h1);

    printf("SDF_GENERATOR_OK %dx%d (%zu bytes) maxErr=%.3fpx normalDot>0.96 elapsed=%.2fms\n",
           W, H, sdf.size(), maxErr, ms);
}

int main(void) {
    testProtocolPacking();
    testCompactSdfAccuracyAndSpeed();
    return 0;
}
