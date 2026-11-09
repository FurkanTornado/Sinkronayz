#include "PCMBridge.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#define TAPS 128
#define PHASES 1024
#define HALF (TAPS / 2)
#define EQ_BANDS 3
#define EQ_CHANNELS 2
#define LOWPASS_SECTIONS 2

typedef struct {
    double b0, b1, b2, a1, a2;
    double z1, z2;
} PCMEqualizerBiquad;
typedef struct {
    PCMEqualizerSettings settings;
    PCMEqualizerBiquad filters[EQ_BANDS][EQ_CHANNELS];
} PCMEqualizer;
typedef struct {
    PCMLowPassSettings settings;
    PCMEqualizerBiquad filters[LOWPASS_SECTIONS][EQ_CHANNELS];
} PCMLowPass;

typedef struct {
    struct PCMBridge *bridge;
    PCMChannel left, right;
    bool mono, primed;
    uint32_t delayFrames; // Immutable while IO is running; source-rate domain.
    // Undelayed transport cursor drives the existing clock servo. Read PCM at
    // position - delayFrames; negative/history-only positions emit initial silence.
    double position, ratio, filteredError;
    float *kernel;
    PCMEqualizer equalizer;
    PCMLowPass lowPass;
    // Published oldest frame still needed by this consumer, including FIR history.
    _Atomic uint64_t read;
    _Atomic uint64_t callbacks, rendered, nonSilent;
} PCMOutput;
struct PCMBridge {
    PCMChannel leftIn, rightIn;
    uint32_t capacity, target, maxCallback;
    float *samples;
    double sourceRate;
    PCMOutput outputs[2];
    _Atomic bool renderingEnabled;
    _Atomic uint64_t write;
    _Atomic uint64_t callbacks, inputFrames, nonSilentFrames;
    _Atomic uint64_t underrunFrames, overflowFrames, invalidBuffers;
};
struct PCMIOProcContext {
    _Atomic(PCMBridge *) bridge;
    _Atomic bool enabled;
    _Atomic uint32_t inFlight;
    _Atomic(struct PCMIOProcContext *) retainedNext;
    bool capture;
    uint32_t outputIndex;
};
static _Atomic(PCMIOProcContext *) retainedTombstones;
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_LONG_LOCK_FREE == 2 &&
               ATOMIC_BOOL_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 &&
               ATOMIC_POINTER_LOCK_FREE == 2,
               "RT indices and counters must be lock free");

bool PCMChannelIsSupported(PCMChannel c) {
    AudioStreamBasicDescription f = c.format;
    if (f.mFormatID != kAudioFormatLinearPCM || !f.mChannelsPerFrame ||
        c.channel >= f.mChannelsPerFrame || f.mFramesPerPacket != 1 ||
        !(f.mFormatFlags & kAudioFormatFlagIsPacked) ||
        (f.mFormatFlags & kAudioFormatFlagIsBigEndian)) return false;
    bool floating = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    bool valid = floating ? (f.mBitsPerChannel == 32 || f.mBitsPerChannel == 64) :
        ((f.mFormatFlags & kAudioFormatFlagIsSignedInteger) &&
         (f.mBitsPerChannel == 16 || f.mBitsPerChannel == 32));
    uint32_t channels = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : f.mChannelsPerFrame;
    return valid && f.mBytesPerFrame == channels * (f.mBitsPerChannel / 8);
}

