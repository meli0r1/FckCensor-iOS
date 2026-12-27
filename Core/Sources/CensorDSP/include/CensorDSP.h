#ifndef CENSOR_DSP_H
#define CENSOR_DSP_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FCKEQ_MAX_BANDS 18
#define FCKEQ_MAX_CHANNELS 8

enum FCKEQFilterType {
    FCKEQBell = 0, FCKEQLowShelf = 1, FCKEQHighShelf = 2,
    FCKEQLowPass = 3, FCKEQHighPass = 4
};

/* The render thread publishes a snapshot once per processed PCM block. The
   control thread may read it without locks; zero means silence/no sample yet. */
typedef struct FCKAudioLevels {
    float energy;
    float bass;
    float beat;
    uint32_t sequence;
} FCKAudioLevels;

/* Lifetime-only counters for checking the complete AVFoundation render path.
   Reset/unprepare clear current levels but deliberately preserve diagnostics.
   Values are sampled independently while the render thread may advance them. */
typedef struct FCKAudioMeterDiagnostics {
    uint32_t processedBlocks;
    float peakEnergy;
    float peakBass;
    uint32_t sourceErrors;
    int32_t lastSourceError;
    uint32_t prepareCount;
    uint32_t unprepareCount;
} FCKAudioMeterDiagnostics;

typedef struct FCKEQBand {
    int32_t type;
    float frequency;
    float gain;
    float q;
    uint32_t dynamicEnabled;
    float threshold;
    float ratio;
    float attackMS;
    float releaseMS;
} FCKEQBand;

/* Creation/destruction and configuration happen outside the render callback.
   Configure has one control-thread writer; Prepare/Reset/Process have one
   render-thread consumer. Configure and rendering may run concurrently. */
void *FCKEQCreate(void);
void FCKEQDestroy(void *state);
void FCKEQConfigure(void *state, const FCKEQBand *bands, uint32_t count,
                    float preampDB, bool enabled);
void FCKEQPrepare(void *state, double sampleRate);
void FCKEQReset(void *state);
/* Control-thread reset request; the render thread consumes it at a block boundary. */
void FCKEQRequestReset(void *state);
bool FCKEQIsUnsupported(void *state);
FCKAudioLevels FCKEQReadAudioLevels(void *state);
FCKAudioMeterDiagnostics FCKEQReadAudioMeterDiagnostics(void *state);
/* Tap callbacks only: lock-free observations of source failures and lifecycle.
   A successful source read (status zero) leaves the last failure intact. */
void FCKEQRecordSourceError(void *state, int32_t status);
void FCKEQUnprepare(void *state);
void FCKEQProcessInterleaved(void *state, float *samples, uint32_t frames, uint32_t channels);
void FCKEQProcessPlanar(void *state, float * const *buffers, uint32_t frames, uint32_t channels);

/* Apple AudioBufferList adapter. Keeping this bridge in C avoids building an
   Array or retaining a Swift object on the real-time render thread. Other
   platforms can use the interleaved/planar entry points directly. */
void FCKEQSetPCMFormat(void *state, double sampleRate, uint32_t channels,
                       bool nonInterleaved, bool supported);
void FCKEQProcessAudioBufferList(void *state, void *bufferList, uint32_t frames);

#ifdef __cplusplus
}
#endif
#endif
