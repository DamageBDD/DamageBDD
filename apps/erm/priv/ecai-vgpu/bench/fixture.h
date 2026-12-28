// SPDX-License-Identifier: Apache-2.0
// Same level and scalar reference as client.c.
// Frozen 34-emitter fixture from Rift Foundry's 25 by 25 level (32 units/cell).
typedef struct { int32_t x, y, radius, blue; } Light;
_Static_assert(sizeof(Light) == 16, "PTX light stride");
static const Light lights[] = {
    {112, 560, 128, 1}, {688, 560, 128, 1}, {400, 144, 128, 1},
    {304,  48,  96, 0}, {336,  48,  96, 0}, {464,  48,  96, 0},
    {496,  48,  96, 0}, {304,  80,  96, 0}, {336,  80,  96, 0},
    {464,  80,  96, 0}, {496,  80,  96, 0}, {240, 272,  96, 0},
    {560, 272,  96, 0}, {240, 304,  96, 0}, {560, 304,  96, 0},
    {144, 336,  96, 0}, {400, 336,  96, 0}, {656, 336,  96, 0},
    {144, 368,  96, 0}, {656, 368,  96, 0}, {208, 496,  96, 0},
    {240, 496,  96, 0}, {560, 496,  96, 0}, {592, 496,  96, 0},
    {304, 624,  96, 0}, {496, 624,  96, 0}, {400,  16, 160, 1},
    { 80, 176,  96, 0}, {720, 176,  96, 0}, {304, 528,  96, 0},
    {496, 528,  96, 0}, {400, 672,  64, 1}, {112, 704,  96, 0},
    {688, 704,  96, 0}
};

enum { COUNT = sizeof lights / sizeof lights[0], PIXELS = 800 * 800, BLOCK = 256 };

static uint32_t reference(int x, int y) {
    uint32_t red = 0, blue = 0;
    for (int j = 0; j < COUNT; ++j) {
        const Light *l = &lights[j];
        int dx = x - l->x, dy = y - l->y, r2 = l->radius * l->radius;
        int remaining = r2 - dx*dx - dy*dy;
        if (remaining > 0) {
            uint32_t glow = (126 * remaining) / r2;
            if (l->blue) blue += glow;
            else red += glow;
        }
    }
    return ((red < 190 ? red : 190) << 8) | (blue < 180 ? blue : 180);
}
