#ifndef DRIVER_HARNESS_H
#define DRIVER_HARNESS_H

#include <AudialisCore.h>
#include <CoreFoundation/CoreFoundation.h>

/// Loads the driver through its CFPlugIn factory, as coreaudiod does. The driver keeps global state,
/// so tests that use it must run one after another.
bool harness_load(void);
OSStatus harness_control(CFDictionaryRef request);
uint32_t harness_device_count(void);
double harness_sample_rate(void);
uint32_t harness_latency(void);
CFStringRef harness_copy_name(void) CF_RETURNS_RETAINED;
/// Every property the driver lists must give the same size when asked for its size and its data.
/// Returns the number of properties checked, or minus the first bad selector.
int64_t harness_check_properties(void);

void harness_add_client(uint32_t clientID, int32_t pid, CFStringRef bundleID);
void harness_remove_client(uint32_t clientID);
double harness_start(uint32_t clientID);        // returns how long the call took, in seconds
void harness_stop(uint32_t clientID);
bool harness_io_running(const AudShared *shared);
/// Runs a constant signal through ProcessOutput and returns the last sample.
float harness_process(uint32_t clientID, float level, uint32_t frames);
float harness_client_gain(const AudShared *shared, uint32_t slot);
void harness_write_mix(double sampleTime, float level, uint32_t frames);
float harness_ring_sample(const AudShared *shared, uint32_t frame);

typedef struct {
    uint32_t badFrames;         // frames that were not the expected continuation of the signal
    uint32_t resyncs;
    double finalError;          // frames
    double worstErrorAfterSettling;
} SimulationResult;

/// Plays `seconds` of a ramp through driver clock, ring and renderer in simulated time. The real
/// device runs `drift` faster than nominal and starts `offsetFrames` out of place.
SimulationResult harness_simulate(double sampleRate, double drift, double offsetFrames, double seconds,
                                  uint32_t clientFrames, uint32_t deviceFrames);

/// Plays `frames` of stereo through a renderer, 512 at a time. Before every buffer, `onBuffer` gets the
/// renderer and the frame it starts at, and can change the equalizer as the app would.
void harness_play(double sampleRate, const float *in, float *out, uint32_t frames,
                  void (^onBuffer)(AudRenderer *renderer, uint32_t frame));

#endif
