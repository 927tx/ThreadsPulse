#ifndef TPLensMotion_h
#define TPLensMotion_h

#include <math.h>

// How the mark of the selected tab moves while a finger is on the tab bar: it lifts off as a lens,
// follows the finger, gives like a drop when its speed changes, and lands on a tab. The numbers are
// fitted to a recording of the system's own tab bar on iOS 26. Plain C, so it can be run off the device.
typedef struct {
    double x, speed;                // middle of the lens, in points
    double lift, liftSpeed;         // 0 = flat on the bar, 1 = lifted
    double look;                    // 0 = looks like the mark at rest, 1 = like glass; fades more slowly than it comes down
    double pace;                    // how fast it has been going lately
    double stretch, stretchSpeed;   // above 0 wider and lower, below 0 narrower and taller
    double lean;                    // how far the finger has pulled the bar along with it, in points
    int caught, landed;             // it has reached the finger, or the last stretch to its tab (2: coming in fast)
} TPLensState;

static inline double TPLensLimit(double v, double low, double high) { return v < low ? low : v > high ? high : v; }

// One small step of `dt` seconds towards `target`. `held`: a finger is on the bar.
static inline void TPLensStep(TPLensState *s, double target, int held, double dt) {
    double away = fabs(target - s->x);
    if (held) {
        s->landed = 0;
        // A lens that has to travel first glides over; once it is under the finger it stays there.
        if (away < 14) s->caught = 1;
    } else {
        s->caught = 0;
        if (!s->landed && away < 30) {   // the faster it comes in, the more it wobbles
            s->landed = fabs(s->speed) > 500 ? 2 : 1;
            s->stretchSpeed -= 1.5 + 4.5 * TPLensLimit((s->pace - 200) / 600, 0, 1);
        }
    }
    double pull = held ? (s->caught ? 70 : 24) : s->landed == 1 ? 10.4 : 16, brake = held || s->landed == 2 ? 0.92 : 0.75;
    double before = fabs(s->speed);
    s->speed += (pull * pull * (target - s->x) - 2 * brake * pull * s->speed) * dt;
    s->x += s->speed * dt;
    s->pace += (fabs(s->speed) - s->pace) * dt / 0.065;

    // Without a finger it stays up while it travels and comes down on the last stretch.
    double up = held ? 1 : TPLensLimit((away - 14) / 40, 0, 1), rate = up > s->lift ? 34 : 38;
    s->liftSpeed += (rate * rate * (up - s->lift) - 2 * 0.9 * rate * s->liftSpeed) * dt;
    s->lift += s->liftSpeed * dt;
    s->look += (up - s->look) * dt / (up > s->look ? 0.035 : 0.085);

    // In the air getting faster squeezes it and slowing down stretches it; on the bar it swings slowly back.
    double swing = s->landed ? 8.1 : 26.8, calm = s->landed ? 0.45 : 0.28, rest = s->landed ? 0 : s->pace * 0.0001;
    if (!s->landed) s->stretchSpeed -= 0.0039 * (fabs(s->speed) - before);
    s->stretchSpeed += (swing * swing * (rest - s->stretch) - 2 * calm * swing * s->stretchSpeed) * dt;
    s->stretch += s->stretchSpeed * dt;
}

// Moves on by `time` seconds in small steps, so a late frame doesn't upset it.
static inline void TPLensAdvance(TPLensState *s, double target, int held, double time) {
    int steps = (int)ceil(TPLensLimit(time, 0, 0.25) * 480);
    for (int i = 0; i < steps; i++) TPLensStep(s, target, held, TPLensLimit(time, 0, 0.25) / steps);
}

static inline int TPLensAtRest(const TPLensState *s, double target, int held) {
    return fabs(target - s->x) < 0.2 && fabs(s->speed) < 2 && fabs(s->lift - (held ? 1 : 0)) < 0.004 && fabs(s->liftSpeed) < 0.05 &&
           fabs(s->look - (held ? 1 : 0)) < 0.004 && s->pace < 12 && fabs(s->stretch) < 0.004 && fabs(s->stretchSpeed) < 0.04;
}

// Its size for that state: `flat` is the size of the mark at rest, `lens` that of the lifted lens.
// It is a little smaller while it moves a lot.
static inline void TPLensSize(const TPLensState *s, double flatWidth, double flatHeight, double lensWidth, double lensHeight,
                              double *width, double *height) {
    double give = TPLensLimit(s->stretch, -0.4, 0.4), size = 1 - 0.05 * TPLensLimit(s->lift, 0, 1) * TPLensLimit(s->pace / 600, 0, 1);
    *width  = (flatWidth  + (lensWidth  - flatWidth)  * s->lift) * size * exp(give / 2);
    *height = (flatHeight + (lensHeight - flatHeight) * s->lift) * size * exp(-give / 2);
}

#endif
