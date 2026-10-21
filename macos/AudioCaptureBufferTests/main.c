/* Standalone tests for CaptureBuffer. Build and run:
   xcrun clang -std=c11 -Wall -Wextra -Werror -O2 -framework CoreAudio \
     macos/AudioCaptureBuffer/CaptureBuffer.c macos/AudioCaptureBufferTests/main.c \
     -o /tmp/doot-capture-tests && /tmp/doot-capture-tests
   Add -fsanitize=thread to check the stress test for data races. */

#include "../AudioCaptureBuffer/CaptureBuffer.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(cond)                                                                 \
    do {                                                                            \
        if (!(cond)) {                                                              \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
            exit(1);                                                                \
        }                                                                           \
    } while (0)

enum { SLOTS = 64, BIG = 3 * DOOT_CAPTURE_CHUNK_FRAMES };

/* Sample value for absolute frame index i; exact in Float32 below 2^24. */
static float sample_at(uint64_t i) { return (float)(i & 0xFFFFFF); }

/* Calls the IOProc with one mono buffer whose samples encode their absolute frame index. */
static void deliver(DootCaptureBuffer *buffer, float *storage, uint64_t first_frame, uint32_t frames,
                    uint64_t host_time) {
    for (uint32_t i = 0; i < frames; i++) storage[i] = sample_at(first_frame + i);
    AudioBufferList list = {.mNumberBuffers = 1};
    list.mBuffers[0] = (AudioBuffer){.mNumberChannels = 1, .mDataByteSize = frames * sizeof(float), .mData = storage};
    AudioTimeStamp time = {.mHostTime = host_time, .mFlags = kAudioTimeStampHostTimeValid};
    CHECK(doot_capture_callback(0, NULL, &list, &time, NULL, NULL, buffer) == noErr);
}

/* Reads one chunk and checks frames, timing, and payload starting at first_frame. */
static void expect_chunk(DootCaptureBuffer *buffer, uint32_t frames, uint64_t host_time, uint32_t offset,
                         uint64_t first_frame) {
    static float out[DOOT_CAPTURE_CHUNK_FRAMES];
    uint64_t got_time = 0;
    uint32_t got_offset = 99;
    CHECK(doot_capture_buffer_read(buffer, out, DOOT_CAPTURE_CHUNK_FRAMES, &got_time, &got_offset) == frames);
    CHECK(got_time == host_time);
    CHECK(got_offset == offset);
    for (uint32_t i = 0; i < frames; i++) CHECK(out[i] == sample_at(first_frame + i));
}

static void expect_empty(DootCaptureBuffer *buffer) {
    static float out[DOOT_CAPTURE_CHUNK_FRAMES];
    CHECK(doot_capture_buffer_read(buffer, out, DOOT_CAPTURE_CHUNK_FRAMES, NULL, NULL) == 0);
}

static void test_fifo(void) {
    static float storage[BIG];
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    CHECK(buffer);
    expect_empty(buffer);
    deliver(buffer, storage, 0, 100, 1000);
    deliver(buffer, storage, 100, 200, 2000);
    deliver(buffer, storage, 300, DOOT_CAPTURE_CHUNK_FRAMES, 3000);
    expect_chunk(buffer, 100, 1000, 0, 0);
    expect_chunk(buffer, 200, 2000, 0, 100);
    expect_chunk(buffer, DOOT_CAPTURE_CHUNK_FRAMES, 3000, 0, 300);
    expect_empty(buffer);
    CHECK(doot_capture_buffer_callback_count(buffer) == 3);
    CHECK(doot_capture_buffer_dropped_frames(buffer) == 0);
    CHECK(!doot_capture_buffer_invalid_format(buffer));
    doot_capture_buffer_destroy(buffer);
}

static void test_split(void) {
    static float storage[BIG];
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    deliver(buffer, storage, 0, 10000, 77);
    expect_chunk(buffer, 4096, 77, 0, 0);
    expect_chunk(buffer, 4096, 77, 4096, 4096);
    expect_chunk(buffer, 10000 - 8192, 77, 8192, 8192);
    expect_empty(buffer);
    CHECK(doot_capture_buffer_callback_count(buffer) == 1);
    doot_capture_buffer_destroy(buffer);
}

