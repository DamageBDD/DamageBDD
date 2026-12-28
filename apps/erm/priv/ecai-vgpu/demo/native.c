// SPDX-License-Identifier: Apache-2.0
/* Native software presentation and input. All UI overlays and sound effects
 * are local to this file. Neither can alter a replay's framebuffer or state. */
#include "sdl2_abi.h"
#include "game.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int enabled(const char *name) {
    const char *s = getenv(name);
    return s && *s && strcmp(s, "0");
}

/* Short, monophonic per-effect voices. Samples are prepared off the audio
 * thread. The mixer never locks, allocates or reads the simulation. */
enum { RATE = 24000, EFFECTS = 7 };
static struct {
    int16_t pcm[RATE];
    int pos, size;
} voice[EFFECTS];

static void make_fx(void) {
    static const int ms[EFFECTS] = {230, 82, 400, 300, 145, 350, 720};
    static const int start_hz[EFFECTS] = {340, 1290, 220, 95, 460, 145, 160};
    static const int end_hz[EFFECTS] = {36, 300, 30, 39, 1550, 85, 970};
    static const int grit[EFFECTS] = {72, 27, 60, 48, 1, 80, 7};
    uint32_t rng = 912773;
    for (int s = 0; s < EFFECTS; ++s) {
        int n = RATE * ms[s] / 1000, low = 0;
        voice[s].size = voice[s].pos = n;
        uint32_t phase = 0;
        for (int i = 0; i < n; ++i) {
            int env = (n-i)*256/n;
            int hz = end_hz[s] + (start_hz[s]-end_hz[s])*env*env/65536;
            phase += (uint32_t)(((uint64_t)hz << 32) / RATE);
            int tri = abs((int)(phase >> 23)-256)-128;
            rng = rng * 1664525u + 1013904223u;
            int noise = (int)(rng >> 24)-128;
            low += (noise-low)/(s == 3 ? 12 : 4);
            if (s == 0 && i < RATE/32) low = noise;
            int v = tri*(100-grit[s]) + low*grit[s];
            if (s == 5 && i > n/10 && i < n/2) v /= 6;
            if (s == 0 || s == 1 || s == 2) env = env*env/256;
            if (i < 24) env = env*i/24;
            voice[s].pcm[i] = (int16_t)(v*env/256);
        }
    }
}

static void mix(void *ctx, Uint8 *stream, int bytes) {
    (void)ctx;
    int16_t *out = (int16_t *)stream;
    for (int i = 0; i < bytes/2; ++i) {
        int v = 0;
        for (int s = 0; s < EFFECTS; ++s)
            if (voice[s].pos < voice[s].size) v += voice[s].pcm[voice[s].pos++];
        out[i] = (int16_t)(v < -32768 ? -32768 : v > 32767 ? 32767 : v);
    }
}

static SDL_AudioDeviceID audio_init(void) {
    if (enabled("ECAI_MUTE") || SDL_InitSubSystem(SDL_INIT_AUDIO)) return 0;
    SDL_AudioSpec spec = {0};
    spec.freq = RATE;
    spec.channels = 1;
    spec.format = AUDIO_S16SYS;
    spec.samples = 512;
    spec.callback = mix;
    make_fx();
    SDL_AudioDeviceID device = SDL_OpenAudioDevice(NULL, 0, &spec, NULL, 0);
    if (device) SDL_PauseAudioDevice(device, 0);
    return device;
}

static void trigger(SDL_AudioDeviceID device, int flags) {
    if (!device || !flags) return;
    SDL_LockAudioDevice(device);
    for (int i = 0; i < EFFECTS; ++i)
        if (flags & (1 << i)) voice[i].pos = 0;
    SDL_UnlockAudioDevice(device);
}

static SDL_Rect viewport(int w, int h) {
    int x = w, y = h;
    if (w*HEIGHT > h*WIDTH) x = h*WIDTH/HEIGHT;
    else y = w*HEIGHT/WIDTH;
    if (x < 1) x = 1;
    if (y < 1) y = 1;
    return (SDL_Rect){(w-x)/2, (h-y)/2, x, y};
}

