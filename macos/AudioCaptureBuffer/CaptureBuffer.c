#include "CaptureBuffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* Bounded queue after Vyukov's sequence-number design. Each slot's seq says who may touch it:
   seq == pos means free for the producer at pos; seq == pos + 1 means ready for the dequeuer
   at pos. Dequeuers (worker read, or producer evicting the oldest) claim a position by CAS on
   dequeue_pos, so exactly one party owns a slot's payload at any time. */

enum { SLOT_COUNT = 64, SLOT_MASK = SLOT_COUNT - 1 };
/* Producer re-checks of a full slot before dropping the incoming chunk. */
enum { PRODUCER_ATTEMPTS = 2 };

_Static_assert((SLOT_COUNT & SLOT_MASK) == 0, "SLOT_COUNT must be a power of two");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free on the IO thread");
_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2, "flag atomics must be lock-free on the IO thread");
_Static_assert(__builtin_types_compatible_p(__typeof__(&doot_capture_callback), AudioDeviceIOProc),
               "doot_capture_callback must match AudioDeviceIOProc");

typedef struct {
    _Atomic uint64_t seq;
    uint64_t host_time;
    uint32_t frames;
    uint32_t frame_offset;
    float samples[DOOT_CAPTURE_CHUNK_FRAMES];
} Slot;

struct DootCaptureBuffer {
    _Atomic uint64_t enqueue_pos; /* producer only; atomic so a HAL thread switch stays race-free */
    _Atomic uint64_t dequeue_pos;
    _Atomic uint64_t dropped_frames;
    _Atomic uint64_t callback_count;
    _Atomic bool invalid_format;
    Slot slots[SLOT_COUNT];
};

/* Volatile page writes prevent the compiler from removing the pre-touch after zero allocation. */
DootCaptureBuffer *doot_capture_buffer_create(void) {
    DootCaptureBuffer *buffer = malloc(sizeof *buffer);
    if (!buffer) return NULL;
    memset(buffer, 0, sizeof *buffer);
    volatile unsigned char *pages = (volatile unsigned char *)buffer;
    for (size_t offset = 0; offset < sizeof *buffer; offset += 4096) pages[offset] = 0;
    pages[sizeof *buffer - 1] = 0;
    atomic_init(&buffer->enqueue_pos, 0);
    atomic_init(&buffer->dequeue_pos, 0);
    atomic_init(&buffer->dropped_frames, 0);
    atomic_init(&buffer->callback_count, 0);
    atomic_init(&buffer->invalid_format, false);
    for (uint64_t i = 0; i < SLOT_COUNT; i++) atomic_init(&buffer->slots[i].seq, i);
    return buffer;
}

void doot_capture_buffer_destroy(DootCaptureBuffer *buffer) { free(buffer); }

OSStatus doot_capture_buffer_register(DootCaptureBuffer *buffer, AudioObjectID device,
                                      AudioDeviceIOProcID *io_proc) {
    return AudioDeviceCreateIOProcID(device, doot_capture_callback, buffer, io_proc);
}

/* Producer: writes one chunk at enqueue_pos, evicting the oldest ready chunk when full.
   Rare fallback: if the worker already claimed that oldest slot and is still copying it,
   the producer cannot reuse the slot without waiting, so it drops the incoming chunk instead
   and counts its frames. This keeps the IO thread wait-free at the cost of one fresh chunk. */
static void push_chunk(DootCaptureBuffer *buffer, const float *source, uint32_t frames, uint64_t host_time,
                       uint32_t frame_offset) {
    uint64_t pos = atomic_load_explicit(&buffer->enqueue_pos, memory_order_relaxed);
    Slot *slot = &buffer->slots[pos & SLOT_MASK];
    for (int attempt = 0;; attempt++) {
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        if (seq == pos) break; /* free */
        /* Otherwise seq == pos - SLOT_COUNT + 1: the slot holds the oldest ready chunk. */
        uint64_t oldest = pos - SLOT_COUNT;
        if (atomic_compare_exchange_strong_explicit(&buffer->dequeue_pos, &oldest, oldest + 1,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&buffer->dropped_frames, slot->frames, memory_order_relaxed);
            break;
        }
        if (attempt + 1 >= PRODUCER_ATTEMPTS) {
            atomic_fetch_add_explicit(&buffer->dropped_frames, frames, memory_order_relaxed);
            return;
        }
    }
    memcpy(slot->samples, source, (size_t)frames * sizeof(float));
    slot->frames = frames;
    slot->frame_offset = frame_offset;
    slot->host_time = host_time;
    atomic_store_explicit(&slot->seq, pos + 1, memory_order_release);
    atomic_store_explicit(&buffer->enqueue_pos, pos + 1, memory_order_relaxed);
}

