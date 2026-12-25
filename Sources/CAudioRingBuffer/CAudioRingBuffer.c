#include "CAudioRingBuffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct CAudioRingBuffer {
    float *buffer;
    size_t capacity;
    size_t mask;
    _Atomic size_t write_index;
    _Atomic size_t read_index;
    _Atomic uint64_t dropped_samples;
};

static size_t next_power_of_two(size_t n) {
    if (n <= 1024) {
        return 1024;
    }
    n--;
    n |= n >> 1;
    n |= n >> 2;
    n |= n >> 4;
    n |= n >> 8;
    n |= n >> 16;
#if SIZE_MAX > UINT32_MAX
    n |= n >> 32;
#endif
    return n + 1;
}

CAudioRingBuffer *ca_ring_buffer_create(size_t min_capacity_samples) {
    size_t cap = next_power_of_two(min_capacity_samples);
    CAudioRingBuffer *rb = (CAudioRingBuffer *)calloc(1, sizeof(CAudioRingBuffer));
    if (!rb) {
        return NULL;
    }
    rb->buffer = (float *)calloc(cap, sizeof(float));
    if (!rb->buffer) {
        free(rb);
        return NULL;
    }
    rb->capacity = cap;
    rb->mask = cap - 1;
    atomic_init(&rb->write_index, 0);
    atomic_init(&rb->read_index, 0);
    atomic_init(&rb->dropped_samples, 0);
    return rb;
}

void ca_ring_buffer_destroy(CAudioRingBuffer *rb) {
    if (!rb) {
        return;
    }
    free(rb->buffer);
    free(rb);
}

void ca_ring_buffer_reset(CAudioRingBuffer *rb) {
    if (!rb) {
        return;
    }
    atomic_store_explicit(&rb->write_index, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->dropped_samples, 0, memory_order_relaxed);
}

size_t ca_ring_buffer_capacity(const CAudioRingBuffer *rb) {
    return rb->capacity;
}

size_t ca_ring_buffer_available_read(const CAudioRingBuffer *rb) {
    size_t w = atomic_load_explicit(&rb->write_index, memory_order_acquire);
    size_t r = atomic_load_explicit(&rb->read_index, memory_order_relaxed);
    return w - r;
}

size_t ca_ring_buffer_available_write(const CAudioRingBuffer *rb) {
    size_t w = atomic_load_explicit(&rb->write_index, memory_order_relaxed);
    size_t r = atomic_load_explicit(&rb->read_index, memory_order_acquire);
    return rb->capacity - (w - r);
}

size_t ca_ring_buffer_write(CAudioRingBuffer *rb, const float *src, size_t sample_count) {
    if (sample_count == 0) {
        return 0;
    }

    size_t w = atomic_load_explicit(&rb->write_index, memory_order_relaxed);
    size_t r = atomic_load_explicit(&rb->read_index, memory_order_acquire);
    size_t free_space = rb->capacity - (w - r);

    size_t to_write = sample_count <= free_space ? sample_count : free_space;
    if (to_write < sample_count) {
        atomic_fetch_add_explicit(&rb->dropped_samples,
                                  (uint64_t)(sample_count - to_write),
                                  memory_order_relaxed);
    }
    if (to_write == 0) {
        return 0;
    }

    size_t start = w & rb->mask;
    size_t first_chunk = rb->capacity - start;
    if (first_chunk > to_write) {
        first_chunk = to_write;
    }

    memcpy(rb->buffer + start, src, first_chunk * sizeof(float));
    size_t second_chunk = to_write - first_chunk;
    if (second_chunk > 0) {
        memcpy(rb->buffer, src + first_chunk, second_chunk * sizeof(float));
    }

    atomic_store_explicit(&rb->write_index, w + to_write, memory_order_release);
    return to_write;
}

size_t ca_ring_buffer_read(CAudioRingBuffer *rb, float *dst, size_t max_samples) {
    if (max_samples == 0) {
        return 0;
    }

    size_t r = atomic_load_explicit(&rb->read_index, memory_order_relaxed);
    size_t w = atomic_load_explicit(&rb->write_index, memory_order_acquire);
    size_t available = w - r;

    size_t to_read = max_samples <= available ? max_samples : available;
    if (to_read == 0) {
        return 0;
    }

    size_t start = r & rb->mask;
    size_t first_chunk = rb->capacity - start;
    if (first_chunk > to_read) {
        first_chunk = to_read;
    }

    memcpy(dst, rb->buffer + start, first_chunk * sizeof(float));
    size_t second_chunk = to_read - first_chunk;
    if (second_chunk > 0) {
        memcpy(dst + first_chunk, rb->buffer, second_chunk * sizeof(float));
    }

    atomic_store_explicit(&rb->read_index, r + to_read, memory_order_release);
    return to_read;
}

uint64_t ca_ring_buffer_dropped_samples(const CAudioRingBuffer *rb) {
    return atomic_load_explicit(&rb->dropped_samples, memory_order_relaxed);
}
