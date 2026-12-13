#ifndef LIETOME_MOTION_H
#define LIETOME_MOTION_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { LTM_MAX_FACES = 32 };
typedef struct LTMMotion LTMMotion;

typedef struct {
    double x, y, width, height;
    double quality, brow, eye, mouth;
} LTMDetection;

typedef struct {
    double percent; // NaN while calibrating or unavailable
    double onset, peak; // NaN unless this sample confirms a new event
} LTMReading;

typedef struct {
    uint64_t id; // 0 for an invalid box
    LTMReading brow, eye, mouth;
} LTMSample;

// One serially owned instance per source. The caller owns both arrays, each
// with count entries in detection order. Pass count=0 for a missed frame.
// Returns false on invalid arguments or a non-increasing timestamp.
LTMMotion *ltm_create(void);
void ltm_destroy(LTMMotion *engine);
// Drop baselines and pending events, preserving the source clock and ID counter.
void ltm_reset_tracks(LTMMotion *engine);
bool ltm_process(LTMMotion *engine, double seconds, const LTMDetection *input,
                 size_t count, LTMSample *output);
// True only on the frame confirming a sustained opening for this track.
bool ltm_sustained_opening(const LTMMotion *engine, uint64_t id, LTMReading *output);

// Distinct observations from one track, in seconds and normalized video coordinates.
typedef struct {
    double time, leftY, rightY, centerX, span, faceY, faceHeight;
} LTMShoulderPoint;
// Vertical shoulder motion in cycles/minute. NaN for insufficient or ambiguous evidence.
double ltm_shoulder_rate(const LTMShoulderPoint *points, size_t count);

// One serial stream of 16 kHz mono Float32 PCM. Restart on a backwards seek.
enum { LTM_VOICE_WINDOW = 1600 };
typedef struct LTMVoice LTMVoice;
typedef struct {
    double time;    // end of the complete 100 ms window, in source seconds
    double pitchHz; // NaN when periodicity is inadequate
    double levelDB; // DC-removed RMS dBFS, NaN for silence or corrupt audio
    double jitterPercent, shimmerPercent, harmonicityDB; // NaN outside quality gates
    float spectrum[12]; // normalized log-band energy or NaN, kept in memory
} LTMVoicePoint;

LTMVoice *ltm_voice_create(void);
void ltm_voice_destroy(LTMVoice *stream);
// Returns the number written. Supply capacity >= ceil(count / LTM_VOICE_WINDOW).
size_t ltm_voice_push(LTMVoice *stream, double start, const float *samples,
                      size_t count, LTMVoicePoint *output, size_t capacity);
#endif