/* Validates one mono Float32 buffer, then splits it into DOOT_CAPTURE_CHUNK_FRAMES chunks. */
OSStatus doot_capture_callback(AudioObjectID inDevice, const AudioTimeStamp *inNow,
                               const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                               AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
                               void *inClientData) {
    (void)inDevice, (void)inNow, (void)outOutputData, (void)inOutputTime;
    DootCaptureBuffer *buffer = inClientData;
    if (!buffer) return noErr;
    atomic_fetch_add_explicit(&buffer->callback_count, 1, memory_order_relaxed);

    /* A device can deliver no input during startup or a route transition. */
    if (!inInputData || inInputData->mNumberBuffers == 0) return noErr;

    const AudioBuffer *audio = inInputData->mNumberBuffers == 1 ? &inInputData->mBuffers[0] : NULL;
    if (!audio || audio->mNumberChannels != 1 || audio->mDataByteSize % sizeof(float) != 0 ||
        (audio->mDataByteSize > 0 && !audio->mData) || (uintptr_t)audio->mData % _Alignof(float) != 0) {
        atomic_store_explicit(&buffer->invalid_format, true, memory_order_relaxed);
        return noErr;
    }

    uint64_t host_time =
        inInputTime && (inInputTime->mFlags & kAudioTimeStampHostTimeValid) ? inInputTime->mHostTime : 0;
    const float *samples = audio->mData;
    uint32_t total = audio->mDataByteSize / sizeof(float);
    for (uint32_t offset = 0; offset < total; offset += DOOT_CAPTURE_CHUNK_FRAMES) {
        uint32_t frames = total - offset < DOOT_CAPTURE_CHUNK_FRAMES ? total - offset : DOOT_CAPTURE_CHUNK_FRAMES;
        push_chunk(buffer, samples + offset, frames, host_time, offset);
    }
    return noErr;
}

/* Worker: claims dequeue_pos by CAS (racing only producer eviction), copies, then frees the slot. */
uint32_t doot_capture_buffer_read(DootCaptureBuffer *buffer, float *destination, uint32_t capacity,
                                  uint64_t *host_time, uint32_t *frame_offset) {
    if (!buffer || !destination || capacity < DOOT_CAPTURE_CHUNK_FRAMES) return 0;
    uint64_t pos = atomic_load_explicit(&buffer->dequeue_pos, memory_order_relaxed);
    Slot *slot;
    for (;;) {
        slot = &buffer->slots[pos & SLOT_MASK];
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        int64_t diff = (int64_t)(seq - (pos + 1));
        if (diff < 0) return 0; /* empty */
        if (diff > 0) {         /* stale position: producer evicted past it */
            pos = atomic_load_explicit(&buffer->dequeue_pos, memory_order_relaxed);
            continue;
        }
        /* On failure the CAS reloads pos; loop and re-check that slot. */
        if (atomic_compare_exchange_weak_explicit(&buffer->dequeue_pos, &pos, pos + 1, memory_order_acq_rel,
                                                  memory_order_relaxed))
            break;
    }
    uint32_t frames = slot->frames;
    memcpy(destination, slot->samples, (size_t)frames * sizeof(float));
    if (host_time) *host_time = slot->host_time;
    if (frame_offset) *frame_offset = slot->frame_offset;
    atomic_store_explicit(&slot->seq, pos + SLOT_COUNT, memory_order_release);
    return frames;
}

uint64_t doot_capture_buffer_dropped_frames(const DootCaptureBuffer *buffer) {
    return buffer ? atomic_load_explicit(&buffer->dropped_frames, memory_order_relaxed) : 0;
}

uint64_t doot_capture_buffer_callback_count(const DootCaptureBuffer *buffer) {
    return buffer ? atomic_load_explicit(&buffer->callback_count, memory_order_relaxed) : 0;
}

bool doot_capture_buffer_invalid_format(const DootCaptureBuffer *buffer) {
    return buffer ? atomic_load_explicit(&buffer->invalid_format, memory_order_relaxed) : false;
}
