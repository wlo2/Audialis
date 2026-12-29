#include "DriverHarness.h"

#include <AudialisDriver.h>
#include <AudialisShared.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static AudioServerPlugInDriverRef gDriver;

static OSStatus properties_changed(AudioServerPlugInHostRef host, AudioObjectID object, UInt32 count,
                                   const AudioObjectPropertyAddress *addresses) { return noErr; }
static OSStatus copy_storage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef *out) { return -1; }
static OSStatus write_storage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data) { return -1; }
static OSStatus delete_storage(AudioServerPlugInHostRef host, CFStringRef key) { return -1; }
static OSStatus request_change(AudioServerPlugInHostRef host, AudioObjectID device, UInt64 action, void *info) {
    return (*gDriver)->PerformDeviceConfigurationChange(gDriver, device, action, info);
}
static const AudioServerPlugInHostInterface gHostInterface = {
    properties_changed, copy_storage, write_storage, delete_storage, request_change,
};

bool harness_load(void) {
    if (gDriver) return true;
    void *unknown = Audialis_Create(NULL, kAudioServerPlugInTypeUUID);
    if (!unknown) return false;
    void *interface = NULL;
    AudioServerPlugInDriverRef factory = unknown;
    (*factory)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &interface);
    gDriver = interface;
    return gDriver && (*gDriver)->Initialize(gDriver, &gHostInterface) == noErr;
}

static OSStatus get(AudioObjectID object, UInt32 selector, UInt32 scope, void *data, UInt32 size, UInt32 *outSize) {
    AudioObjectPropertyAddress address = {selector, scope, 0};
    return (*gDriver)->GetPropertyData(gDriver, object, 0, &address, 0, NULL, size, outSize, data);
}

OSStatus harness_control(CFDictionaryRef request) {
    AudioObjectPropertyAddress address = {AUD_CONTROL_PROPERTY, kAudioObjectPropertyScopeGlobal, 0};
    return (*gDriver)->SetPropertyData(gDriver, 1, 0, &address, 0, NULL, sizeof(request), &request);
}

uint32_t harness_device_count(void) {
    AudioObjectID devices[8];
    UInt32 size = 0;
    get(1, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, devices, sizeof(devices), &size);
    return size / sizeof(AudioObjectID);
}

double harness_sample_rate(void) {
    Float64 rate = 0;
    UInt32 size;
    get(2, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof(rate), &size);
    return rate;
}

uint32_t harness_latency(void) {
    UInt32 latency = 0, size;
    get(2, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, &latency, sizeof(latency), &size);
    return latency;
}

CFStringRef harness_copy_name(void) {
    CFStringRef name = NULL;
    UInt32 size;
    get(2, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name, sizeof(name), &size);
    return name;
}

int64_t harness_check_properties(void) {
    static const struct { AudioObjectID object; UInt32 selector; } required[] = {
        {1, 'bcls'}, {1, 'clas'}, {1, 'stdv'}, {1, 'lmak'}, {1, 'ownd'}, {1, 'dev#'}, {1, 'rsrc'}, {1, 'cust'},
        {2, 'bcls'}, {2, 'clas'}, {2, 'stdv'}, {2, 'lnam'}, {2, 'lmak'}, {2, 'ownd'}, {2, 'uid '}, {2, 'muid'},
        {2, 'tran'}, {2, 'akin'}, {2, 'clkd'}, {2, 'livn'}, {2, 'goin'}, {2, 'dflt'}, {2, 'sflt'}, {2, 'ltnc'},
        {2, 'stm#'}, {2, 'ctrl'}, {2, 'saft'}, {2, 'nsrt'}, {2, 'nsr#'}, {2, 'hidn'}, {2, 'dch2'}, {2, 'srnd'},
        {2, 'ring'},
        {3, 'bcls'}, {3, 'clas'}, {3, 'stdv'}, {3, 'sact'}, {3, 'sdir'}, {3, 'term'}, {3, 'schn'}, {3, 'ltnc'},
        {3, 'sfmt'}, {3, 'pft '}, {3, 'sfma'}, {3, 'pfta'},
        {4, 'bcls'}, {4, 'clas'}, {4, 'stdv'}, {4, 'cscp'}, {4, 'celm'}, {4, 'lcsv'}, {4, 'lcdv'}, {4, 'lcdr'},
        {4, 'lcsd'}, {4, 'lcds'},
        {5, 'bcls'}, {5, 'clas'}, {5, 'stdv'}, {5, 'cscp'}, {5, 'celm'}, {5, 'bcvl'},
    };
    int64_t count = sizeof(required) / sizeof(required[0]);
    for (int64_t i = 0; i < count; i++) {
        AudioObjectPropertyAddress address = {required[i].selector, kAudioObjectPropertyScopeOutput, 0};
        UInt32 size = 0, got = 0;
        char data[1024] = {0};
        if (!(*gDriver)->HasProperty(gDriver, required[i].object, 0, &address)
            || (*gDriver)->GetPropertyDataSize(gDriver, required[i].object, 0, &address, 0, NULL, &size) != noErr
            || (*gDriver)->GetPropertyData(gDriver, required[i].object, 0, &address, 0, NULL, sizeof(data), &got,
                                           data) != noErr
            || size != got) return -(int64_t)required[i].selector;
    }
    return count;
}