static const int binding[256] = {
    [SDL_SCANCODE_W] = FORWARD, [SDL_SCANCODE_UP] = FORWARD,
    [SDL_SCANCODE_S] = BACK, [SDL_SCANCODE_DOWN] = BACK,
    [SDL_SCANCODE_A] = LEFT, [SDL_SCANCODE_D] = RIGHT,
    [SDL_SCANCODE_LEFT] = TURNL, [SDL_SCANCODE_RIGHT] = TURNR,
    [SDL_SCANCODE_SPACE] = FIRE, [SDL_SCANCODE_E] = USE,
    [SDL_SCANCODE_LSHIFT] = SPRINT, [SDL_SCANCODE_RSHIFT] = SPRINT,
    [SDL_SCANCODE_RETURN] = START, [SDL_SCANCODE_KP_ENTER] = START,
    [SDL_SCANCODE_ESCAPE] = PAUSE, [SDL_SCANCODE_M] = MAP, [SDL_SCANCODE_B] = TOGGLE
};
enum { MOVE_PAD = -1, LOOK_PAD = -2, FINGERS = 8 };
typedef struct {
    SDL_TouchID device;
    SDL_FingerID id;
    int action, x, y, x0, y0;
} Finger;
typedef struct {
    int held[256], mouse, tap;
    double turn;
    Finger finger[FINGERS];
} Controls;

static int menu_button(void) { return mode == 2 ? PAUSE : START; }

static void touch(Controls *in, SDL_Window *window, SDL_TouchFingerEvent ev) {
    int w, h;
    SDL_GetWindowSize(window, &w, &h);
    SDL_Rect r = viewport(w,h);
    int x = (int)(((double)ev.x*w-r.x)*WIDTH/r.w);
    int y = (int)(((double)ev.y*h-r.y)*HEIGHT/r.h);
    for (int i = 0; i < FINGERS; ++i) {
        Finger *f = &in->finger[i];
        if (ev.type == SDL_FINGERDOWN && !f->action) {
            if (mode != 1) { in->tap |= menu_button(); return; }
            int action;
            if (y < 81 && x > WIDTH-80) action = PAUSE;
            else if (y < 81 && x < 57) action = MAP;
            else if (y < 81 && x < 107) action = TOGGLE;
            else if (x < WIDTH/2) action = MOVE_PAD;
            else if (x > WIDTH-84 && y >= 148) action = FIRE;
            else if (x > WIDTH-149 && x <= WIDTH-84 && y >= 148) action = USE;
            else action = LOOK_PAD;
            *f = (Finger){ev.touchId, ev.fingerId, action, x,y,x,y};
            if (action > 0) in->tap |= action;
            return;
        }
        if (f->action && f->id == ev.fingerId && f->device == ev.touchId) {
            if (ev.type == SDL_FINGERUP) { f->action = 0; return; }
            if (f->action == LOOK_PAD || f->action == FIRE)
                in->turn += (double)ev.dx*w*WIDTH*3.5/r.w;
            f->x = x;
            f->y = y;
            return;
        }
    }
}

static int held_keys(const Controls *in) {
    int keys = in->mouse;
    for (int i = 0; i < 256; ++i) keys |= in->held[i];
    for (int i = 0; i < FINGERS; ++i) {
        const Finger *f = &in->finger[i];
        if (f->action > 0) keys |= f->action;
        if (f->action != MOVE_PAD) continue;
        int dx = f->x-f->x0, dy = f->y-f->y0;
        if (dy < -6) keys |= FORWARD;
        if (dy > 6) keys |= BACK;
        if (dx < -6) keys |= LEFT;
        if (dx > 6) keys |= RIGHT;
        if (abs(dx) > 24 || abs(dy) > 24) keys |= SPRINT;
    }
    return keys;
}

/* A separate display buffer keeps the touch overlay out of verification. */
static unsigned int display[WIDTH*HEIGHT];
static void point(int x, int y, unsigned int c) {
    if ((unsigned)x < WIDTH && (unsigned)y < HEIGHT) display[x+y*WIDTH] = c;
}
static void disc(int x, int y, int r, unsigned int ink) {
    for (int v = -r; v <= r; ++v) for (int u = -r; u <= r; ++u) {
        int d = u*u+v*v;
        if (d > r*r || (unsigned)(x+u) >= WIDTH || (unsigned)(y+v) >= HEIGHT) continue;
        unsigned int *p = &display[x+u+(y+v)*WIDTH];
        *p = d > (r-1)*(r-1) ? ink : (((*p >> 1) & 0x7f7f7f) + 0x070c13);
    }
}

