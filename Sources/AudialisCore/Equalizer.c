#include "Equalizer.h"

#include <math.h>
#include <string.h>

enum { kFresh = 4, kBlockFrames = 256 };
/// New settings fade in over this long, so that dragging a band makes no clicks.
static const double kRampSeconds = 0.02;

static const AudEqFilter kFlat = {.g = 0, .k = 1, .m0 = 1, .m1 = 0, .m2 = 0};

static bool is_flat(const AudEqFilter *filter) {
    return filter->m0 == 1 && filter->m1 == 0 && filter->m2 == 0;
}

/// Gives the same response as the well-known "Audio EQ Cookbook" filters, which Equalizer APO, Peace
/// and AutoEq use, so their presets sound the same here.
static AudEqFilter design(const AudEqBand *band, double sampleRate) {
    if (band->gain == 0) return kFlat;
    double a = pow(10, band->gain / 40);
    double g = tan(M_PI * fmin(band->frequency, 0.49 * sampleRate) / sampleRate);
    switch (band->shape) {
        case AUD_EQ_LOW_SHELF: {
            double k = 1 / band->q;
            return (AudEqFilter){g / sqrt(a), k, 1, k * (a - 1), a * a - 1};
        }
        case AUD_EQ_HIGH_SHELF: {
            double k = 1 / band->q;
            return (AudEqFilter){g * sqrt(a), k, a * a, k * (1 - a) * a, 1 - a * a};
        }
        default: {
            double k = 1 / (band->q * a);
            return (AudEqFilter){g, k, 1, k * (a * a - 1), 0};
        }
    }
}

double aud_eq_band_response(const AudEqBand *band, double sampleRate, double frequency) {
    AudEqFilter filter = design(band, sampleRate);
    if (is_flat(&filter)) return 0;
    double w = tan(M_PI * fmin(frequency, 0.4999 * sampleRate) / sampleRate) / filter.g;
    double real = 1 - w * w, imaginary = filter.k * w;
    double top = hypot(filter.m0 * real + filter.m2, filter.m0 * imaginary + filter.m1 * w);
    return 20 * log10(top / hypot(real, imaginary));
}

static void make_curve(const AudEqualizer *equalizer, AudEqCurve *curve) {
    curve->gain = pow(10, equalizer->preamp / 20);
    for (uint32_t i = 0; i < AUD_EQ_BANDS; i++) {
        curve->filters[i] = i < equalizer->count ? design(&equalizer->bands[i], equalizer->sampleRate) : kFlat;
    }
}

void aud_equalizer_init(AudEqualizer *equalizer) {
    memset(equalizer, 0, sizeof(*equalizer));
    equalizer->front = 1;
    atomic_store(&equalizer->middle, 2);
    aud_equalizer_configure(equalizer, 48000);
}

void aud_equalizer_set(AudEqualizer *equalizer, double preamp, const AudEqBand *bands, uint32_t count) {
    equalizer->count = count < AUD_EQ_BANDS ? count : AUD_EQ_BANDS;
    if (equalizer->count) memcpy(equalizer->bands, bands, equalizer->count * sizeof(AudEqBand));
    equalizer->preamp = preamp;
    make_curve(equalizer, &equalizer->slots[equalizer->back]);
    equalizer->back = atomic_exchange(&equalizer->middle, equalizer->back | kFresh) & ~kFresh;
}

void aud_equalizer_configure(AudEqualizer *equalizer, double sampleRate) {
    equalizer->sampleRate = sampleRate;
    atomic_fetch_and(&equalizer->middle, ~(uint32_t)kFresh);
    make_curve(equalizer, &equalizer->current);
    equalizer->target = equalizer->current;
    equalizer->rampLeft = 0;
    aud_equalizer_silence(equalizer);
}

void aud_equalizer_silence(AudEqualizer *equalizer) {
    memset(equalizer->state, 0, sizeof(equalizer->state));
}

static void take_new_curve(AudEqualizer *equalizer) {
    if (!(atomic_load(&equalizer->middle) & kFresh)) return;
    equalizer->front = atomic_exchange(&equalizer->middle, equalizer->front) & ~kFresh;
    equalizer->target = equalizer->slots[equalizer->front];
    equalizer->rampLeft = (uint32_t)(kRampSeconds * equalizer->sampleRate);
    for (uint32_t i = 0; i < AUD_EQ_BANDS; i++) {
        // A band that comes or goes fades at its own frequency instead of sweeping there.
        AudEqFilter *from = &equalizer->current.filters[i], *to = &equalizer->target.filters[i];
        if (is_flat(from)) {
            from->g = to->g;
            from->k = to->k;
            memset(equalizer->state[i], 0, sizeof(equalizer->state[i]));
        } else if (is_flat(to)) {
            to->g = from->g;
            to->k = from->k;
        }
    }
}

