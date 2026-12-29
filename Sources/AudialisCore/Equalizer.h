// The equalizer inside the renderer. Private to this folder.
#ifndef AUDIALIS_EQUALIZER_H
#define AUDIALIS_EQUALIZER_H

#include "AudialisShared.h"

/// A state variable filter: unlike a plain biquad, it stays clean while its settings move.
typedef struct {
    double g, k;                            // frequency and damping
    double m0, m1, m2;                      // how much input, band-pass and low-pass make the output
} AudEqFilter;

typedef struct {
    AudEqFilter filters[AUD_EQ_BANDS];
    double gain;
} AudEqCurve;

typedef struct {
    // What was asked for, kept to recalculate it for another sample rate. Not for the audio thread.
    AudEqBand bands[AUD_EQ_BANDS];
    uint32_t count;
    double preamp;
    double sampleRate;

    // Hands the newest curve to the audio thread without locks: each side owns one slot, and they
    // trade it for the one in the middle.
    AudEqCurve slots[3];
    uint32_t back, front;
    _Atomic uint32_t middle;

    // Audio thread only.
    AudEqCurve current, target;
    uint32_t rampLeft;
    double state[AUD_EQ_BANDS][2][2];       // band, channel, integrator
} AudEqualizer;

void aud_equalizer_init(AudEqualizer *equalizer);
/// From any one thread at a time, also while sound plays.
void aud_equalizer_set(AudEqualizer *equalizer, double preamp, const AudEqBand *bands, uint32_t count);
/// Only while the audio thread is stopped.
void aud_equalizer_configure(AudEqualizer *equalizer, double sampleRate);

/// Audio thread.
void aud_equalizer_process(AudEqualizer *equalizer, float *stereo, uint32_t frames);
void aud_equalizer_silence(AudEqualizer *equalizer);

#endif