static void pads(const Controls *in) {
    int keys = held_keys(in);
    unsigned int cyan = 0x8eeedf, amber = 0xffbe74;
    int cx = 56, cy = 186, dx = 0, dy = 0;
    for (int i = 0; i < FINGERS; ++i) {
        const Finger *f = &in->finger[i];
        if (f->action == MOVE_PAD) {
            cx = f->x0; cy = f->y0;
            dx = f->x-cx; dy = f->y-cy;
            int s = abs(dx) + abs(dy);
            if (s > 24) { dx = dx*24/s; dy = dy*24/s; }
        }
    }
    disc(cx,cy,34,cyan);
    disc(cx+dx,cy+dy,10,cyan);
    int fire = WIDTH-49, use = WIDTH-115;
    disc(fire,186,31,(keys & FIRE) ? 0xffffff : amber);
    disc(fire,186,10,amber);
    disc(use,186,20,(keys & USE) ? 0xffffff : cyan);
    disc(33,52,16,cyan);
    disc(81,52,16,cyan);
    disc(WIDTH-33,52,16,cyan);
    for (int n = -7; n <= 7; ++n) {
        point(use-4,186+n,cyan);
        if (abs(n) < 5) {
            point(use+n,179,cyan); point(use+n,186,cyan); point(use+n,193,cyan);
        }
        if (abs(n) >= 3) {
            point(fire+n,186,amber); point(fire,186+n,amber);
        }
        for (int k = 0; k < 2; ++k) {
            point(WIDTH-37+k,52+n,cyan); point(WIDTH-30+k,52+n,cyan);
        }
        point(33+n,46+abs(n)/2,cyan); point(33+n,56+abs(n)/2,cyan);
        for (int row = 0; row < 3; ++row)
            point(81+n,46+4*row+abs(n)/2,cyan);
        point(81+n,52-abs(n)/2,cyan);
        if (n >= -3) {
            point(26,52+n,cyan); point(40,52+n,cyan); point(33,49+n,cyan);
        }
    }
}

static int present(SDL_Window *win, SDL_Surface *frame, const Controls *in, int overlay) {
    int w, h;
    SDL_GetWindowSize(win, &w, &h);
    if (w <= 0 || h <= 0) return 0;
    SDL_Rect rect = viewport(w,h);
    SDL_Surface *dst = SDL_GetWindowSurface(win);
    if (!dst) return -1;
    memcpy(display,pixels,sizeof display);
    if (overlay && mode == 1) pads(in);
    if ((rect.w != w || rect.h != h) && SDL_FillRect(dst,NULL,0)) return -1;
    if (SDL_BlitScaled(frame,NULL,dst,&rect)) return -1;
    return SDL_UpdateWindowSurface(win);
}