/// Runs one band over a block. `step` is added to the filter after every frame; NULL when it is at rest.
static void run_filter(AudEqFilter *filter, const AudEqFilter *step, double state[2][2], double *samples,
                       uint32_t frames) {
    AudEqFilter f = *filter;
    double a1 = 1 / (1 + f.g * (f.g + f.k)), a2 = f.g * a1, a3 = f.g * a2;
    double s[2][2] = {{state[0][0], state[0][1]}, {state[1][0], state[1][1]}};
    for (uint32_t i = 0; i < frames; i++) {
        if (step) {
            f.g += step->g;
            f.k += step->k;
            f.m0 += step->m0;
            f.m1 += step->m1;
            f.m2 += step->m2;
            a1 = 1 / (1 + f.g * (f.g + f.k));
            a2 = f.g * a1;
            a3 = f.g * a2;
        }
        for (uint32_t c = 0; c < 2; c++) {
            double in = samples[i * 2 + c];
            double v3 = in - s[c][1];
            double v1 = a1 * s[c][0] + a2 * v3;
            double v2 = s[c][1] + a2 * s[c][0] + a3 * v3;
            s[c][0] = 2 * v1 - s[c][0];
            s[c][1] = 2 * v2 - s[c][1];
            samples[i * 2 + c] = f.m0 * in + f.m1 * v1 + f.m2 * v2;
        }
    }
    *filter = f;
    memcpy(state, s, sizeof(s));
}

static void process_block(AudEqualizer *equalizer, float *stereo, uint32_t frames) {
    double samples[kBlockFrames * 2];
    for (uint32_t i = 0; i < frames * 2; i++) samples[i] = stereo[i];

    AudEqCurve *current = &equalizer->current;
    const AudEqCurve *target = &equalizer->target;
    double left = equalizer->rampLeft;
    for (uint32_t i = 0; i < AUD_EQ_BANDS; i++) {
        AudEqFilter *from = &current->filters[i];
        const AudEqFilter *to = &target->filters[i];
        if (is_flat(from) && is_flat(to)) continue;
        if (left > 0) {
            AudEqFilter step = {(to->g - from->g) / left, (to->k - from->k) / left, (to->m0 - from->m0) / left,
                                (to->m1 - from->m1) / left, (to->m2 - from->m2) / left};
            run_filter(from, &step, equalizer->state[i], samples, frames);
        } else {
            run_filter(from, NULL, equalizer->state[i], samples, frames);
        }
    }

    double gainStep = left > 0 ? (target->gain - current->gain) / left : 0;
    double check = 0;
    for (uint32_t i = 0; i < frames; i++) {
        current->gain += gainStep;
        samples[i * 2] *= current->gain;
        samples[i * 2 + 1] *= current->gain;
        check += samples[i * 2] + samples[i * 2 + 1];
    }
    if (left > 0) {
        equalizer->rampLeft -= frames;
        if (equalizer->rampLeft == 0) *current = *target;
    }
    // One invalid sample from an app would otherwise stay in the filters forever.
    if (!isfinite(check)) {
        aud_equalizer_silence(equalizer);
        memset(stereo, 0, frames * 2 * sizeof(float));
        return;
    }
    for (uint32_t i = 0; i < frames * 2; i++) stereo[i] = (float)samples[i];
}

void aud_equalizer_process(AudEqualizer *equalizer, float *stereo, uint32_t frames) {
    take_new_curve(equalizer);
    if (equalizer->rampLeft == 0) {
        // Without an equalizer, sound passes through untouched.
        bool flat = equalizer->current.gain == 1;
        for (uint32_t i = 0; i < AUD_EQ_BANDS && flat; i++) flat = is_flat(&equalizer->current.filters[i]);
        if (flat) return;
    }
    for (uint32_t done = 0; done < frames; ) {
        uint32_t block = frames - done < kBlockFrames ? frames - done : kBlockFrames;
        if (equalizer->rampLeft > 0 && equalizer->rampLeft < block) block = equalizer->rampLeft;
        process_block(equalizer, stereo + done * 2, block);
        done += block;
    }
}
