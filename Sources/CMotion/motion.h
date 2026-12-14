#ifndef TELEMIO_MOTION_H
#define TELEMIO_MOTION_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { TELEMIO_ABI_VERSION = 1, TELEMIO_MAX_FACES = 32 };
uint32_t telemio_abi_version(void);
typedef struct TelemioMotion TelemioMotion;

typedef struct {
    double x, y, width, height;
    double quality, brow, eye, mouth;
} TelemioDetection;

typedef struct {
    double percent; // NaN while calibrating or unavailable
    double onset, peak; // NaN unless this sample confirms a new event
} TelemioReading;

typedef struct {
    uint64_t id; // 0 for an invalid box
    TelemioReading brow, eye, mouth;
} TelemioSample;

// Optional extension. The original sample and reading stay ABI compatible.
// A held movement records its strongest observation through confirmation.
// A return to baseline has not yet been observed at this point.
enum { TELEMIO_BROW = 0, TELEMIO_EYE = 1, TELEMIO_MOUTH = 2, TELEMIO_OPENING = 3 };
typedef struct {
    double onset, confirmation, peakTime, peak;
} TelemioEventTiming;
bool telemio_event_timing(const TelemioMotion *engine, uint64_t id, uint32_t channel,
                          TelemioEventTiming *output);

// One serially owned instance per source. The caller owns both arrays, each
// with count entries in detection order. Pass count=0 for a missed frame.
// Returns false on invalid arguments or a non-increasing timestamp.
TelemioMotion *telemio_create(void);
void telemio_destroy(TelemioMotion *engine);
// Drop baselines and pending events, preserving the source clock and ID counter.
void telemio_reset_tracks(TelemioMotion *engine);
// Retire just one temporary ID before assignment. Missing IDs are a no-op.
void telemio_retire_track(TelemioMotion *engine, uint64_t id);
bool telemio_process(TelemioMotion *engine, double seconds, const TelemioDetection *input,
                 size_t count, TelemioSample *output);
// True only on the frame confirming a sustained opening for this track.
bool telemio_sustained_opening(const TelemioMotion *engine, uint64_t id, TelemioReading *output);

// Distinct observations from one track, in seconds and normalized video coordinates.
typedef struct {
    double time, leftY, rightY, centerX, span, faceY, faceHeight;
} TelemioShoulderPoint;
// Vertical shoulder motion in cycles/minute. NaN for insufficient or ambiguous evidence.
double telemio_shoulder_rate(const TelemioShoulderPoint *points, size_t count);

// One serial stream of 16 kHz mono Float32 PCM. Restart on a backwards seek.
enum { TELEMIO_VOICE_WINDOW = 1600 };
typedef struct TelemioVoice TelemioVoice;
typedef struct {
    double time;    // end of the complete 100 ms window, in source seconds
    double pitchHz; // NaN when periodicity is inadequate
    double levelDB; // DC-removed RMS dBFS, NaN for silence or corrupt audio
    double jitterPercent, shimmerPercent, harmonicityDB; // NaN outside quality gates
    float spectrum[12]; // normalized log-band energy or NaN, kept in memory
    uint32_t flags; // 1 digital zero, 2 clipped, 4 invalid PCM
} TelemioVoicePoint;

TelemioVoice *telemio_voice_create(void);
void telemio_voice_destroy(TelemioVoice *stream);
// Returns the number written. Supply capacity >= ceil(count / TELEMIO_VOICE_WINDOW).
size_t telemio_voice_push(TelemioVoice *stream, double start, const float *samples,
                      size_t count, TelemioVoicePoint *output, size_t capacity);
#endif
