#include "PondsideMixKernel.h"
#include <string.h>

void pmk_add(float *dst, long dstCount, const float *src, long srcCount, long first) {
    long i = first < 0 ? -first : 0;
    long n = srcCount;
    if (first + n > dstCount) n = dstCount - first;
    for (; i < n; i++) dst[first + i] += src[i];
}

uint64_t pmk_hash(const float *samples, long count, uint64_t seed) {
    uint64_t h = seed ^ (uint64_t)count;
    const uint32_t *p = (const uint32_t *)samples;
    for (long i = 0; i < count; i++) {
        h = (h ^ p[i]) * 0x100000001B3ULL;
        h ^= h >> 29;
    }
    return h;
}

long pmk_segments(const float *samples, long count, long chunk, long *out, long capacity) {
    long pairs = 0, open = -1;
    for (long i = 0; i < count; i += chunk) {
        long e = i + chunk < count ? i + chunk : count;
        int silent = 1;
        for (long j = i; j < e; j++) if (samples[j] != 0) { silent = 0; break; }
        if (silent) {
            if (open >= 0) {
                if (pairs >= capacity) return -1;
                out[2 * pairs] = open; out[2 * pairs + 1] = i; pairs++; open = -1;
            }
        } else if (open < 0) open = i;
    }
    if (open >= 0) {
        if (pairs >= capacity) return -1;
        out[2 * pairs] = open; out[2 * pairs + 1] = count; pairs++;
    }
    return pairs;
}

void pmk_int24(const float *samples, long count, uint8_t *out) {
    for (long k = 0; k < count; k++) {
        double v = samples[k];
        if (v > 1) v = 1; else if (v < -1) v = -1;
        double scaled = v * 8388607.0;
        int32_t x = (int32_t)(scaled < 0 ? scaled - 0.5 : scaled + 0.5);
        out[3 * k] = (uint8_t)(x & 0xFF);
        out[3 * k + 1] = (uint8_t)((x >> 8) & 0xFF);
        out[3 * k + 2] = (uint8_t)((x >> 16) & 0xFF);
    }
}

void pmk_interleave(float *out, const float *samples, long frames, int channels, int channel) {
    for (long i = 0; i < frames; i++) out[i * channels + channel] = samples[i];
}
