// The memory the driver and the app share, and the code both sides must agree on.
// Not part of the Swift-facing API: include it from C only.
#ifndef AUDIALIS_SHARED_H
#define AUDIALIS_SHARED_H

#include "AudialisCore.h"
#ifndef __swift__
#include <stdatomic.h>

#define AUD_MAGIC 0x41554449u               // 'AUDI'
#define AUD_RING_FRAMES 65536u              // power of two
#define AUD_CLOCK_PERIOD 16384u             // frames between zero time stamps

typedef struct {
    _Atomic uint32_t generation;            // 0 = never used
    _Atomic int32_t pid;
    _Atomic uint32_t heard;
    _Atomic float gain;                     // written by the app
    char bundleID[AUD_ID_LENGTH];
} AudClientSlot;

typedef struct {
    char bundleID[AUD_ID_LENGTH];
    float gain;
} AudHint;

struct AudShared {
    uint32_t magic;
    uint32_t protocol;

    // Driver to app
    _Atomic uint32_t eventSequence;         // futex
    _Atomic uint32_t outputWanted;
    _Atomic uint32_t ioRunning;
    _Atomic uint32_t session;               // changes whenever sample time restarts at 0
    _Atomic uint32_t clockSequence;         // seqlock around the next three
    _Atomic double clockSample;
    _Atomic double clockHost;
    _Atomic double clockTicksPerFrame;

    // App to driver
    _Atomic uint32_t rendererRunning;       // futex
    _Atomic double steeredTicksPerFrame;    // speed the driver's clock should run at
    _Atomic uint32_t hintCount;
    AudHint hints[AUD_MAX_HINTS];

    AudClientSlot clients[AUD_MAX_CLIENTS];
    _Alignas(64) float ring[AUD_RING_FRAMES * 2];
};

/// The virtual device's timeline: `sample` was at host time `host`, advancing by one frame every
/// `ticksPerFrame`. The app steers the speed so it follows the real device exactly, which is what
/// makes playback free of dropouts without resampling.
typedef struct {
    double sample;
    double host;
    double ticksPerFrame;
    double nominalTicksPerFrame;
} AudClock;

double aud_host_ticks_per_second(void);
void aud_clock_start(AudClock *clock, double now, double nominalTicksPerFrame);
void aud_clock_advance(AudClock *clock, double now, double steeredTicksPerFrame);
void aud_clock_publish(const AudClock *clock, AudShared *shared);
bool aud_clock_read(const AudShared *shared, AudClock *out);

void aud_ring_write(AudShared *shared, double sampleTime, const float *stereo, uint32_t frames);
void aud_futex_wake(_Atomic uint32_t *address);
void aud_futex_wait(_Atomic uint32_t *address, uint32_t whileValue, uint64_t timeoutNanoseconds);

/// One buffer of playback, separate from Core Audio so tests can drive it with simulated clocks.
/// `outputHost` is when the first frame leaves the device, `rateScalar` the device's measured speed.
void aud_renderer_configure(AudRenderer *renderer, double sampleRate, double delayFrames);
void aud_renderer_render(AudRenderer *renderer, double outputHost, double rateScalar,
                         float *stereo, uint32_t frames);

#endif
#endif