void harness_add_client(uint32_t clientID, int32_t pid, CFStringRef bundleID) {
    AudioServerPlugInClientInfo info = {clientID, pid, true, bundleID};
    (*gDriver)->AddDeviceClient(gDriver, 2, &info);
}

void harness_remove_client(uint32_t clientID) {
    AudioServerPlugInClientInfo info = {clientID, 0, true, NULL};
    (*gDriver)->RemoveDeviceClient(gDriver, 2, &info);
}

double harness_start(uint32_t clientID) {
    uint64_t before = mach_absolute_time();
    (*gDriver)->StartIO(gDriver, 2, clientID);
    return (double)(mach_absolute_time() - before) / aud_host_ticks_per_second();
}

void harness_stop(uint32_t clientID) {
    (*gDriver)->StopIO(gDriver, 2, clientID);
}

bool harness_io_running(const AudShared *shared) {
    return atomic_load(&shared->ioRunning) != 0;
}

static float *constant(float level, uint32_t frames) {
    float *buffer = malloc(frames * 2 * sizeof(float));
    for (uint32_t i = 0; i < frames * 2; i++) buffer[i] = level;
    return buffer;
}

float harness_process(uint32_t clientID, float level, uint32_t frames) {
    float *buffer = constant(level, frames);
    AudioServerPlugInIOCycleInfo cycle = {0};
    (*gDriver)->DoIOOperation(gDriver, 2, 3, clientID, kAudioServerPlugInIOOperationProcessOutput, frames, &cycle,
                              buffer, NULL);
    float last = buffer[frames * 2 - 1];
    free(buffer);
    return last;
}

float harness_client_gain(const AudShared *shared, uint32_t slot) {
    return atomic_load(&shared->clients[slot].gain);
}

void harness_write_mix(double sampleTime, float level, uint32_t frames) {
    float *buffer = constant(level, frames);
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mOutputTime.mSampleTime = sampleTime;
    (*gDriver)->DoIOOperation(gDriver, 2, 3, 0, kAudioServerPlugInIOOperationWriteMix, frames, &cycle, buffer, NULL);
    free(buffer);
}

float harness_ring_sample(const AudShared *shared, uint32_t frame) {
    return shared->ring[(frame & (AUD_RING_FRAMES - 1)) * 2];
}

