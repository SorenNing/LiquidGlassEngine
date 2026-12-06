#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <vector>

namespace LGESdfGenerator {

// Encode signed distance (negative = inside shape, positive = outside shape) into R8Unorm [0..255].
// Encoding: normalized = clamp(0.5 - sd / (2.0 * spreadPx), 0.0, 1.0)
//   sd == 0          -> ~0.50 (128)
//   sd <= -spreadPx  ->  1.00 (255) deep inside
//   sd >= +spreadPx  ->  0.00 (0)   far outside (GPU early-out threshold!)
// Decoding in Metal shader:
//   sd = (0.5 - sampleR) * (2.0 * spreadPx)

inline uint64_t fnv1a64(const uint8_t *data, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)data[i];
        h *= 1099511628211ULL;
    }
    return h;
}

inline void edt1d(const float *input, float *output, int count, int *v, float *z) {
    constexpr float kInf = 1e20f;
    int k = 0;
    v[0] = 0;
    z[0] = -kInf;
    z[1] = +kInf;
    for (int q = 1; q < count; ++q) {
        float s = 0.0f;
        while (true) {
            int p = v[k];
            if (input[q] >= kInf * 0.5f) {
                s = +kInf;
                break;
            }
            if (input[p] >= kInf * 0.5f) {
                if (k == 0) {
                    v[0] = q;
                    z[0] = -kInf;
                    z[1] = +kInf;
                    s = +kInf;
                    break;
                }
                --k;
                continue;
            }
            s = ((input[q] + float(q * q)) - (input[p] + float(p * p))) / float(2 * (q - p));
            if (s <= z[k]) {
                --k;
                if (k < 0) {
                    k = 0;
                    v[0] = q;
                    z[0] = -kInf;
                    z[1] = +kInf;
                    s = +kInf;
                    break;
                }
            } else {
                ++k;
                v[k] = q;
                z[k] = s;
                z[k + 1] = +kInf;
                break;
            }
        }
    }
    int idx = 0;
    for (int q = 0; q < count; ++q) {
        while (z[idx + 1] < float(q)) ++idx;
        int p = v[idx];
        float d = float(q - p);
        output[q] = (input[p] >= kInf * 0.5f) ? kInf : (d * d + input[p]);
    }
}

inline void distanceField2d(const uint8_t *alphaMask, int w, int h, bool toForeground, std::vector<float> &field) {
    constexpr float kInf = 1e20f;
    const int span = std::max(w, h);
    field.assign(size_t(w) * size_t(h), kInf);
    std::vector<float> in(span), out(span), z(span + 2);
    std::vector<int> v(span);

    for (int y = 0; y < h; ++y) {
        const uint8_t *row = alphaMask + y * w;
        for (int x = 0; x < w; ++x) {
            const float a = row[x] * (1.0f / 255.0f);
            const float cov = toForeground ? a : (1.0f - a);
            if (cov >= 1.0f) {
                in[x] = 0.0f;
            } else if (cov <= 0.0f) {
                in[x] = kInf;
            } else {
                const float rem = std::max(0.0f, 0.5f - cov);
                in[x] = rem * rem;
            }
        }
        edt1d(in.data(), field.data() + y * w, w, v.data(), z.data());
    }
    for (int x = 0; x < w; ++x) {
        for (int y = 0; y < h; ++y) in[y] = field[y * w + x];
        edt1d(in.data(), out.data(), h, v.data(), z.data());
        for (int y = 0; y < h; ++y) field[y * w + x] = out[y];
    }
}

inline bool generateR8Sdf(const uint8_t *alphaMask, int w, int h, float spreadPx, uint8_t *outSdf) {
    if (!alphaMask || !outSdf || w <= 0 || h <= 0 || !(spreadPx > 0.5f)) return false;
    const size_t n = size_t(w) * size_t(h);
    std::vector<float> outside, inside;
    distanceField2d(alphaMask, w, h, true, outside);
    distanceField2d(alphaMask, w, h, false, inside);

    const float invRange = 1.0f / (2.0f * spreadPx);
    for (size_t i = 0; i < n; ++i) {
        const float dOut = (outside[i] < 1e19f) ? std::sqrt(outside[i]) : spreadPx * 2.0f;
        const float dIn  = (inside[i]  < 1e19f) ? std::sqrt(inside[i])  : spreadPx * 2.0f;
        const float a = alphaMask[i] * (1.0f / 255.0f);
        float sd = dOut - dIn;
        if (a > 0.0f && a < 1.0f) {
            // Sub-pixel edge refinement for smooth anti-aliased contours
            sd = 0.5f - a;
        }
        const float norm = std::clamp(0.5f - sd * invRange, 0.0f, 1.0f);
        outSdf[i] = (uint8_t)std::lround(norm * 255.0f);
    }
    return true;
}

} // namespace LGESdfGenerator
