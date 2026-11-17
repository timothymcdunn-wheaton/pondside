// The incremental mix's sample loops (IncrementalMix, MixAudio), in C so a
// debug build of Pondside sums minutes of audio as fast as a release one.
#ifndef PONDSIDE_MIX_KERNEL_H
#define PONDSIDE_MIX_KERNEL_H

#include <stdint.h>

/// dst[first + i] += src[i], for the i that land inside dst.
void pmk_add(float *dst, long dstCount, const float *src, long srcCount, long first);

/// A 64-bit hash of the samples' bits (not cryptographic).
uint64_t pmk_hash(const float *samples, long count, uint64_t seed);

/// The runs of `chunk`-sample chunks holding a non-zero sample, as
/// [start, end) pairs in `out` (at most `capacity` pairs). Returns the
/// number of pairs, or -1 when `out` is too small.
long pmk_segments(const float *samples, long count, long chunk, long *out, long capacity);

/// Clipped 24-bit little-endian integers, three bytes per sample.
void pmk_int24(const float *samples, long count, uint8_t *out);

/// out[i * channels + channel] = samples[i].
void pmk_interleave(float *out, const float *samples, long frames, int channels, int channel);

#endif
