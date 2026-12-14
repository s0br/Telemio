#include "motion.h"
#include <math.h>
#include <stdio.h>

#define SIZE(T, n) _Static_assert(sizeof(T) == n && _Alignof(T) == 8, #T)
#define FIELD(T, field, offset) _Static_assert(offsetof(T, field) == offset, #T "." #field)

_Static_assert(TELEMIO_MAX_FACES == 32 && TELEMIO_VOICE_WINDOW == 1600, "limits");
_Static_assert(TELEMIO_BROW == 0 && TELEMIO_EYE == 1 && TELEMIO_MOUTH == 2 && TELEMIO_OPENING == 3, "channels");
SIZE(TelemioDetection, 64);
FIELD(TelemioDetection, x, 0);
FIELD(TelemioDetection, y, 8);
FIELD(TelemioDetection, width, 16);
FIELD(TelemioDetection, height, 24);
FIELD(TelemioDetection, quality, 32);
FIELD(TelemioDetection, brow, 40);
FIELD(TelemioDetection, eye, 48);
FIELD(TelemioDetection, mouth, 56);
SIZE(TelemioReading, 24);
FIELD(TelemioReading, percent, 0);
FIELD(TelemioReading, onset, 8);
FIELD(TelemioReading, peak, 16);
SIZE(TelemioSample, 80);
FIELD(TelemioSample, id, 0);
FIELD(TelemioSample, brow, 8);
FIELD(TelemioSample, eye, 32);
FIELD(TelemioSample, mouth, 56);
SIZE(TelemioEventTiming, 32);
FIELD(TelemioEventTiming, onset, 0);
FIELD(TelemioEventTiming, confirmation, 8);
FIELD(TelemioEventTiming, peakTime, 16);
FIELD(TelemioEventTiming, peak, 24);
SIZE(TelemioShoulderPoint, 56);
FIELD(TelemioShoulderPoint, time, 0);
FIELD(TelemioShoulderPoint, leftY, 8);
FIELD(TelemioShoulderPoint, rightY, 16);
FIELD(TelemioShoulderPoint, centerX, 24);
FIELD(TelemioShoulderPoint, span, 32);
FIELD(TelemioShoulderPoint, faceY, 40);
FIELD(TelemioShoulderPoint, faceHeight, 48);
SIZE(TelemioVoicePoint, 104);
FIELD(TelemioVoicePoint, time, 0);
FIELD(TelemioVoicePoint, pitchHz, 8);
FIELD(TelemioVoicePoint, levelDB, 16);
FIELD(TelemioVoicePoint, jitterPercent, 24);
FIELD(TelemioVoicePoint, shimmerPercent, 32);
FIELD(TelemioVoicePoint, harmonicityDB, 40);
FIELD(TelemioVoicePoint, spectrum, 48);
FIELD(TelemioVoicePoint, flags, 96);

int main(void) {
    if (telemio_abi_version() != TELEMIO_ABI_VERSION) return 1;
    TelemioMotion *motion = telemio_create();
    TelemioDetection detection = {.width=.5, .height=.5, .quality=1};
    TelemioSample sample = {0};
    if (!motion || !telemio_process(motion, 0, &detection, 1, &sample) ||
        !sample.id || !isnan(sample.mouth.percent)) return 2;
    telemio_destroy(motion);
    TelemioVoice *voice = telemio_voice_create();
    float silence[TELEMIO_VOICE_WINDOW] = {0};
    TelemioVoicePoint point = {0};
    if (!voice || telemio_voice_push(voice, 0, silence, TELEMIO_VOICE_WINDOW, &point, 1) != 1 ||
        point.flags != 1 || !isnan(point.pitchHz) || fabs(point.time - .1) > 1e-6) return 3;
    telemio_voice_destroy(voice);
    printf("C/Rust ABI v%u verified\n", telemio_abi_version());
    return 0;
}
