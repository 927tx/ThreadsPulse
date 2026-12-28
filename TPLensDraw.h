#ifndef TPLensDraw_h
#define TPLensDraw_h

#include <math.h>
#include <stddef.h>
#include <stdint.h>

// Draws the lens that follows the finger along the glass tab bar: the filled icons under it, larger
// and bent along its rim, a strip of the page where it sticks out of the bar, and the light on its edge.
// The numbers are measured on a recording of iOS 26 in dark mode. Plain C on a small picture (about
// 100 x 70 points), so it looks the same on every system, needs nothing private and can be checked
// off the device.

static const float kTPLensZoom = 1.2f;      // icons under the lifted lens
static const float kTPLensRound = 35;       // radius of its ends before it is stretched; the lengths below are in the same points
static const float kTPLensRim = 13;         // along the edge, where the picture bends
static const float kTPLensPull = 9.8f;     // icons at the very edge are taken from this much further inside
static const float kTPLensSpread = 0.9f;    // how far the colours slip apart along the edge there

typedef struct {
    float width, height;            // the capsule, in points; its top left corner is 0, 0
    float x, y, w, h;               // the lens on it: centre and size, in points
    float round;                    // how wide its ends are; stretching it stretches them too
    float lift;                     // 0 = icons at their usual size, 1 = larger
    float look;                     // 0 = looks like the mark at rest, 1 = like glass
    float fine;                     // pixels per point of what is drawn
    int dark;
    // The filled icons as they stand on the capsule, each drawn kTPLensZoom times larger around its
    // own centre. BGRA, premultiplied, kept in the capsule's size, `scale` pixels per point.
    float scale;
    const uint8_t *icons;
    int iconsWidth, iconsHeight;
    size_t iconsStride;
    float reach;                    // no icon in that picture goes further from its centre than this, in pixels
    const float *centers;           // for each column of `icons`: the centre of the tab it belongs to, in pixels
    // What is behind the bar and around it, in the same format; NULL: only the page's own colour.
    const uint8_t *page;
    int pageWidth, pageHeight;
    size_t pageStride;
    float pageX, pageY, pageXScale, pageYScale;   // the capsule's corner in it, and its pixels per point
} TPLensInput;

// Fills `centers` (one entry per column of the icon picture) from the middles of the tabs, in points
// and in any order.
static inline void TPLensFillCenters(float *centers, int columns, const float *tabs, int count, float scale) {
    for (int c = 0; c < columns; c++) {
        float best = -1e6f;
        for (int i = 0; i < count; i++) {
            float at = tabs[i] * scale;
            if (fabsf(at - c) < fabsf(best - c)) best = at;
        }
        centers[c] = best;
    }
}

static inline float TPLensClamp(float v) { return v < 0 ? 0 : v > 1 ? 1 : v; }
// A soft line of the given half width around `at`.
static inline float TPLensLine(float v, float at, float half) { return TPLensClamp(1 - fabsf(v - at) / half); }

typedef float TPLensColor __attribute__((ext_vector_type(4)));    // b g r a, from 0 to 1, premultiplied

static inline TPLensColor TPLensPixel(const uint8_t *p) { return (TPLensColor){ p[0], p[1], p[2], p[3] }; }

// A picture between its pixels; `x` and `y` must be inside it.
static inline TPLensColor TPLensBlend(const uint8_t *picture, size_t stride, float x, float y) {
    int ix = (int)x, iy = (int)y;
    const uint8_t *a = picture + iy * stride + ix * 4, *b = a + stride;
    float fx = x - ix, fy = (y - iy) / 255, gy = 1.0f / 255 - fy;
    return (TPLensPixel(a) * (1 - fx) + TPLensPixel(a + 4) * fx) * gy + (TPLensPixel(b) * (1 - fx) + TPLensPixel(b + 4) * fx) * fy;
}

