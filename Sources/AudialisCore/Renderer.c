#include "Equalizer.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

// Everything reachable from io_proc runs on a real-time thread: no locks, no allocation.

enum { kScratchFrames = 1024 };
// Error is corrected over this many seconds, by at most this much speed change (5 cents).
static const double kSteerSeconds = 3;
static const double kSteerLimit = 0.003;

struct AudRenderer {
    AudShared *shared;
    AudioObjectID device;
    AudioDeviceIOProcID procID;
    uint32_t leftChannel, rightChannel;

    double sampleRate;
    double delayFrames;
    double measuredTicksPerFrame;
    bool synced;
    uint32_t session;
    int64_t readPosition;
    float gain;
    bool announced;
    AudEqualizer equalizer;

    _Atomic float targetGain;
    _Atomic uint32_t resyncs;
    _Atomic double error;
    float scratch[kScratchFrames * 2];
};

AudRenderer *aud_renderer_create(AudShared *shared) {
    AudRenderer *renderer = calloc(1, sizeof(AudRenderer));
    renderer->shared = shared;
    atomic_store(&renderer->targetGain, 1);
    aud_equalizer_init(&renderer->equalizer);
    return renderer;
}

void aud_renderer_destroy(AudRenderer *renderer) {
    aud_renderer_stop(renderer);
    free(renderer);
}

void aud_renderer_set_gain(AudRenderer *renderer, float gain) {
    atomic_store(&renderer->targetGain, gain);
}

void aud_renderer_set_equalizer(AudRenderer *renderer, double preamp, const AudEqBand *bands, uint32_t count) {
    aud_equalizer_set(&renderer->equalizer, preamp, bands, count);
}

uint32_t aud_renderer_resyncs(const AudRenderer *renderer) {
    return atomic_load(&renderer->resyncs);
}

double aud_renderer_error(const AudRenderer *renderer) {
    return atomic_load(&renderer->error);
}

void aud_renderer_configure(AudRenderer *renderer, double sampleRate, double delayFrames) {
    renderer->sampleRate = sampleRate;
    renderer->delayFrames = delayFrames;
    renderer->measuredTicksPerFrame = aud_host_ticks_per_second() / sampleRate;
    renderer->synced = false;
    renderer->announced = false;
    renderer->gain = atomic_load(&renderer->targetGain);
    aud_equalizer_configure(&renderer->equalizer, sampleRate);
    atomic_store(&renderer->shared->steeredTicksPerFrame, renderer->measuredTicksPerFrame);
}

void aud_renderer_render(AudRenderer *renderer, double outputHost, double rateScalar,
                         float *stereo, uint32_t frames) {
    AudShared *shared = renderer->shared;
    AudClock clock;
    uint32_t session = atomic_load(&shared->session);
    double nominal = aud_host_ticks_per_second() / renderer->sampleRate;
    // While the driver is still changing over to this device's sample rate, stay silent.
    if (session == 0 || !aud_clock_read(shared, &clock) || fabs(clock.ticksPerFrame / nominal - 1) > 0.02) {
        memset(stereo, 0, frames * 2 * sizeof(float));
        renderer->synced = false;
        aud_equalizer_silence(&renderer->equalizer);
        return;
    }

    double target = clock.sample + (outputHost - clock.host) / clock.ticksPerFrame - renderer->delayFrames;
    bool lost = fabs((double)renderer->readPosition - target) > renderer->sampleRate * 0.05;

    if (!renderer->synced || session != renderer->session || lost) {
        if (renderer->synced && session == renderer->session) atomic_fetch_add(&renderer->resyncs, 1);
        renderer->readPosition = llround(target);
        renderer->session = session;
        renderer->synced = true;
        atomic_store(&renderer->error, 0);
    }

    if (rateScalar > 0.99 && rateScalar < 1.01) {
        renderer->measuredTicksPerFrame += 0.02 * (nominal * rateScalar - renderer->measuredTicksPerFrame);
    }
    // After the last app stops, the tail still in the ring plays out on the old clock.
    if (atomic_load(&shared->ioRunning)) {
        double error = atomic_load(&renderer->error);
        error += 0.05 * ((double)renderer->readPosition - target - error);
        atomic_store(&renderer->error, error);
        double steer = error / (kSteerSeconds * renderer->sampleRate);
        steer = fmax(-kSteerLimit, fmin(kSteerLimit, steer));
        atomic_store(&shared->steeredTicksPerFrame, renderer->measuredTicksPerFrame * (1 - steer));
    }

    float targetGain = atomic_load(&renderer->targetGain);
    float gainStep = (targetGain - renderer->gain) / (float)frames;
    for (uint32_t i = 0; i < frames; i++) {
        int64_t position = renderer->readPosition + i;
        renderer->gain += gainStep;
        if (position < 0) {
            stereo[i * 2] = stereo[i * 2 + 1] = 0;
            continue;
        }
        // Cleared once read, so a gap in the driver's writes is silence and not old audio.
        float *frame = shared->ring + ((uint64_t)position & (AUD_RING_FRAMES - 1)) * 2;
        stereo[i * 2] = frame[0] * renderer->gain;
        stereo[i * 2 + 1] = frame[1] * renderer->gain;
        frame[0] = frame[1] = 0;
    }
    renderer->gain = targetGain;
    renderer->readPosition += frames;
    aud_equalizer_process(&renderer->equalizer, stereo, frames);
}

