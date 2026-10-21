#ifndef DOOT_CAPTURE_BUFFER_H
#define DOOT_CAPTURE_BUFFER_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

/* Real-time safe bridge between a Core Audio IOProc and a normal worker thread.
   The IOProc copies mono Float32 audio into a preallocated bounded ring; the worker
   drains it. When the ring is full the oldest ready chunk is dropped and counted. */

enum { DOOT_CAPTURE_CHUNK_FRAMES = 4096 };

typedef struct DootCaptureBuffer DootCaptureBuffer;

/* Allocates and pre-touches the ring. Returns NULL on allocation failure. */
DootCaptureBuffer *doot_capture_buffer_create(void);

/* Frees the ring. Stop the IOProc (AudioDeviceStop + destroy IOProcID) first. */
void doot_capture_buffer_destroy(DootCaptureBuffer *buffer);

/* Registers the C callback without a Swift closure or Swift function-pointer conversion. */
OSStatus doot_capture_buffer_register(DootCaptureBuffer *buffer, AudioObjectID device,
                                      AudioDeviceIOProcID *io_proc);

/* Copies the oldest ready chunk (at most DOOT_CAPTURE_CHUNK_FRAMES frames) and returns
   its frame count, or 0 when empty. Returns 0 without dequeuing if capacity is smaller
   than DOOT_CAPTURE_CHUNK_FRAMES. host_time is the callback's mHostTime (0 if invalid);
   frame_offset is the chunk's first frame within that callback. Both may be NULL. */
uint32_t doot_capture_buffer_read(DootCaptureBuffer *buffer, float *destination, uint32_t capacity,
                                  uint64_t *host_time, uint32_t *frame_offset);

/* Frames lost to overflow (evicted oldest chunks plus rare dropped incoming chunks). */
uint64_t doot_capture_buffer_dropped_frames(const DootCaptureBuffer *buffer);

/* Number of IOProc invocations, including invalid ones. */
uint64_t doot_capture_buffer_callback_count(const DootCaptureBuffer *buffer);

/* Sticky flag: set once a callback delivered anything other than one mono Float32 buffer. */
bool doot_capture_buffer_invalid_format(const DootCaptureBuffer *buffer);

/* AudioDeviceIOProc. Pass the DootCaptureBuffer as inClientData. Single producer only:
   Core Audio serializes calls to one IOProc. Never allocates, locks, logs, or blocks. */
OSStatus doot_capture_callback(AudioObjectID inDevice, const AudioTimeStamp *inNow,
                               const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                               AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
                               void *inClientData);

#endif
