#ifndef PCMBridge_h
#define PCMBridge_h
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct PCMBridge PCMBridge;
typedef struct PCMIOProcContext PCMIOProcContext;
// One channel in the actual HAL AudioBufferList, resolved before starting IO.
typedef struct {
    uint32_t buffer;
    uint32_t channel;
    AudioStreamBasicDescription format;
} PCMChannel;
typedef struct {
    uint64_t callbacks, inputFrames, nonSilentFrames;
    uint64_t underrunFrames, overflowFrames, invalidBuffers;
    uint64_t firstCallbacks, secondCallbacks, firstFrames, secondFrames;
    uint64_t firstNonSilentFrames, secondNonSilentFrames;
} PCMBridgeStats;
// Gain limits shared by C validation, the Swift engine and native controls.
enum {
    PCMEqualizerBassMinimumGainDB = -6,
    PCMEqualizerMidMinimumGainDB = -12,
    PCMEqualizerTrebleMinimumGainDB = -12,
    PCMEqualizerMaximumGainDB = 6
};
// Independent three-band EQ for one physical output. Bass accepts -6...+6 dB;
// Mid/Treble accept -12...+6 dB. Fixed centers are 120 Hz (low shelf), 1 kHz (Q 0.707
// peaking) and 8 kHz (high shelf, clamped below 0.45 * output rate as needed).
typedef struct {
    bool enabled;
    double bassDB, midDB, trebleDB;
} PCMEqualizerSettings;

// Independent optional fourth-order low-pass for one output slot.
enum { PCMLowPassMinimumCutoffHz = 60, PCMLowPassMaximumCutoffHz = 400,
       PCMLowPassCutoffStepHz = 5, PCMLowPassDefaultCutoffHz = 150 };
typedef struct {
    bool enabled;
    double cutoffHz;
} PCMLowPassSettings;

bool PCMChannelIsSupported(PCMChannel channel);
// One producer and exactly one consumer per output. All storage and sinc tables are
// prepared here. Rates come from the mapped streams, never the aggregate nominal rate.
PCMBridge * _Nullable PCMBridgeCreate(PCMChannel leftIn, PCMChannel rightIn,
    PCMChannel firstLeft, PCMChannel firstRight, bool firstMono,
    PCMChannel secondLeft, PCMChannel secondRight, bool secondMono,
    uint32_t capacity, uint32_t targetFrames, uint32_t maxCallbackFrames);
// Control-thread only. Source-domain frames, nearest integer with half frames rounded
// up; accepts finite 0...1000 ms and supported source rates (8...192 kHz).
// On failure the destination is unchanged.
bool PCMDelayFramesForMilliseconds(double milliseconds, double sourceRate, uint32_t * _Nonnull frames);
// Both delays are validated before changing either. Capacity must be strictly greater
// than targetFrames + max(delayFrames) + 128 FIR frames + maxCallbackFrames.
// Success resets the timeline/counters, retaining the baseline reserve, rates and sinc
// tables. The legacy constructor defaults to zero additional delay on both outputs.
bool PCMBridgeConfigureDelays(PCMBridge * _Nonnull bridge, double firstMilliseconds, double secondMilliseconds);
// Control-thread only. Configure while all callbacks using this bridge are
// stopped and joined. Coefficients are prepared for this output's sample rate;
// changing settings clears only this output's stereo filter history. Defaults
// to disabled/flat. Enabled non-flat processing hard-clips to [-1, 1]; clipping
// may occur on peaks. Disabled and flat settings preserve PCM unchanged; Flat
// is enabled=true with bassDB, midDB and trebleDB all zero.
bool PCMBridgeConfigureEqualizer(PCMBridge * _Nonnull bridge, uint32_t outputIndex,
    PCMEqualizerSettings settings);
// Control-thread only; all callbacks must be stopped and joined. The cutoff must
// be a finite exact multiple of 5 Hz in 60...400, even while disabled. Invalid
// settings leave configuration and history untouched. Defaults: disabled, 150 Hz.
// Active LP follows EQ and precedes mono fold-down/output conversion. Non-finite
// input clears that channel's history; active input and output are bounded to +/-1.
// Filtering has frequency-dependent phase/group delay, but no added buffering.
bool PCMBridgeConfigureLowPass(PCMBridge * _Nullable bridge, uint32_t outputIndex,
    PCMLowPassSettings settings);
// Control-thread only, while callbacks are stopped and joined. On failure, *settings
// is unchanged. Reports the stored configuration, not an engine-applied snapshot.
bool PCMBridgeGetLowPassSettings(const PCMBridge * _Nullable bridge, uint32_t outputIndex,
    PCMLowPassSettings * _Nullable settings);
// Retains configured delays/EQ/low-pass and rendering gate, clears PCM, cursors, servo,
// filter histories and counters.
// Configure/Reset/Destroy require ALL capture/output callbacks stopped and joined;
// renderingEnabled=false alone is NOT a synchronization barrier. Never call from IO.
void PCMBridgeReset(PCMBridge * _Nonnull bridge);
void * _Nullable PCMBridgeOutputContext(PCMBridge * _Nonnull bridge, uint32_t index);
void PCMBridgeDestroy(PCMBridge * _Nonnull bridge);
void PCMBridgeSetRenderingEnabled(PCMBridge * _Nonnull bridge, bool enabled);
// Production HAL callbacks use stable contexts instead of pointers into PCMBridge.
// Disable is realtime-safe; DetachBridge succeeds only after all entered callbacks
// have left. Lost-device contexts may be retained as inert process-lifetime tombstones.
PCMIOProcContext * _Nullable PCMIOProcContextCreateCapture(PCMBridge * _Nonnull bridge);
PCMIOProcContext * _Nullable PCMIOProcContextCreateOutput(PCMBridge * _Nonnull bridge, uint32_t index);
void PCMIOProcContextDisable(PCMIOProcContext * _Nonnull context);
uint32_t PCMIOProcContextInFlight(const PCMIOProcContext * _Nonnull context);
bool PCMIOProcContextDetachBridge(PCMIOProcContext * _Nonnull context);
void PCMIOProcContextDestroy(PCMIOProcContext * _Nonnull context);
void PCMIOProcContextRetainTombstone(PCMIOProcContext * _Nonnull context);
PCMBridgeStats PCMBridgeGetStats(const PCMBridge * _Nonnull bridge);
OSStatus PCMBridgeCaptureIOProc(AudioDeviceID device, const AudioTimeStamp * _Nonnull now,
    const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
    AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
OSStatus PCMBridgeOutputIOProc(AudioDeviceID device, const AudioTimeStamp * _Nonnull now,
    const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
    AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
OSStatus PCMBridgeGatedCaptureIOProc(AudioDeviceID device, const AudioTimeStamp * _Nonnull now,
    const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
    AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
OSStatus PCMBridgeGatedOutputIOProc(AudioDeviceID device, const AudioTimeStamp * _Nonnull now,
    const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
    AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
#endif
