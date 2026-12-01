#include "CensorDSP.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if defined(__APPLE__)
#include <AudioToolbox/AudioToolbox.h>
#endif

/* All shared fields are atomic 32-bit words. A bounded seqlock snapshot never
   spins and never reads concurrently written non-atomic storage. */
#define PARAMS_PER_BAND 10
#define PARAM_WORDS (3 + FCKEQ_MAX_BANDS * PARAMS_PER_BAND)
#define CONTROL_INTERVAL 32
#define PI 3.14159265358979323846
typedef struct { double b0, b1, b2, a1, a2; } Coeff;
typedef struct { double z1, z2; } Delay;
typedef struct {
    FCKEQBand settings;
    Coeff current, step, detector;
    Delay filterState[FCKEQ_MAX_CHANNELS], detectorState[FCKEQ_MAX_CHANNELS];
    double envelope, attack, release;
} BandState;
typedef struct {
    _Atomic uint32_t version;
    _Atomic uint32_t resetRequested, formatStatus;
    _Atomic uint32_t words[PARAM_WORDS];
    uint32_t seenVersion, count, controlRemaining, channels;
    double sampleRate, wet, targetWet, gain, targetGain, smoothing;
    bool nonInterleaved, supported;
    BandState bands[FCKEQ_MAX_BANDS];
} EQState;

static Coeff identity(void) { Coeff c = {1, 0, 0, 0, 0}; return c; }
static double bounded(double x, double lo, double hi, double fallback) {
    return isfinite(x) ? fmin(hi, fmax(lo, x)) : fallback;
}
static uint32_t bits(float x) { uint32_t y; memcpy(&y, &x, sizeof y); return y; }
static float scalar(uint32_t x) { float y; memcpy(&y, &x, sizeof y); return y; }
static Coeff coefficients(int type, double frequency, double db, double q, double rate) {
    double w = 2 * PI * bounded(frequency, 20, rate * .45, 1000) / rate;
    double co = cos(w), si = sin(w), a = pow(10, bounded(db, -36, 12, 0) / 40);
    double alpha = si / (2 * bounded(q, .1, 12, 1));
    double b0 = 1, b1 = 0, b2 = 0, a0 = 1, a1 = 0, a2 = 0;
    if ((type == FCKEQBell || type == FCKEQLowShelf || type == FCKEQHighShelf) && fabs(db) < 1e-8) return identity();
    switch (type) {
    case FCKEQLowPass:
        b0 = (1 - co) / 2; b1 = 1 - co; b2 = b0;
        a0 = 1 + alpha; a1 = -2 * co; a2 = 1 - alpha; break;
    case FCKEQHighPass:
        b0 = (1 + co) / 2; b1 = -(1 + co); b2 = b0;
        a0 = 1 + alpha; a1 = -2 * co; a2 = 1 - alpha; break;
    case FCKEQLowShelf: {
        double v = 2 * sqrt(a) * alpha;
        b0 = a * ((a + 1) - (a - 1) * co + v);
        b1 = 2 * a * ((a - 1) - (a + 1) * co);
        b2 = a * ((a + 1) - (a - 1) * co - v);
        a0 = (a + 1) + (a - 1) * co + v;
        a1 = -2 * ((a - 1) + (a + 1) * co);
        a2 = (a + 1) + (a - 1) * co - v; break;
    }
    case FCKEQHighShelf: {
        double v = 2 * sqrt(a) * alpha;
        b0 = a * ((a + 1) + (a - 1) * co + v);
        b1 = -2 * a * ((a - 1) + (a + 1) * co);
        b2 = a * ((a + 1) + (a - 1) * co - v);
        a0 = (a + 1) - (a - 1) * co + v;
        a1 = 2 * ((a - 1) - (a + 1) * co);
        a2 = (a + 1) - (a - 1) * co - v; break;
    }
    default:
        b0 = 1 + alpha * a; b1 = -2 * co; b2 = 1 - alpha * a;
        a0 = 1 + alpha / a; a1 = -2 * co; a2 = 1 - alpha / a; break;
    }
    Coeff c = {b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0}; return c;
}
static Coeff detector(double frequency, double q, double rate) {
    double w = 2 * PI * bounded(frequency, 20, rate * .45, 1000) / rate;
    double alpha = sin(w) / (2 * bounded(q, .1, 12, 1)), a0 = 1 + alpha;
    Coeff c = {alpha / a0, 0, -alpha / a0, -2 * cos(w) / a0, (1 - alpha) / a0}; return c;
}
static double filter(Coeff c, Delay *d, double x) {
    double y = c.b0 * x + d->z1;
    double z1 = c.b1 * x - c.a1 * y + d->z2;
    double z2 = c.b2 * x - c.a2 * y;
    if (!isfinite(y) || !isfinite(z1) || !isfinite(z2) || fabs(y) > 1e12) {
        d->z1 = d->z2 = 0; return 0;
    }
    d->z1 = fabs(z1) < 1e-25 ? 0 : z1;
    d->z2 = fabs(z2) < 1e-25 ? 0 : z2;
    return y;
}
static FCKEQBand sanitize(FCKEQBand b) {
    if (b.type < FCKEQBell || b.type > FCKEQHighPass) b.type = FCKEQBell;
    b.frequency = (float)bounded(b.frequency, 20, 20000, 1000);
    b.gain = (float)bounded(b.gain, -12, 12, 0); b.q = (float)bounded(b.q, .1, 12, 1);
    b.dynamicEnabled = b.dynamicEnabled && b.type == FCKEQBell;
    b.threshold = (float)bounded(b.threshold, -60, 0, -24);
    b.ratio = (float)bounded(b.ratio, 1, 12, 2);
    b.attackMS = (float)bounded(b.attackMS, 1, 200, 20);
    b.releaseMS = (float)bounded(b.releaseMS, 20, 2000, 180);
    return b;
}

