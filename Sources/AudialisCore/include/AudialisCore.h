// What the app sees: opaque handles and plain functions, so Swift never touches C atomics.
#ifndef AUDIALIS_CORE_H
#define AUDIALIS_CORE_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#define AUD_PROTOCOL 1u
#define AUD_MAX_CLIENTS 256u
#define AUD_MAX_HINTS 256u
#define AUD_ID_LENGTH 128u

/// Custom property on the plug-in object. Set takes a dictionary with any of "path" (shared memory
/// file; publishes the device), "rate", "latency" and "name". Get returns the driver's protocol number.
#define AUD_CONTROL_PROPERTY 0x41756374u     // 'Auct', spelled so Swift can import it
#define AUD_PLUGIN_BUNDLE_ID "com.example.Audialis.driver"
#define AUD_DEVICE_UID "AudialisDevice"

typedef struct AudShared AudShared;
typedef struct AudRenderer AudRenderer;

// MARK: Shared memory, app side

/// Creates the file, readable only by this user and _coreaudiod, and locks it. The kernel drops the
/// lock when the app exits for any reason, which is how the driver learns to remove its device.
/// Returns NULL on failure. `outPath` needs at least 64 bytes.
AudShared *aud_shared_create(char *outPath, size_t pathCapacity, int *outFD);
/// Only unmaps; closing the file descriptor is what tells the driver the app is done.
void aud_shared_destroy(AudShared *shared);

uint32_t aud_event_sequence(const AudShared *shared);
/// Blocks until the event sequence differs from `seen`.
void aud_event_wait(AudShared *shared, uint32_t seen);
/// Bumps the event sequence and wakes the waiter. The driver calls it; the app only to end its thread.
void aud_event_post(AudShared *shared);

/// Some app has started playing (or is about to: the driver is holding its start for the renderer).
bool aud_output_wanted(const AudShared *shared);

typedef struct {
    uint32_t generation;    // changes each time the slot gets a new client
    int32_t pid;
    uint32_t heard;         // counts buffers that were not silent
    char bundleID[AUD_ID_LENGTH];
} AudClientInfo;

/// False when the slot was never used. A slot keeps its data after its client left.
bool aud_client_get(const AudShared *shared, uint32_t slot, AudClientInfo *out);
void aud_client_set_gain(AudShared *shared, uint32_t slot, float gain);

/// Gains to start new clients with, by the bundle ID of the audio process, until the app has
/// worked out which app the process belongs to.
void aud_hints_begin(AudShared *shared);
void aud_hints_add(AudShared *shared, const char *bundleID, float gain);
void aud_hints_end(AudShared *shared);

// MARK: Equalizer

#define AUD_EQ_BANDS 10u
#define AUD_EQ_PEAK 0u
#define AUD_EQ_LOW_SHELF 1u
#define AUD_EQ_HIGH_SHELF 2u

typedef struct {
    uint32_t shape;
    double frequency;       // Hz
    double gain;            // dB
    double q;
} AudEqBand;

/// How much the band raises or lowers `frequency`, in dB. Exactly what the renderer plays.
double aud_eq_band_response(const AudEqBand *band, double sampleRate, double frequency);

// MARK: Renderer: plays the driver's mix on a real device

AudRenderer *aud_renderer_create(AudShared *shared);
void aud_renderer_destroy(AudRenderer *renderer);
/// Output only: input streams of the device are switched off, or the start fails.
OSStatus aud_renderer_start(AudRenderer *renderer, AudioObjectID device, double sampleRate,
                            double delayFrames, uint32_t leftChannel, uint32_t rightChannel);
void aud_renderer_stop(AudRenderer *renderer);
/// Volume applied in software, for devices without a volume of their own.
void aud_renderer_set_gain(AudRenderer *renderer, float gain);
/// Up to AUD_EQ_BANDS filters and a gain in dB, applied to everything this renderer plays. Changes fade
/// in, so this can be called while a band is being dragged. No bands and 0 dB leave the sound untouched.
void aud_renderer_set_equalizer(AudRenderer *renderer, double preamp, const AudEqBand *bands, uint32_t count);
/// Times playback had to jump because it lost the driver's clock.
uint32_t aud_renderer_resyncs(const AudRenderer *renderer);
/// Smoothed distance from the intended delay, in frames.
double aud_renderer_error(const AudRenderer *renderer);

#endif