static uint32_t channel_count(const AudioBufferList *list) {
    uint32_t channels = 0;
    for (uint32_t i = 0; i < list->mNumberBuffers; i++) channels += list->mBuffers[i].mNumberChannels;
    return channels;
}

static OSStatus io_proc(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                        const AudioTimeStamp *inputTime, AudioBufferList *output,
                        const AudioTimeStamp *outputTime, void *context) {
    AudRenderer *renderer = context;
    if (output->mNumberBuffers == 0 || output->mBuffers[0].mNumberChannels == 0) return noErr;

    if (!renderer->announced) {
        renderer->announced = true;
        atomic_store(&renderer->shared->rendererRunning, 1);
        aud_futex_wake(&renderer->shared->rendererRunning);
    }

    uint32_t frames = output->mBuffers[0].mDataByteSize / (sizeof(float) * output->mBuffers[0].mNumberChannels);
    bool mono = channel_count(output) == 1;
    double rateScalar = outputTime->mFlags & kAudioTimeStampRateScalarValid ? outputTime->mRateScalar : 1;
    double ticksPerFrame = aud_host_ticks_per_second() / renderer->sampleRate * rateScalar;

    for (uint32_t done = 0; done < frames; ) {
        uint32_t chunk = frames - done < kScratchFrames ? frames - done : kScratchFrames;
        aud_renderer_render(renderer, (double)outputTime->mHostTime + done * ticksPerFrame, rateScalar,
                            renderer->scratch, chunk);
        uint32_t firstChannel = 1;
        for (uint32_t b = 0; b < output->mNumberBuffers; b++) {
            AudioBuffer *buffer = &output->mBuffers[b];
            uint32_t channels = buffer->mNumberChannels;
            for (uint32_t c = 0; buffer->mData && c < channels; c++) {
                uint32_t channel = firstChannel + c;
                float *out = (float *)buffer->mData + done * channels + c;
                const float *in = renderer->scratch;
                if (mono) {
                    for (uint32_t i = 0; i < chunk; i++) out[i * channels] = (in[i * 2] + in[i * 2 + 1]) / 2;
                } else if (channel == renderer->leftChannel || channel == renderer->rightChannel) {
                    in += channel == renderer->rightChannel ? 1 : 0;
                    for (uint32_t i = 0; i < chunk; i++) out[i * channels] = in[i * 2];
                } else {
                    for (uint32_t i = 0; i < chunk; i++) out[i * channels] = 0;
                }
            }
            firstChannel += channels;
        }
        done += chunk;
    }
    return noErr;
}

/// A headset is one device with a microphone. Running its input, even unread, would light the
/// recording indicator and ask for microphone access.
static OSStatus disable_input(AudioObjectID device, AudioDeviceIOProcID procID) {
    AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput,
                                          kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(device, &streams, 0, NULL, &size);
    if (status != noErr || size == 0) return status;

    AudioObjectPropertyAddress usage = {kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput,
                                        kAudioObjectPropertyElementMain};
    status = AudioObjectGetPropertyDataSize(device, &usage, 0, NULL, &size);
    if (status != noErr) return status;
    AudioHardwareIOProcStreamUsage *list = calloc(1, size);
    list->mIOProc = (void *)procID;
    status = AudioObjectGetPropertyData(device, &usage, 0, NULL, &size, list);
    if (status == noErr) {
        for (UInt32 i = 0; i < list->mNumberStreams; i++) list->mStreamIsOn[i] = 0;
        status = AudioObjectSetPropertyData(device, &usage, 0, NULL, size, list);
    }
    free(list);
    return status;
}

OSStatus aud_renderer_start(AudRenderer *renderer, AudioObjectID device, double sampleRate,
                            double delayFrames, uint32_t leftChannel, uint32_t rightChannel) {
    aud_renderer_stop(renderer);
    aud_renderer_configure(renderer, sampleRate, delayFrames);
    renderer->device = device;
    renderer->leftChannel = leftChannel;
    renderer->rightChannel = rightChannel;

    OSStatus status = AudioDeviceCreateIOProcID(device, io_proc, renderer, &renderer->procID);
    if (status != noErr) {
        renderer->procID = NULL;
        return status;
    }
    status = disable_input(device, renderer->procID);
    if (status == noErr) status = AudioDeviceStart(device, renderer->procID);
    if (status != noErr) aud_renderer_stop(renderer);
    return status;
}

void aud_renderer_stop(AudRenderer *renderer) {
    if (renderer->procID) {
        AudioDeviceStop(renderer->device, renderer->procID);
        AudioDeviceDestroyIOProcID(renderer->device, renderer->procID);
        renderer->procID = NULL;
    }
    atomic_store(&renderer->shared->rendererRunning, 0);
}