// The icon picture at a point of the capsule (in pixels). `back` undoes the part of the zoom the lens
// hasn't reached yet.
static inline TPLensColor TPLensPick(const TPLensInput *in, float x, float y, float back) {
    TPLensColor none = { 0, 0, 0, 0 };
    if (!(x >= 0 && x < in->iconsWidth)) return none;
    float middle = in->iconsHeight * 0.5f, center = in->centers[(int)x];
    float dx = (x - center) * back, dy = (y - middle) * back;
    if (fabsf(dx) > in->reach || fabsf(dy) > in->reach) return none;
    x = center + dx - 0.5f;
    y = middle + dy - 0.5f;
    if (!(x >= 0 && y >= 0 && x < in->iconsWidth - 1 && y < in->iconsHeight - 1)) return none;
    return TPLensBlend(in->icons, in->iconsStride, x, y);
}

// One colour (0 blue, 1 green, 2 red) of the page at a point of the capsule, in points.
static inline float TPLensPage(const TPLensInput *in, float x, float y, int color) {
    float plain = in->dark ? 0.063f : 1;
    if (!in->page) return plain;
    x = in->pageX + x * in->pageXScale - 0.5f;
    y = in->pageY + y * in->pageYScale - 0.5f;
    if (!(x >= 0 && y >= 0 && x < in->pageWidth - 1 && y < in->pageHeight - 1)) return plain;
    TPLensColor page = TPLensBlend(in->page, in->pageStride, x, y);
    return page[color] + plain * (1 - page[3]);
}

// How far a point is inside the capsule, in points; negative outside.
static inline float TPLensInBar(const TPLensInput *in, float x, float y) {
    float r = (in->width < in->height ? in->width : in->height) / 2;
    float ax = fmaxf(fabsf(x - in->width / 2) - (in->width / 2 - r), 0), ay = fmaxf(fabsf(y - in->height / 2) - (in->height / 2 - r), 0);
    return r - sqrtf(ax * ax + ay * ay);
}

static inline void TPLensPut(uint8_t *p, TPLensColor color) {
    color = color * 255 + 0.5f;
    for (int c = 0; c < 4; c++) p[c] = (uint8_t)color[c];
}