static uint32_t frames(const AudioBufferList *list, PCMChannel c) {
    if (!list || c.buffer >= list->mNumberBuffers) return 0;
    const AudioBuffer *buffer = &list->mBuffers[c.buffer];
    uint32_t channels = (c.format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : c.format.mChannelsPerFrame;
    if (!buffer->mData || buffer->mNumberChannels != channels ||
        buffer->mDataByteSize % c.format.mBytesPerFrame != 0) return 0;
    return buffer->mDataByteSize / c.format.mBytesPerFrame;
}
static uint8_t *sample(const AudioBufferList *list, PCMChannel c, uint32_t frame) {
    uint32_t offset = (c.format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 0 : c.channel;
    return (uint8_t *)list->mBuffers[c.buffer].mData + frame * c.format.mBytesPerFrame +
        offset * (c.format.mBitsPerChannel / 8);
}
static float readSample(const AudioBufferList *list, PCMChannel c, uint32_t frame) {
    uint8_t *p = sample(list, c, frame);
    if (c.format.mFormatFlags & kAudioFormatFlagIsFloat) {
        if (c.format.mBitsPerChannel == 32) { float v; memcpy(&v, p, 4); return v; }
        double v; memcpy(&v, p, 8); return (float)v;
    }
    if (c.format.mBitsPerChannel == 16) { int16_t v; memcpy(&v, p, 2); return v / 32768.0f; }
    int32_t v; memcpy(&v, p, 4); return (float)(v / 2147483648.0);
}
static void writeSample(AudioBufferList *list, PCMChannel c, uint32_t frame, float v) {
    uint8_t *p = sample(list, c, frame);
    if (c.format.mFormatFlags & kAudioFormatFlagIsFloat) {
        if (c.format.mBitsPerChannel == 32) memcpy(p, &v, 4);
        else { double d = v; memcpy(p, &d, 8); }
    } else {
        double bounded = isfinite(v) ? fmax(-1.0, fmin(1.0, v)) : 0;
        if (c.format.mBitsPerChannel == 16) {
            int16_t n = (int16_t)fmax(-32768, fmin(32767, bounded * 32768)); memcpy(p, &n, 2);
        } else {
            int32_t n = (int32_t)fmax(-2147483648.0, fmin(2147483647.0, bounded * 2147483648.0)); memcpy(p, &n, 4);
        }
    }
}
static void clearOutput(AudioBufferList *output) {
    if (output) for (uint32_t i = 0; i < output->mNumberBuffers; ++i)
        if (output->mBuffers[i].mData) memset(output->mBuffers[i].mData, 0, output->mBuffers[i].mDataByteSize);
}
static bool validRate(double rate) { return isfinite(rate) && rate >= 8000 && rate <= 192000; }

static void clearEqualizerState(PCMEqualizer *equalizer) {
    for (unsigned band = 0; band < EQ_BANDS; ++band)
        for (unsigned channel = 0; channel < EQ_CHANNELS; ++channel) {
            equalizer->filters[band][channel].z1 = 0;
            equalizer->filters[band][channel].z2 = 0;
        }
}

static bool designEqualizerBiquad(PCMEqualizerBiquad *filter, double rate,
    double frequency, double gainDB, double q, bool lowShelf, bool highShelf) {
    double nyquistSafeFrequency = fmin(frequency, rate * 0.45);
    double a = pow(10.0, gainDB / 40.0);
    double omega = 2.0 * M_PI * nyquistSafeFrequency / rate;
    double cosine = cos(omega), sine = sin(omega);
    double alpha, beta, b0, b1, b2, a0, a1, a2;
    if (lowShelf || highShelf) {
        // RBJ shelf, slope S=1.0. Fixed shelf shape keeps the user surface to gain only.
        alpha = sine * 0.5 * sqrt(2.0);
        beta = 2.0 * sqrt(a) * alpha;
        if (lowShelf) {
            b0 = a * ((a + 1) - (a - 1) * cosine + beta);
            b1 = 2 * a * ((a - 1) - (a + 1) * cosine);
            b2 = a * ((a + 1) - (a - 1) * cosine - beta);
            a0 = (a + 1) + (a - 1) * cosine + beta;
            a1 = -2 * ((a - 1) + (a + 1) * cosine);
            a2 = (a + 1) + (a - 1) * cosine - beta;
        } else {
            b0 = a * ((a + 1) + (a - 1) * cosine + beta);
            b1 = -2 * a * ((a - 1) + (a + 1) * cosine);
            b2 = a * ((a + 1) + (a - 1) * cosine - beta);
            a0 = (a + 1) - (a - 1) * cosine + beta;
            a1 = 2 * ((a - 1) - (a + 1) * cosine);
            a2 = (a + 1) - (a - 1) * cosine - beta;
        }
    } else {
        // RBJ peaking EQ, with the fixed Q documented above.
        alpha = sine / (2.0 * q);
        b0 = 1 + alpha * a; b1 = -2 * cosine; b2 = 1 - alpha * a;
        a0 = 1 + alpha / a; a1 = -2 * cosine; a2 = 1 - alpha / a;
    }
    if (!isfinite(a0) || fabs(a0) < 1e-15) return false;
    filter->b0 = b0 / a0; filter->b1 = b1 / a0; filter->b2 = b2 / a0;
    filter->a1 = a1 / a0; filter->a2 = a2 / a0;
    filter->z1 = 0; filter->z2 = 0;
    return isfinite(filter->b0) && isfinite(filter->b1) && isfinite(filter->b2) &&
        isfinite(filter->a1) && isfinite(filter->a2);
}

static bool equalizerGainIsValid(double gainDB, double minimumDB) {
    return isfinite(gainDB) && gainDB >= minimumDB && gainDB <= PCMEqualizerMaximumGainDB;
}

bool PCMBridgeConfigureEqualizer(PCMBridge *b, uint32_t outputIndex,
    PCMEqualizerSettings settings) {
    if (!b || outputIndex >= 2 ||
        !equalizerGainIsValid(settings.bassDB, PCMEqualizerBassMinimumGainDB) ||
        !equalizerGainIsValid(settings.midDB, PCMEqualizerMidMinimumGainDB) ||
        !equalizerGainIsValid(settings.trebleDB, PCMEqualizerTrebleMinimumGainDB)) return false;
    PCMOutput *output = &b->outputs[outputIndex];
    PCMEqualizer prepared = {0};
    prepared.settings = settings;
    double rate = output->left.format.mSampleRate;
    if (!designEqualizerBiquad(&prepared.filters[0][0], rate, 120, settings.bassDB, 0.707, true, false) ||
        !designEqualizerBiquad(&prepared.filters[1][0], rate, 1000, settings.midDB, 0.707, false, false) ||
        !designEqualizerBiquad(&prepared.filters[2][0], rate, 8000, settings.trebleDB, 0.707, false, true))
        return false;
    // Coefficients are channel-independent; only delay states differ per channel.
    for (unsigned band = 0; band < EQ_BANDS; ++band)
        for (unsigned channel = 1; channel < EQ_CHANNELS; ++channel) {
            prepared.filters[band][channel].b0 = prepared.filters[band][0].b0;
            prepared.filters[band][channel].b1 = prepared.filters[band][0].b1;
            prepared.filters[band][channel].b2 = prepared.filters[band][0].b2;
            prepared.filters[band][channel].a1 = prepared.filters[band][0].a1;
            prepared.filters[band][channel].a2 = prepared.filters[band][0].a2;
        }
    output->equalizer = prepared;
    return true;
}

// RBJ low-pass sections with Q values for a fourth-order Butterworth response.
// Coefficients use each destination's actual sample rate, not the source rate.
static bool designLowPassBiquad(PCMEqualizerBiquad *filter, double rate, double cutoff, double q) {
    if (!validRate(rate) || !isfinite(cutoff) || cutoff <= 0 || cutoff >= rate * 0.5) return false;
    double omega = 2.0 * M_PI * cutoff / rate;
    double sine = sin(omega), cosine = cos(omega), alpha = sine / (2.0 * q);
    // This form avoids cancellation of 1 - cos(omega) at low normalized cutoffs.
    double halfSine = sin(omega * 0.5), numerator = halfSine * halfSine;
    double a0 = 1.0 + alpha;
    if (!isfinite(a0) || a0 <= 0) return false;
    *filter = (PCMEqualizerBiquad){.b0 = numerator / a0, .b1 = 2.0 * numerator / a0,
        .b2 = numerator / a0, .a1 = -2.0 * cosine / a0, .a2 = (1.0 - alpha) / a0};
    // Strict second-order Schur stability, in addition to finite coefficients.
    return isfinite(filter->b0) && isfinite(filter->b1) && isfinite(filter->b2) &&
        isfinite(filter->a1) && isfinite(filter->a2) && fabs(filter->a2) < 1.0 &&
        1.0 + filter->a1 + filter->a2 > 0 && 1.0 - filter->a1 + filter->a2 > 0;
}

bool PCMBridgeConfigureLowPass(PCMBridge *b, uint32_t outputIndex, PCMLowPassSettings settings) {
    if (!b || outputIndex >= 2 || !isfinite(settings.cutoffHz) ||
        settings.cutoffHz < PCMLowPassMinimumCutoffHz || settings.cutoffHz > PCMLowPassMaximumCutoffHz ||
        fmod(settings.cutoffHz - PCMLowPassMinimumCutoffHz, PCMLowPassCutoffStepHz) != 0) return false;
    PCMOutput *output = &b->outputs[outputIndex];
    PCMLowPass prepared = {.settings = settings};
    const double q[LOWPASS_SECTIONS] = {0.541196100146197, 1.306562964876377};
    for (unsigned section = 0; section < LOWPASS_SECTIONS; ++section) {
        if (!designLowPassBiquad(&prepared.filters[section][0], output->left.format.mSampleRate,
                                 settings.cutoffHz, q[section])) return false;
        prepared.filters[section][1] = prepared.filters[section][0];
    }
    output->lowPass = prepared;
    return true;
}

bool PCMBridgeGetLowPassSettings(const PCMBridge *b, uint32_t outputIndex, PCMLowPassSettings *settings) {
    if (!b || outputIndex >= 2 || !settings) return false;
    *settings = b->outputs[outputIndex].lowPass.settings;
    return true;
}

static void clearLowPassChannel(PCMLowPass *lowPass, unsigned channel) {
    for (unsigned section = 0; section < LOWPASS_SECTIONS; ++section) {
        lowPass->filters[section][channel].z1 = 0;
        lowPass->filters[section][channel].z2 = 0;
    }
}

static float processLowPassSample(PCMLowPass *lowPass, unsigned channel, float input) {
    if (!isfinite(input)) { clearLowPassChannel(lowPass, channel); return 0; }
    double value = fmax(-1.0, fmin(1.0, input));
    for (unsigned section = 0; section < LOWPASS_SECTIONS; ++section) {
        PCMEqualizerBiquad *filter = &lowPass->filters[section][channel];
        double output = filter->b0 * value + filter->z1;
        double z1 = filter->b1 * value - filter->a1 * output + filter->z2;
        double z2 = filter->b2 * value - filter->a2 * output;
        if (!isfinite(output) || !isfinite(z1) || !isfinite(z2)) {
            clearLowPassChannel(lowPass, channel);
            return 0;
        }
        // Flush inaudible near-zero history to avoid prolonged denormal arithmetic.
        filter->z1 = fabs(z1) < 1e-24 ? 0 : z1;
        filter->z2 = fabs(z2) < 1e-24 ? 0 : z2;
        value = output;
    }
    return (float)fmax(-1.0, fmin(1.0, value));
}

static bool equalizerHasGain(const PCMEqualizer *equalizer) {
    return equalizer->settings.enabled &&
        (equalizer->settings.bassDB != 0 || equalizer->settings.midDB != 0 ||
         equalizer->settings.trebleDB != 0);
}

static float processEqualizerSample(PCMEqualizer *equalizer, unsigned channel, float input) {
    // Bound the active DSP input so invalid over-range float PCM cannot create
    // unbounded filter history. Non-finite input clears just this channel's state.
    if (!isfinite(input)) {
        for (unsigned band = 0; band < EQ_BANDS; ++band) {
            equalizer->filters[band][channel].z1 = 0;
            equalizer->filters[band][channel].z2 = 0;
        }
        return 0;
    }
    double value = fmax(-1.0, fmin(1.0, input));
    for (unsigned band = 0; band < EQ_BANDS; ++band) {
        PCMEqualizerBiquad *filter = &equalizer->filters[band][channel];
        double output = filter->b0 * value + filter->z1;
        double z1 = filter->b1 * value - filter->a1 * output + filter->z2;
        double z2 = filter->b2 * value - filter->a2 * output;
        if (!isfinite(output) || !isfinite(z1) || !isfinite(z2)) {
            for (unsigned resetBand = 0; resetBand < EQ_BANDS; ++resetBand) {
                equalizer->filters[resetBand][channel].z1 = 0;
                equalizer->filters[resetBand][channel].z2 = 0;
            }
            return 0;
        }
        filter->z1 = z1; filter->z2 = z2; value = output;
    }
    // Simple full-scale hard clip. It bounds output but can distort over-range peaks.
    return (float)fmax(-1.0, fmin(1.0, value));
}

bool PCMDelayFramesForMilliseconds(double milliseconds, double sourceRate, uint32_t *frames) {
    if (!isfinite(milliseconds) || milliseconds < 0 || milliseconds > 1000 || !validRate(sourceRate)) return false;
    *frames = (uint32_t)floor(milliseconds * sourceRate / 1000 + 0.5);
    return true;
}

PCMBridge *PCMBridgeCreate(PCMChannel li, PCMChannel ri,
    PCMChannel fl, PCMChannel fr, bool fm, PCMChannel sl, PCMChannel sr, bool sm,
    uint32_t capacity, uint32_t target, uint32_t maxCallback) {
    PCMChannel channels[] = {li, ri, fl, fr, sl, sr};
    for (unsigned i = 0; i < 6; ++i)
        if (!PCMChannelIsSupported(channels[i]) || !validRate(channels[i].format.mSampleRate)) return NULL;
    if (li.format.mSampleRate != ri.format.mSampleRate || fl.format.mSampleRate != fr.format.mSampleRate ||
        sl.format.mSampleRate != sr.format.mSampleRate || !maxCallback || maxCallback > 65536 ||
        target < TAPS || capacity > 1048576 || (uint64_t)capacity <= (uint64_t)target + TAPS + maxCallback) return NULL;
    PCMBridge *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    b->samples = calloc((size_t)capacity * 2, sizeof(float));
    if (!b->samples) { free(b); return NULL; }
    b->leftIn = li; b->rightIn = ri; b->sourceRate = li.format.mSampleRate;
    b->capacity = capacity; b->target = target; b->maxCallback = maxCallback;
    atomic_init(&b->renderingEnabled, true); atomic_init(&b->write, 0);
    atomic_init(&b->callbacks, 0); atomic_init(&b->inputFrames, 0); atomic_init(&b->nonSilentFrames, 0);
    atomic_init(&b->underrunFrames, 0); atomic_init(&b->overflowFrames, 0); atomic_init(&b->invalidBuffers, 0);
    for (unsigned i = 0; i < 2; ++i) {
        PCMOutput *o = &b->outputs[i];
        o->bridge = b; o->left = i ? sl : fl; o->right = i ? sr : fr; o->mono = i ? sm : fm;
        o->position = HALF; o->ratio = b->sourceRate / o->left.format.mSampleRate;
        o->lowPass.settings = (PCMLowPassSettings){false, PCMLowPassDefaultCutoffHz};
        atomic_init(&o->read, 0); atomic_init(&o->callbacks, 0);
        atomic_init(&o->rendered, 0); atomic_init(&o->nonSilent, 0);
        o->kernel = calloc((PHASES + 1) * TAPS, sizeof(float));
        if (!o->kernel) { PCMBridgeDestroy(b); return NULL; }
        // Blackman-windowed sinc with an anti-alias cutoff for the destination rate.
        // The extra margin covers the bounded clock correction. Normalize DC per phase.
        double cutoff = fmin(1, 1 / o->ratio) * 0.94 / 1.005;
        for (unsigned phase = 0; phase <= PHASES; ++phase) {
            double sum = 0;
            for (unsigned t = 0; t < TAPS; ++t) {
                double x = (double)t - (HALF - 1) - (double)phase / PHASES;
                double window = 0.42 + 0.5 * cos(M_PI * x / HALF) + 0.08 * cos(2 * M_PI * x / HALF);
                double sinc = fabs(x) < 1e-12 ? cutoff : sin(M_PI * cutoff * x) / (M_PI * x);
                o->kernel[phase * TAPS + t] = (float)(sinc * window);
                sum += sinc * window;
            }
            for (unsigned t = 0; t < TAPS; ++t) o->kernel[phase * TAPS + t] /= sum;
        }
    }
    return b;
}
void PCMBridgeReset(PCMBridge *b) {
    // Caller owns the entire bridge exclusively: no callback may still be in flight.
    memset(b->samples, 0, (size_t)b->capacity * 2 * sizeof(float));
    atomic_store(&b->write, 0);
    atomic_store(&b->callbacks, 0); atomic_store(&b->inputFrames, 0); atomic_store(&b->nonSilentFrames, 0);
    atomic_store(&b->underrunFrames, 0); atomic_store(&b->overflowFrames, 0); atomic_store(&b->invalidBuffers, 0);
    for (unsigned i = 0; i < 2; ++i) {
        PCMOutput *o = &b->outputs[i];
        o->position = HALF; o->filteredError = 0; o->primed = false;
        clearEqualizerState(&o->equalizer);
        for (unsigned channel = 0; channel < EQ_CHANNELS; ++channel)
            clearLowPassChannel(&o->lowPass, channel);
        atomic_store(&o->read, 0); atomic_store(&o->callbacks, 0);
        atomic_store(&o->rendered, 0); atomic_store(&o->nonSilent, 0);
    }
}
bool PCMBridgeConfigureDelays(PCMBridge *b, double firstMilliseconds, double secondMilliseconds) {
    uint32_t first, second;
    if (!PCMDelayFramesForMilliseconds(firstMilliseconds, b->sourceRate, &first) ||
        !PCMDelayFramesForMilliseconds(secondMilliseconds, b->sourceRate, &second)) return false;
    uint32_t longest = first > second ? first : second;
    if ((uint64_t)b->target + longest + TAPS + b->maxCallback >= b->capacity) return false;
    b->outputs[0].delayFrames = first; b->outputs[1].delayFrames = second;
    PCMBridgeReset(b);
    return true;
}
void *PCMBridgeOutputContext(PCMBridge *b, uint32_t index) { return index < 2 ? &b->outputs[index] : NULL; }
void PCMBridgeSetRenderingEnabled(PCMBridge *b, bool enabled) {
    atomic_store_explicit(&b->renderingEnabled, enabled, memory_order_relaxed);
}
static PCMIOProcContext *createIOProcContext(PCMBridge *b, bool capture, uint32_t index) {
    if (!b || (!capture && index >= 2)) return NULL;
    PCMIOProcContext *context = calloc(1, sizeof(*context));
    if (!context) return NULL;
    atomic_init(&context->bridge, b);
    atomic_init(&context->enabled, true);
    atomic_init(&context->inFlight, 0);
    atomic_init(&context->retainedNext, NULL);
    context->capture = capture;
    context->outputIndex = index;
    return context;
}
PCMIOProcContext *PCMIOProcContextCreateCapture(PCMBridge *b) {
    return createIOProcContext(b, true, 0);
}
PCMIOProcContext *PCMIOProcContextCreateOutput(PCMBridge *b, uint32_t index) {
    return createIOProcContext(b, false, index);
}
void PCMIOProcContextDisable(PCMIOProcContext *context) {
    if (context) atomic_store_explicit(&context->enabled, false, memory_order_seq_cst);
}
uint32_t PCMIOProcContextInFlight(const PCMIOProcContext *context) {
    return context ? atomic_load_explicit(&context->inFlight, memory_order_seq_cst) : 0;
}
bool PCMIOProcContextDetachBridge(PCMIOProcContext *context) {
    if (!context) return true;
    PCMIOProcContextDisable(context);
    if (PCMIOProcContextInFlight(context) != 0) return false;
    atomic_store_explicit(&context->bridge, NULL, memory_order_seq_cst);
    return true;
}
void PCMIOProcContextDestroy(PCMIOProcContext *context) {
    if (!context || atomic_load_explicit(&context->bridge, memory_order_seq_cst) != NULL ||
        PCMIOProcContextInFlight(context) != 0) return;
    free(context);
}
void PCMIOProcContextRetainTombstone(PCMIOProcContext *context) {
    if (!context) return;
    PCMIOProcContextDisable(context);
    if (atomic_load_explicit(&context->bridge, memory_order_seq_cst) != NULL) return;
    PCMIOProcContext *head = atomic_load_explicit(&retainedTombstones, memory_order_relaxed);
    do {
        atomic_store_explicit(&context->retainedNext, head, memory_order_relaxed);
    } while (!atomic_compare_exchange_weak_explicit(&retainedTombstones, &head, context,
                                                     memory_order_release, memory_order_relaxed));
}
void PCMBridgeDestroy(PCMBridge *b) {
    if (b) { free(b->outputs[0].kernel); free(b->outputs[1].kernel); free(b->samples); free(b); }
}
#define LOAD(object, field) atomic_load_explicit(&(object)->field, memory_order_relaxed)
#define ADD(object, field, n) atomic_fetch_add_explicit(&(object)->field, (n), memory_order_relaxed)
PCMBridgeStats PCMBridgeGetStats(const PCMBridge *b) {
    PCMBridgeStats s = {0};
    s.callbacks = LOAD(b, callbacks); s.inputFrames = LOAD(b, inputFrames); s.nonSilentFrames = LOAD(b, nonSilentFrames);
    s.underrunFrames = LOAD(b, underrunFrames); s.overflowFrames = LOAD(b, overflowFrames); s.invalidBuffers = LOAD(b, invalidBuffers);
    s.firstCallbacks = LOAD(&b->outputs[0], callbacks); s.secondCallbacks = LOAD(&b->outputs[1], callbacks);
    s.firstFrames = LOAD(&b->outputs[0], rendered); s.secondFrames = LOAD(&b->outputs[1], rendered);
    s.firstNonSilentFrames = LOAD(&b->outputs[0], nonSilent); s.secondNonSilentFrames = LOAD(&b->outputs[1], nonSilent);
    return s;
}
OSStatus PCMBridgeCaptureIOProc(AudioDeviceID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    PCMBridge *b = context;
    clearOutput(output); // Capture-only aggregate has no physical playback destination.
    if (!LOAD(b, renderingEnabled)) return noErr;
    ADD(b, callbacks, 1);
    uint32_t n = frames(input, b->leftIn);
    if (!n || n != frames(input, b->rightIn) || n > b->maxCallback) { ADD(b, invalidBuffers, 1); return noErr; }
    uint64_t write = LOAD(b, write);
    uint64_t r0 = atomic_load_explicit(&b->outputs[0].read, memory_order_acquire);
    uint64_t r1 = atomic_load_explicit(&b->outputs[1].read, memory_order_acquire);
    uint64_t oldest = r0 < r1 ? r0 : r1;
    if (write - oldest + n > b->capacity) { ADD(b, overflowFrames, n); return noErr; }
    uint64_t nonSilent = 0;
    for (uint32_t i = 0; i < n; ++i) {
        float l = readSample(input, b->leftIn, i), r = readSample(input, b->rightIn, i);
        uint64_t slot = (write + i) % b->capacity;
        b->samples[slot * 2] = l; b->samples[slot * 2 + 1] = r;
        nonSilent += l != 0 || r != 0;
    }
    atomic_store_explicit(&b->write, write + n, memory_order_release);
    ADD(b, inputFrames, n); ADD(b, nonSilentFrames, nonSilent);
    return noErr;
}
OSStatus PCMBridgeOutputIOProc(AudioDeviceID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    PCMOutput *o = context;
    PCMBridge *b = o->bridge;
    clearOutput(output);
    if (!LOAD(b, renderingEnabled)) return noErr;
    ADD(o, callbacks, 1);
    uint32_t n = frames(output, o->left);
    if (!n || n != frames(output, o->right) || n > b->maxCallback) { ADD(b, invalidBuffers, 1); return noErr; }
    uint64_t write = atomic_load_explicit(&b->write, memory_order_acquire);
    double available = (double)write - o->position;
    if (!o->primed) {
        if (available < b->target + HALF) return noErr; // Initial silence is not an underrun.
        o->primed = true;
    }
    // Effective PCM occupancy is available + delayFrames. Subtract the fixed delay
    // by using the undelayed transport cursor here, so the servo cannot erase it.
    // Slow bounded occupancy servo compensates clock drift, separately from delay.
    // Each output owns its cursor/filter state; both cursors address the same source timeline.
    double seconds = n / o->left.format.mSampleRate;
    double error = (available - b->target) / b->sourceRate;
    o->filteredError += fmin(1, seconds / 2) * (error - o->filteredError);
    double correction = fmax(-0.005, fmin(0.005, o->filteredError * 0.02));
    double step = o->ratio * (1 + correction);
    uint32_t rendered = 0;
    uint64_t nonSilent = 0;
    bool applyEqualizer = equalizerHasGain(&o->equalizer);
    bool applyLowPass = o->lowPass.settings.enabled;
    for (; rendered < n; ++rendered) {
        double sourcePosition = o->position - o->delayFrames;
        if (sourcePosition < HALF) {
            // Hold the shared source origin while transport advances through the
            // configured delay. Already-cleared output is intentional silence.
            o->position += step;
            continue;
        }
        uint64_t center = (uint64_t)sourcePosition;
        if (center + HALF >= write) break;
        double phase = (sourcePosition - center) * PHASES;
        unsigned p = (unsigned)phase;
        double blend = phase - p;
        double l = 0, r = 0;
        for (unsigned t = 0; t < TAPS; ++t) {
            double k = o->kernel[p * TAPS + t] * (1 - blend) + o->kernel[(p + 1) * TAPS + t] * blend;
            uint64_t slot = (center - (HALF - 1) + t) % b->capacity;
            l += k * b->samples[slot * 2]; r += k * b->samples[slot * 2 + 1];
        }
        float outputLeft = (float)l, outputRight = (float)r;
        if (applyEqualizer) {
            outputLeft = processEqualizerSample(&o->equalizer, 0, outputLeft);
            outputRight = processEqualizerSample(&o->equalizer, 1, outputRight);
        }
        if (applyLowPass) {
            outputLeft = processLowPassSample(&o->lowPass, 0, outputLeft);
            outputRight = processLowPassSample(&o->lowPass, 1, outputRight);
        }
        if (o->mono) writeSample(output, o->left, rendered, (outputLeft + outputRight) * 0.5f);
        else { writeSample(output, o->left, rendered, outputLeft); writeSample(output, o->right, rendered, outputRight); }
        nonSilent += fabs(outputLeft) > 1e-9 || fabs(outputRight) > 1e-9;
        o->position += step;
    }
    double nextSource = o->position - o->delayFrames;
    uint64_t oldest = nextSource < HALF ? 0 : (uint64_t)nextSource - (HALF - 1);
    atomic_store_explicit(&o->read, oldest, memory_order_release);
    ADD(o, rendered, rendered); ADD(o, nonSilent, nonSilent);
    ADD(b, underrunFrames, n - rendered);
    return noErr;
}

static PCMBridge *enterIOProcContext(PCMIOProcContext *context) {
    if (!context) return NULL;
    atomic_fetch_add_explicit(&context->inFlight, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&context->enabled, memory_order_seq_cst)) return NULL;
    return atomic_load_explicit(&context->bridge, memory_order_seq_cst);
}
static void leaveIOProcContext(PCMIOProcContext *context) {
    atomic_fetch_sub_explicit(&context->inFlight, 1, memory_order_seq_cst);
}
OSStatus PCMBridgeGatedCaptureIOProc(AudioDeviceID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *rawContext) {
    PCMIOProcContext *context = rawContext;
    if (!context) { clearOutput(output); return noErr; }
    PCMBridge *b = enterIOProcContext(context);
    if (b && context->capture) {
        OSStatus status = PCMBridgeCaptureIOProc(device, now, input, inputTime, output, outputTime, b);
        leaveIOProcContext(context);
        return status;
    }
    clearOutput(output);
    leaveIOProcContext(context);
    return noErr;
}
OSStatus PCMBridgeGatedOutputIOProc(AudioDeviceID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *rawContext) {
    PCMIOProcContext *context = rawContext;
    if (!context) { clearOutput(output); return noErr; }
    PCMBridge *b = enterIOProcContext(context);
    if (b && !context->capture) {
        OSStatus status = PCMBridgeOutputIOProc(device, now, input, inputTime, output, outputTime,
                                                PCMBridgeOutputContext(b, context->outputIndex));
        leaveIOProcContext(context);
        return status;
    }
    clearOutput(output);
    leaveIOProcContext(context);
    return noErr;
}