/* Without a reader, SLOTS + 5 callbacks evict the 5 oldest; the freshest SLOTS remain in order. */
static void test_overflow_keeps_freshest(void) {
    static float storage[BIG];
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    for (uint64_t i = 0; i < SLOTS + 5; i++) deliver(buffer, storage, i * 100, 100, i);
    CHECK(doot_capture_buffer_dropped_frames(buffer) == 5 * 100);
    for (uint64_t i = 5; i < SLOTS + 5; i++) expect_chunk(buffer, 100, i, 0, i * 100);
    expect_empty(buffer);
    /* Ring keeps working after wrap and overflow. */
    deliver(buffer, storage, 999, 10, 5);
    expect_chunk(buffer, 10, 5, 0, 999);
    doot_capture_buffer_destroy(buffer);
}

/* Each malformed input sets the sticky flag and queues nothing. */
static void expect_invalid(const AudioBufferList *list) {
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    CHECK(doot_capture_callback(0, NULL, list, NULL, NULL, NULL, buffer) == noErr);
    CHECK(doot_capture_buffer_invalid_format(buffer));
    CHECK(doot_capture_buffer_callback_count(buffer) == 1);
    expect_empty(buffer);
    doot_capture_buffer_destroy(buffer);
}

static void test_invalid_format(void) {
    static float storage[16];

    struct {
        AudioBufferList list;
        AudioBuffer extra;
    } two = {.list = {.mNumberBuffers = 2}};
    two.list.mBuffers[0] = (AudioBuffer){1, 8 * sizeof(float), storage};
    two.extra = (AudioBuffer){1, 8 * sizeof(float), storage + 8};
    expect_invalid(&two.list);

    AudioBufferList list = {.mNumberBuffers = 0};
    DootCaptureBuffer *empty = doot_capture_buffer_create();
    CHECK(doot_capture_callback(0, NULL, NULL, NULL, NULL, NULL, empty) == noErr);
    CHECK(doot_capture_callback(0, NULL, &list, NULL, NULL, NULL, empty) == noErr);
    CHECK(!doot_capture_buffer_invalid_format(empty));
    expect_empty(empty);
    doot_capture_buffer_destroy(empty);

    list.mNumberBuffers = 1;
    list.mBuffers[0] = (AudioBuffer){2, 8 * sizeof(float), storage}; /* stereo */
    expect_invalid(&list);
    list.mBuffers[0] = (AudioBuffer){1, 8 * sizeof(float) + 2, storage}; /* partial sample */
    expect_invalid(&list);
    list.mBuffers[0] = (AudioBuffer){1, 4 * sizeof(float), (char *)storage + 1}; /* misaligned pointer */
    expect_invalid(&list);
    list.mBuffers[0] = (AudioBuffer){1, 8 * sizeof(float), NULL}; /* missing data */
    expect_invalid(&list);

    /* Empty mono buffer is valid and queues nothing; missing host time reads back as 0. */
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    list.mBuffers[0] = (AudioBuffer){1, 0, NULL};
    CHECK(doot_capture_callback(0, NULL, &list, NULL, NULL, NULL, buffer) == noErr);
    list.mBuffers[0] = (AudioBuffer){1, 4 * sizeof(float), storage};
    CHECK(doot_capture_callback(0, NULL, &list, NULL, NULL, NULL, buffer) == noErr);
    CHECK(!doot_capture_buffer_invalid_format(buffer));
    uint64_t host_time = 42;
    float out[DOOT_CAPTURE_CHUNK_FRAMES];
    CHECK(doot_capture_buffer_read(buffer, out, DOOT_CAPTURE_CHUNK_FRAMES, &host_time, NULL) == 4);
    CHECK(host_time == 0);
    /* NULL client data is ignored. */
    CHECK(doot_capture_callback(0, NULL, &list, NULL, NULL, NULL, NULL) == noErr);
    doot_capture_buffer_destroy(buffer);
}