// Draws columns x rows pixels, BGRA premultiplied. Their top left corner is at `left`, `top` on the capsule.
static inline void TPLensDraw(const TPLensInput *in, float left, float top, uint8_t *pixels, int columns, int rows, size_t stride) {
    float look = TPLensClamp(in->look), scale = in->scale;
    float back = kTPLensZoom / (1 + (kTPLensZoom - 1) * TPLensClamp(in->lift));
    float shade = in->dark ? 0.45f - 0.11f * look : 0.07f - 0.03f * look;   // black over the bar
    float bar = in->dark ? 0.27f : 0.97f;
    float ry = in->h / 2, rx = fminf(in->round, in->w / 2), flat = in->w / 2 - rx;
    float calm = 1 - (look > 0 ? kTPLensRim : 2) / kTPLensRound;            // further in than this nothing bends
    for (int row = 0; row < rows; row++) {
        uint8_t *p = pixels + row * stride;
        float y = top + (row + 0.5f) / in->fine, py = y * scale, v = (y - in->y) / ry;
        for (int column = 0; column < columns; column++, p += 4) {
            float x = left + (column + 0.5f) / in->fine, px = x * scale, u = x - in->x;
            u = fabsf(u) > flat ? (u - copysignf(flat, u)) / rx : 0;
            float out = u * u + v * v;                                      // 1 = on the edge
            if (out < calm * calm) {
                TPLensColor icon = TPLensPick(in, px, py, back);
                icon[3] += (1 - icon[3]) * shade;
                TPLensPut(p, icon);
                continue;
            }
            out = sqrtf(out);
            float cover = TPLensClamp((1 - out) * out / sqrtf(u * u / (rx * rx) + v * v / (ry * ry)) * in->fine + 0.5f);
            if (cover == 0) { p[0] = p[1] = p[2] = p[3] = 0; continue; }

            // From here on in the lens's own points, as if it weren't stretched: `depth` below its edge.
            float depth = fmaxf(1 - out, 0) * kTPLensRound, steep = v * v / (out * out);   // 0 = at its sides, 1 = top and bottom
            float nx = u / out * rx / kTPLensRound, ny = v / out * ry / kTPLensRound;      // the way out, for one of those points
            float tx = v / out * rx / kTPLensRound, ty = -u / out * ry / kTPLensRound;     // along the edge
            TPLensColor ground = { 0, 0, 0, 0 };
            float covered = 0, end = 0;   // how much is page, and the bright edge of the bar
            if (depth < kTPLensRim && look > 0) {
                // The bar and the page: the edge shows what is right under it, spread over the first few points.
                float part = depth / kTPLensRim, push = look * (depth - kTPLensRim * part * part * sqrtf(part));
                float slip = 1.5f * look * kTPLensSpread * (1 - part), sx = x + nx * push, sy = y + ny * push;
                if (TPLensInBar(in, sx, sy) < 2 + slip) {
                    float glow = in->dark ? 0.03f + 0.05f * (1 - part) : 0.24f, dim = in->dark ? 0.55f : 0.75f;
                    for (int c = 0; c < 3; c++) {
                        float cx = sx + tx * slip * (1 - c), cy = sy + ty * slip * (1 - c), inside = TPLensInBar(in, cx, cy);
                        float page = TPLensClamp(0.5f - inside * 1.2f) * TPLensClamp(look * 1.5f);
                        if (page > 0) ground[c] = page * (TPLensPage(in, cx, cy, c) * dim + glow);
                        covered += page / 3;
                        end += TPLensLine(inside, 0.7f, 0.9f) / 3;
                    }
                }
            }
            float dark = 1 - (1 - shade) * (1 - covered);                   // how much of the bar is hidden

            float rim = depth < kTPLensRim ? look * (1 - depth / kTPLensRim) : 0;
            float bend = kTPLensPull * rim * sqrtf(rim) * scale, slip = kTPLensSpread * rim * scale, ix = px - nx * bend, iy = py - ny * bend;
            TPLensColor color;
            if (slip > 0.15f) {
                TPLensColor at[4];   // along the edge, from the red end to the blue one; each colour is spread over two of them
                for (int c = 0; c < 4; c++) at[c] = TPLensPick(in, ix + tx * slip * (c - 1.5f), iy + ty * slip * (c - 1.5f), back) * 0.5f;
                TPLensColor red = at[0] + at[1], green = at[1] + at[2], blue = at[2] + at[3];
                // One alpha has to serve three colours: what a colour lets through is filled in with the bar's grey.
                TPLensColor own = { blue[0], green[1], red[2], 0 }, through = 1 - (TPLensColor){ blue[3], green[3], red[3], 1 };
                float most = fmaxf(green[3], fmaxf(blue[3], red[3])), clear = (1 - most) * (1 - dark);
                color = own + through * ground + bar * (through * (1 - dark) - clear);
                color[3] = 1 - clear;
            } else {
                color = TPLensPick(in, ix, iy, back);
                float alpha = 1 - (1 - color[3]) * (1 - dark);
                color += (1 - color[3]) * ground;
                color[3] = alpha;
            }

            // Its edge: a fine dark line at the sides, light at the top and the bottom.
            float high = steep * steep, light, line = in->dark ? 0.15f : 0.55f, drawn;
            if (in->dark) {
                light = (0.02f + 0.20f * steep + 0.10f * covered) * TPLensLine(depth, 1.2f - 0.7f * high, 0.9f)
                      + 0.035f * steep * TPLensClamp(1 - depth / 5) + 0.07f * end;
                drawn = 0.95f * (1 - high) * TPLensLine(depth, 0.25f, 0.9f);
            } else {
                light = (0.20f + 0.40f * steep) * TPLensLine(depth, 1.6f, 1.2f);
                drawn = 0.35f * TPLensLine(depth, 0.4f, 0.8f);
            }
            light *= look;
            drawn *= look;
            color = (color * (1 - light) + light) * (1 - drawn);
            color += (TPLensColor){ line, line, line, 1 } * drawn;
            for (int c = 0; c < 4; c++) color[c] = TPLensClamp(color[c] < color[3] ? color[c] : color[3]) * cover;
            TPLensPut(p, color);
        }
    }
}

#endif