void *FCKEQCreate(void) {
    EQState *s = calloc(1, sizeof(EQState));
    if (!s) return NULL;
    atomic_init(&s->version, 0);
    atomic_init(&s->resetRequested, 0); atomic_init(&s->formatStatus, 0);
    for (uint32_t i = 0; i < PARAM_WORDS; i++) atomic_init(&s->words[i], 0);
    /* A platform unable to provide lock-free 32-bit atomics cannot safely render. */
    if (!atomic_is_lock_free(&s->version) || !atomic_is_lock_free(&s->words[0])) { free(s); return NULL; }
    s->seenVersion = UINT32_MAX;
    FCKEQPrepare(s, 48000); return s;
}
void FCKEQDestroy(void *state) { free(state); }
void FCKEQConfigure(void *state, const FCKEQBand *bands, uint32_t count, float preampDB, bool enabled) {
    EQState *s = state; if (!s) return;
    if (!bands) count = 0;
    if (count > FCKEQ_MAX_BANDS) count = FCKEQ_MAX_BANDS;
    atomic_fetch_add_explicit(&s->version, 1, memory_order_seq_cst);
    atomic_store_explicit(&s->words[0], count, memory_order_seq_cst);
    atomic_store_explicit(&s->words[1], bits((float)bounded(preampDB, -120, 0, 0)), memory_order_seq_cst);
    atomic_store_explicit(&s->words[2], enabled ? 1 : 0, memory_order_seq_cst);
    for (uint32_t i = 0; i < count; i++) {
        FCKEQBand b = sanitize(bands[i]);
        uint32_t v[PARAMS_PER_BAND] = {(uint32_t)b.type, bits(b.frequency), bits(b.gain), bits(b.q), b.dynamicEnabled,
            bits(b.threshold), bits(b.ratio), bits(b.attackMS), bits(b.releaseMS), 0};
        for (uint32_t j = 0; j < PARAMS_PER_BAND; j++) atomic_store_explicit(&s->words[3 + i * PARAMS_PER_BAND + j], v[j], memory_order_seq_cst);
    }
    atomic_fetch_add_explicit(&s->version, 1, memory_order_seq_cst);
}
void FCKEQReset(void *state) {
    EQState *s = state; if (!s) return;
    for (uint32_t i = 0; i < FCKEQ_MAX_BANDS; i++) {
        memset(s->bands[i].filterState, 0, sizeof s->bands[i].filterState);
        memset(s->bands[i].detectorState, 0, sizeof s->bands[i].detectorState);
        s->bands[i].envelope = 0;
    }
    s->controlRemaining = 0;
}
void FCKEQRequestReset(void *state) {
    EQState *s = state; if (s) atomic_store_explicit(&s->resetRequested, 1, memory_order_release);
}
bool FCKEQIsUnsupported(void *state) {
    EQState *s = state; return s && atomic_load_explicit(&s->formatStatus, memory_order_acquire) == 2;
}
void FCKEQPrepare(void *state, double sampleRate) {
    EQState *s = state; if (!s) return;
    s->sampleRate = bounded(sampleRate, 8000, 384000, 48000);
    s->smoothing = 1 - exp(-1 / (.02 * s->sampleRate));
    s->wet = 0; s->gain = 1; s->seenVersion = UINT32_MAX; s->count = 0;
    for (uint32_t i = 0; i < FCKEQ_MAX_BANDS; i++) { s->bands[i].current = identity(); memset(&s->bands[i].step, 0, sizeof(Coeff)); }
    FCKEQReset(s);
}
static void snapshot(EQState *s) {
    uint32_t version = atomic_load_explicit(&s->version, memory_order_seq_cst);
    if ((version & 1) || version == s->seenVersion) return;
    uint32_t words[PARAM_WORDS];
    for (uint32_t i = 0; i < PARAM_WORDS; i++) words[i] = atomic_load_explicit(&s->words[i], memory_order_seq_cst);
    atomic_thread_fence(memory_order_acquire);
    if (version != atomic_load_explicit(&s->version, memory_order_seq_cst)) return;
    s->seenVersion = version;
    uint32_t count = words[0] > FCKEQ_MAX_BANDS ? FCKEQ_MAX_BANDS : words[0];
    s->targetGain = pow(10, bounded(scalar(words[1]), -120, 0, 0) / 20);
    s->targetWet = words[2] ? 1 : 0;
    /* Removed bands converge to identity before their old state is discarded. */
    uint32_t active = count > s->count ? count : s->count;
    for (uint32_t i = 0; i < active; i++) {
        FCKEQBand b = {0};
        if (i < count) {
            uint32_t *p = &words[3 + i * PARAMS_PER_BAND];
            b.type = (int32_t)p[0]; b.frequency = scalar(p[1]); b.gain = scalar(p[2]); b.q = scalar(p[3]); b.dynamicEnabled = p[4];
            b.threshold = scalar(p[5]); b.ratio = scalar(p[6]); b.attackMS = scalar(p[7]); b.releaseMS = scalar(p[8]);
        } else { b.frequency = 1000; b.q = 1; b.attackMS = 20; b.releaseMS = 180; b.ratio = 1; }
        b = sanitize(b);
        BandState *band = &s->bands[i];
        if (b.dynamicEnabled != band->settings.dynamicEnabled || b.frequency != band->settings.frequency || b.q != band->settings.q) {
            memset(band->detectorState, 0, sizeof band->detectorState); band->envelope = 0;
        }
        band->settings = b;
        band->detector = detector(b.frequency, b.q, s->sampleRate);
        band->attack = 1 - exp(-1 / (b.attackMS * .001 * s->sampleRate));
        band->release = 1 - exp(-1 / (b.releaseMS * .001 * s->sampleRate));
    }
    /* Keep released bands as flat identity stages; max 18, no dynamic allocation. */
    s->count = active;
}
static void advanceControls(EQState *s) {
    if (atomic_exchange_explicit(&s->resetRequested, 0, memory_order_acquire)) FCKEQReset(s);
    snapshot(s);
    double blend = 1 - exp(-CONTROL_INTERVAL / (.02 * s->sampleRate));
    for (uint32_t i = 0; i < s->count; i++) {
        BandState *band = &s->bands[i]; FCKEQBand b = band->settings;
        double reduction = 0;
        if (b.dynamicEnabled && band->envelope > 1e-12) {
            double level = 20 * log10(band->envelope);
            reduction = fmin(24, fmax(0, level - b.threshold) * (1 - 1 / b.ratio));
        }
        Coeff target = coefficients(b.type, b.frequency, b.gain - reduction, b.q, s->sampleRate);
#define STEP(member) band->step.member = (target.member - band->current.member) * blend / CONTROL_INTERVAL
        STEP(b0); STEP(b1); STEP(b2); STEP(a1); STEP(a2);
#undef STEP
    }
    s->controlRemaining = CONTROL_INTERVAL;
}
static void processFrame(EQState *s, float * const *pointers, uint32_t channels, uint32_t stride, uint32_t frame) {
    if (!s->controlRemaining) advanceControls(s);
    s->controlRemaining--;
    s->wet += (s->targetWet - s->wet) * s->smoothing;
    s->gain += (s->targetGain - s->gain) * s->smoothing;
    if (!s->targetWet && s->wet < 1e-6) s->wet = 0;
    double dry[FCKEQ_MAX_CHANNELS], values[FCKEQ_MAX_CHANNELS];
    for (uint32_t ch = 0; ch < channels; ch++) {
        double sample = pointers[ch][frame * stride];
        dry[ch] = values[ch] = isfinite(sample) ? sample : 0;
    }
    for (uint32_t i = 0; i < s->count; i++) {
        BandState *band = &s->bands[i];
#define ADV(member) band->current.member += band->step.member
        ADV(b0); ADV(b1); ADV(b2); ADV(a1); ADV(a2);
#undef ADV
        double peak = 0;
        for (uint32_t ch = 0; ch < channels; ch++) {
            if (band->settings.dynamicEnabled) peak = fmax(peak, fabs(filter(band->detector, &band->detectorState[ch], values[ch])));
            values[ch] = filter(band->current, &band->filterState[ch], values[ch]);
        }
        double speed = peak > band->envelope ? band->attack : band->release;
        band->envelope += (peak - band->envelope) * speed;
    }
    for (uint32_t ch = 0; ch < channels; ch++) {
        double output = dry[ch] + s->wet * (values[ch] * s->gain - dry[ch]);
        /* Auto headroom is computed by the model. This final hard ceiling only
           protects unexpected out-of-range samples; normal audio is unaltered. */
        pointers[ch][frame * stride] = (float)(isfinite(output) ? fmin(1, fmax(-1, output)) : 0);
    }
}
void FCKEQProcessInterleaved(void *state, float *samples, uint32_t frames, uint32_t channels) {
    EQState *s = state;
    if (!s || !samples || channels < 1 || channels > FCKEQ_MAX_CHANNELS) return;
    float *buffers[FCKEQ_MAX_CHANNELS];
    for (uint32_t ch = 0; ch < channels; ch++) buffers[ch] = samples + ch;
    for (uint32_t frame = 0; frame < frames; frame++) processFrame(s, buffers, channels, channels, frame);
}
void FCKEQProcessPlanar(void *state, float * const *buffers, uint32_t frames, uint32_t channels) {
    EQState *s = state;
    if (!s || !buffers || channels < 1 || channels > FCKEQ_MAX_CHANNELS) return;
    for (uint32_t ch = 0; ch < channels; ch++) if (!buffers[ch]) return;
    for (uint32_t frame = 0; frame < frames; frame++) processFrame(s, buffers, channels, 1, frame);
}
void FCKEQSetPCMFormat(void *state, double sampleRate, uint32_t channels, bool nonInterleaved, bool supported) {
    EQState *s = state; if (!s) return;
    FCKEQPrepare(s, sampleRate);
    s->channels = channels; s->nonInterleaved = nonInterleaved;
    s->supported = supported && channels >= 1 && channels <= FCKEQ_MAX_CHANNELS;
    atomic_store_explicit(&s->formatStatus, s->supported ? 1 : 2, memory_order_release);
}
void FCKEQProcessAudioBufferList(void *state, void *bufferList, uint32_t frames) {
#if defined(__APPLE__)
    EQState *s = state; AudioBufferList *list = bufferList;
    if (!s || !s->supported || !list) return;
    uint32_t channels = s->channels;
    if (!s->nonInterleaved) {
        if (list->mNumberBuffers != 1 || list->mBuffers[0].mNumberChannels != channels || !list->mBuffers[0].mData || (uint64_t)frames * channels * sizeof(float) > list->mBuffers[0].mDataByteSize) return;
        FCKEQProcessInterleaved(s, list->mBuffers[0].mData, frames, channels);
    } else {
        if (list->mNumberBuffers != channels) return;
        float *buffers[FCKEQ_MAX_CHANNELS];
        for (uint32_t ch = 0; ch < channels; ch++) {
            if (list->mBuffers[ch].mNumberChannels != 1 || !list->mBuffers[ch].mData || (uint64_t)frames * sizeof(float) > list->mBuffers[ch].mDataByteSize) return;
            buffers[ch] = list->mBuffers[ch].mData;
        }
        FCKEQProcessPlanar(s, buffers, frames, channels);
    }
#else
    (void)state; (void)bufferList; (void)frames;
#endif
}