/* Small capacity is refused without dequeuing; a full chunk never writes past capacity. */
static void test_capacity(void) {
    static float storage[BIG];
    static float out[DOOT_CAPTURE_CHUNK_FRAMES + 16];
    DootCaptureBuffer *buffer = doot_capture_buffer_create();
    deliver(buffer, storage, 0, BIG, 1);
    CHECK(doot_capture_buffer_read(buffer, out, DOOT_CAPTURE_CHUNK_FRAMES - 1, NULL, NULL) == 0);
    CHECK(doot_capture_buffer_read(buffer, NULL, DOOT_CAPTURE_CHUNK_FRAMES, NULL, NULL) == 0);
    CHECK(doot_capture_buffer_read(NULL, out, DOOT_CAPTURE_CHUNK_FRAMES, NULL, NULL) == 0);
    for (int i = 0; i < 16; i++) out[DOOT_CAPTURE_CHUNK_FRAMES + i] = -1.0f;
    CHECK(doot_capture_buffer_read(buffer, out, DOOT_CAPTURE_CHUNK_FRAMES, NULL, NULL) == DOOT_CAPTURE_CHUNK_FRAMES);
    for (int i = 0; i < 16; i++) CHECK(out[DOOT_CAPTURE_CHUNK_FRAMES + i] == -1.0f);
    CHECK(out[0] == sample_at(0)); /* the refused reads did not consume the first chunk */
    doot_capture_buffer_destroy(buffer);
}

typedef struct {
    DootCaptureBuffer *buffer;
    uint64_t produced;
    atomic_bool done;
} Stress;

/* Producer: varied callback sizes (some split) with mHostTime = first frame index. */
static void *stress_producer(void *arg) {
    Stress *stress = arg;
    static float storage[BIG];
    uint64_t frame = 0;
    for (uint32_t i = 0; i < 200000; i++) {
        uint32_t frames = 1 + (i * 2654435761u) % (BIG - 1);
        deliver(stress->buffer, storage, frame, frames, frame);
        frame += frames;
    }
    stress->produced = frame;
    atomic_store(&stress->done, true);
    return NULL;
}

/* Consumer races the producer (overflow happens), checks order, payload, and frame accounting. */
static void test_stress(void) {
    Stress stress = {.buffer = doot_capture_buffer_create()};
    atomic_init(&stress.done, false);
    pthread_t producer;
    CHECK(pthread_create(&producer, NULL, stress_producer, &stress) == 0);

    static float out[DOOT_CAPTURE_CHUNK_FRAMES];
    uint64_t delivered = 0, next_min = 0, reads = 0;
    for (;;) {
        bool done = atomic_load(&stress.done);
        uint64_t host_time;
        uint32_t offset;
        uint32_t frames = doot_capture_buffer_read(stress.buffer, out, DOOT_CAPTURE_CHUNK_FRAMES, &host_time, &offset);
        if (frames == 0) {
            if (done) break;
            continue;
        }
        uint64_t first = host_time + offset;
        CHECK(first >= next_min); /* strictly increasing, never repeated */
        for (uint32_t i = 0; i < frames; i++) CHECK(out[i] == sample_at(first + i));
        next_min = first + frames;
        delivered += frames;
        reads++;
    }
    CHECK(pthread_join(producer, NULL) == 0);
    uint64_t dropped = doot_capture_buffer_dropped_frames(stress.buffer);
    CHECK(delivered + dropped == stress.produced);
    CHECK(doot_capture_buffer_callback_count(stress.buffer) == 200000);
    printf("stress: produced=%llu delivered=%llu dropped=%llu reads=%llu\n", (unsigned long long)stress.produced,
           (unsigned long long)delivered, (unsigned long long)dropped, (unsigned long long)reads);
    doot_capture_buffer_destroy(stress.buffer);
}

int main(void) {
    test_fifo();
    test_split();
    test_overflow_keeps_freshest();
    test_invalid_format();
    test_capacity();
    test_stress();
    puts("all capture buffer tests passed");
    return 0;
}