SimulationResult harness_simulate(double sampleRate, double drift, double offsetFrames, double seconds,
                                  uint32_t clientFrames, uint32_t deviceFrames) {
    SimulationResult result = {0};
    AudShared *shared = calloc(1, sizeof(AudShared));
    AudRenderer *renderer = aud_renderer_create(shared);
    double nominal = aud_host_ticks_per_second() / sampleRate;
    double real = nominal / (1 + drift);
    aud_renderer_configure(renderer, sampleRate, 2 * deviceFrames + 256);

    AudClock clock;
    double begin = 1e9;
    aud_clock_start(&clock, begin, nominal);
    aud_clock_publish(&clock, shared);
    atomic_store(&shared->session, 1);
    atomic_store(&shared->ioRunning, 1);

    float *in = malloc(clientFrames * 2 * sizeof(float)), *out = malloc(deviceFrames * 2 * sizeof(float));
    double written = 0;                                 // virtual sample time
    uint64_t deviceCycle = 0;
    double deviceBegin = begin + 0.01 * aud_host_ticks_per_second();
    int64_t expected = -1;

    for (double now = begin; now < begin + seconds * aud_host_ticks_per_second(); now += 32 * nominal) {
        double before = clock.host;
        aud_clock_advance(&clock, now, atomic_load(&shared->steeredTicksPerFrame));
        if (clock.host != before) aud_clock_publish(&clock, shared);

        // coreaudiod mixes each buffer one buffer ahead of when it is due.
        double virtualNow = clock.sample + (now - clock.host) / clock.ticksPerFrame;
        while (written <= virtualNow + clientFrames) {
            for (uint32_t i = 0; i < clientFrames; i++) {
                // A ramp that repeats, so that every frame identifies its position.
                in[i * 2] = in[i * 2 + 1] = 1 + (float)((uint64_t)(written + i) % 100000);
            }
            aud_ring_write(shared, written, in, clientFrames);
            written += clientFrames;
        }

        // The device asks for each buffer one buffer ahead of playing it.
        double deviceNow = (now - deviceBegin) / real;
        while (deviceNow >= (double)deviceCycle * deviceFrames) {
            double outputHost = deviceBegin + (double)(deviceCycle + 1) * deviceFrames * real;
            // Playing late by `offset` is what being out of place looks like to the renderer.
            if (deviceCycle > 0) outputHost += offsetFrames * nominal;
            aud_renderer_render(renderer, outputHost, 1 / (1 + drift), out, deviceFrames);
            for (uint32_t i = 0; i < deviceFrames; i++) {
                float value = out[i * 2];
                if (value == 0 && expected < 0) continue;   // before the first sound
                int64_t position = (int64_t)value - 1;
                if (expected >= 0 && position != expected) result.badFrames++;
                expected = value == 0 ? expected + 1 : position + 1;
                if (expected == 100000) expected = 0;
            }
            deviceCycle++;
            double error = fabs(aud_renderer_error(renderer));
            if ((now - begin) / aud_host_ticks_per_second() > seconds * 0.75) {
                result.worstErrorAfterSettling = fmax(result.worstErrorAfterSettling, error);
            }
        }
    }
    result.resyncs = aud_renderer_resyncs(renderer);
    result.finalError = aud_renderer_error(renderer);
    free(in);
    free(out);
    aud_renderer_destroy(renderer);
    free(shared);
    return result;
}

void harness_play(double sampleRate, const float *in, float *out, uint32_t frames,
                  void (^onBuffer)(AudRenderer *renderer, uint32_t frame)) {
    enum { kBuffer = 512, kDelay = 1024 };
    AudShared *shared = calloc(1, sizeof(AudShared));
    AudRenderer *renderer = aud_renderer_create(shared);
    double ticks = aud_host_ticks_per_second() / sampleRate, begin = 1e9;
    onBuffer(renderer, 0);
    aud_renderer_configure(renderer, sampleRate, kDelay);

    AudClock clock;
    aud_clock_start(&clock, begin, ticks);
    aud_clock_publish(&clock, shared);
    atomic_store(&shared->session, 1);
    for (uint32_t frame = 0; frame < frames; frame += kBuffer) {
        uint32_t count = frames - frame < kBuffer ? frames - frame : kBuffer;
        if (frame > 0) onBuffer(renderer, frame);
        aud_ring_write(shared, frame, in + frame * 2, count);
        aud_renderer_render(renderer, begin + ((double)frame + kDelay) * ticks, 1, out + frame * 2, count);
    }
    aud_renderer_destroy(renderer);
    free(shared);
}
