#ifndef CAUDIO_RING_BUFFER_H
#define CAUDIO_RING_BUFFER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Wait-free Single-Producer Single-Consumer (SPSC) ring buffer for Float32 audio samples.
/// Designed so the Core Audio HAL real-time IOProc thread NEVER allocates, NEVER blocks,
/// and NEVER takes a mutex while pushing audio frames.
typedef struct CAudioRingBuffer CAudioRingBuffer;

/// Creates a ring buffer whose capacity in Float32 samples is rounded up to the next power of two.
CAudioRingBuffer * _Nullable ca_ring_buffer_create(size_t min_capacity_samples);

/// Destroys the ring buffer and frees its backing memory.
void ca_ring_buffer_destroy(CAudioRingBuffer * _Nullable rb);

/// Resets read/write cursors and drop counter. Call only when neither producer nor consumer is running.
void ca_ring_buffer_reset(CAudioRingBuffer * _Nonnull rb);

/// Total usable capacity in Float32 samples (always a power of two).
size_t ca_ring_buffer_capacity(const CAudioRingBuffer * _Nonnull rb);

/// Number of Float32 samples currently available to read.
size_t ca_ring_buffer_available_read(const CAudioRingBuffer * _Nonnull rb);

/// Number of Float32 samples currently available to write.
size_t ca_ring_buffer_available_write(const CAudioRingBuffer * _Nonnull rb);

/// Wait-free write (called from real-time IOProc thread).
/// Writes as many samples as fit without blocking. Returns the number of samples written.
/// Any overflow increments the dropped-samples counter.
size_t ca_ring_buffer_write(CAudioRingBuffer * _Nonnull rb,
                            const float * _Nonnull src,
                            size_t sample_count);

/// Wait-free read (called from background drain/writer thread).
/// Reads up to `max_samples` into `dst`. Returns the number of samples actually read.
size_t ca_ring_buffer_read(CAudioRingBuffer * _Nonnull rb,
                           float * _Nonnull dst,
                           size_t max_samples);

/// Total number of samples dropped due to buffer overflow since creation or last reset.
uint64_t ca_ring_buffer_dropped_samples(const CAudioRingBuffer * _Nonnull rb);

#ifdef __cplusplus
}
#endif

#endif /* CAUDIO_RING_BUFFER_H */