static int run(SDL_Window *window, SDL_Surface *frame, SDL_AudioDeviceID device, int full) {
    Controls in = {0};
    int capture = 0, overlay = enabled("ECAI_TOUCH");
    const char *limit = getenv("ECAI_SMOKE_FRAMES");
    long remaining = limit ? strtol(limit,NULL,10) : 0;
    const int smoke = remaining > 0;
    init_game();
    const Uint64 rate = SDL_GetPerformanceFrequency();
    Uint64 last_time = SDL_GetPerformanceCounter(), budget = rate;
    while (1) {
        SDL_Event ev;
        while (SDL_PollEvent(&ev)) {
            switch (ev.type) {
            case SDL_QUIT: return 0;
            case SDL_WINDOWEVENT:
                if (ev.window.event == SDL_WINDOWEVENT_FOCUS_LOST) {
                    memset(&in,0,sizeof in);
                    if (mode == 1) in.tap = PAUSE;
                }
                break;
            case SDL_KEYDOWN:
            case SDL_KEYUP: {
                int code = ev.key.keysym.scancode, down = ev.type == SDL_KEYDOWN;
                if (ev.key.repeat) break;
                if (down && code == SDL_SCANCODE_Q) return 0;
                if (down && code == SDL_SCANCODE_F11 &&
                    SDL_SetWindowFullscreen(window,full ? 0 : SDL_WINDOW_FULLSCREEN_DESKTOP) == 0)
                    full = !full;
                if ((unsigned)code < 256) {
                    in.held[code] = down ? binding[code] : 0;
                    in.tap |= in.held[code];
                }
                break;
            }
            case SDL_MOUSEMOTION:
                if (mode == 1 && ev.motion.which != SDL_TOUCH_MOUSEID) in.turn += ev.motion.xrel * 1.6;
                break;
            case SDL_MOUSEBUTTONDOWN:
                if (ev.button.which != SDL_TOUCH_MOUSEID && ev.button.button == SDL_BUTTON_LEFT) {
                    if (mode == 1) { in.mouse = FIRE; in.tap |= FIRE; }
                    else in.tap |= menu_button();
                }
                break;
            case SDL_MOUSEBUTTONUP:
                if (ev.button.which != SDL_TOUCH_MOUSEID && ev.button.button == SDL_BUTTON_LEFT)
                    in.mouse = 0;
                break;
            case SDL_FINGERDOWN:
            case SDL_FINGERUP:
            case SDL_FINGERMOTION:
                overlay = 1;
                touch(&in,window,ev.tfinger);
                break;
            }
        }

        /* Count 60ths without integer tick rounding. Cap catch-up after a
         * long suspension so input remains responsive on a slower phone. */
        Uint64 now = SDL_GetPerformanceCounter();
        budget += (now-last_time)*60;
        last_time = now;
        if (budget < rate) { SDL_Delay(1); continue; }
        if (budget > 6*rate) budget = 6*rate;
        while (budget >= rate) {
            int before = mode;
            int turn = (int)in.turn;
            in.turn -= turn;
            int keys = held_keys(&in) | in.tap;
            in.tap = 0;
            if (smoke && mode == 0) keys |= START;
            step_game(keys,turn);
            trigger(device,sounds);
            if (mode != before) memset(&in,0,sizeof in);
            budget -= rate;
        }
        int want = mode == 1 && !overlay && !smoke;
        if (want != capture) {
            SDL_SetRelativeMouseMode(want ? SDL_TRUE : SDL_FALSE);
            capture = want;
        }
        draw_game();
        if (present(window,frame,&in,overlay)) return -1;
        if (smoke && --remaining == 0) return 0;
    }
}

int play(void) {
    int fail = 1;
    SDL_SetHint("SDL_FRAMEBUFFER_ACCELERATION","0");
    SDL_SetHint("SDL_TOUCH_MOUSE_EVENTS","0");
    if (SDL_Init(SDL_INIT_VIDEO)) {
        fprintf(stderr,"SDL video: %s\n",SDL_GetError());
        return 1;
    }
    int full = enabled("ECAI_FULLSCREEN");
    SDL_DisplayMode screen;
    int scale = 2;
    if (SDL_GetDesktopDisplayMode(0,&screen) == 0) {
        if (screen.w < 2*WIDTH || screen.h < 2*HEIGHT+48) scale = 1;
        else if (screen.w >= 4*WIDTH && screen.h >= 4*HEIGHT) scale = 3;
    }
    SDL_Window *window = SDL_CreateWindow("ECAI / Rift Foundry", SDL_WINDOWPOS_CENTERED,
        SDL_WINDOWPOS_CENTERED, WIDTH*scale, HEIGHT*scale, SDL_WINDOW_RESIZABLE |
        (full ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0));
    SDL_Surface *frame = SDL_CreateRGBSurfaceFrom(display,WIDTH,HEIGHT,32,
        WIDTH*4,0xff0000,0xff00,0xff,0);
    SDL_AudioDeviceID device = 0;
    if (window && frame) {
        device = audio_init();
        fail = run(window,frame,device,full) != 0;
    }
    if (fail) fprintf(stderr,"SDL presentation: %s\n",SDL_GetError());
    if (device) SDL_CloseAudioDevice(device);
    if (frame) SDL_FreeSurface(frame);
    if (window) SDL_DestroyWindow(window);
    SDL_Quit();
    return fail;
}
