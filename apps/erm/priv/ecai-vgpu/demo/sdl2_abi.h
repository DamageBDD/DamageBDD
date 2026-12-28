// SPDX-License-Identifier: Apache-2.0
/*
 * Optional SDL2 runtime-only declarations for 64-bit Linux. Use the official
 * development headers when present. No SDL code is embedded here.
 */
#ifndef SDL2_ABI_H
#define SDL2_ABI_H
#if defined(__has_include)
# if __has_include(<SDL2/SDL.h>)
#  include <SDL2/SDL.h>
# endif
#endif

#ifndef SDL_MAJOR_VERSION
#include <stdint.h>
#if !defined(__linux__) || UINTPTR_MAX != UINT64_MAX
#error Install the SDL2 development headers for this platform
#endif
typedef uint8_t Uint8;
typedef uint16_t Uint16;
typedef uint32_t Uint32;
typedef uint64_t Uint64;
typedef int64_t SDL_TouchID, SDL_FingerID;
typedef int SDL_bool;
enum { SDL_FALSE = 0, SDL_TRUE = 1 };
enum {
    SDL_INIT_AUDIO = 0x10, SDL_INIT_VIDEO = 0x20,
    SDL_WINDOWPOS_CENTERED = 0x2fff0000, SDL_WINDOW_RESIZABLE = 0x20,
    SDL_WINDOW_FULLSCREEN_DESKTOP = 0x1001,
    SDL_QUIT = 0x100, SDL_WINDOWEVENT = 0x200, SDL_WINDOWEVENT_FOCUS_LOST = 13,
    SDL_KEYDOWN = 0x300, SDL_KEYUP, SDL_MOUSEMOTION = 0x400,
    SDL_MOUSEBUTTONDOWN, SDL_MOUSEBUTTONUP, SDL_BUTTON_LEFT = 1,
    SDL_FINGERDOWN = 0x700, SDL_FINGERUP, SDL_FINGERMOTION,
    SDL_SCANCODE_A = 4, SDL_SCANCODE_B = 5, SDL_SCANCODE_D = 7,
    SDL_SCANCODE_E = 8, SDL_SCANCODE_M = 16, SDL_SCANCODE_Q = 20,
    SDL_SCANCODE_S = 22, SDL_SCANCODE_W = 26, SDL_SCANCODE_RETURN = 40,
    SDL_SCANCODE_ESCAPE = 41, SDL_SCANCODE_SPACE = 44, SDL_SCANCODE_F11 = 68,
    SDL_SCANCODE_RIGHT = 79, SDL_SCANCODE_LEFT, SDL_SCANCODE_DOWN, SDL_SCANCODE_UP,
    SDL_SCANCODE_KP_ENTER = 88, SDL_SCANCODE_LSHIFT = 225, SDL_SCANCODE_RSHIFT = 229
};
#define SDL_TOUCH_MOUSEID UINT32_MAX
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
#define AUDIO_S16SYS 0x9010
#else
#define AUDIO_S16SYS 0x8010
#endif
typedef struct SDL_Window SDL_Window;
typedef struct SDL_Surface SDL_Surface;
typedef struct { int x, y, w, h; } SDL_Rect;
typedef struct { Uint32 format; int w, h, refresh_rate; void *driverdata; } SDL_DisplayMode;
typedef struct { Uint32 type, timestamp, windowID; Uint8 event, reserved[3]; int data1, data2; } SDL_WindowEvent;
typedef struct {
    Uint32 type, timestamp, windowID;
    Uint8 state, repeat, reserved[2];
    struct { int scancode, sym; Uint16 mod; Uint32 unused; } keysym;
} SDL_KeyboardEvent;
typedef struct { Uint32 type, timestamp, windowID, which, state; int x, y, xrel, yrel; } SDL_MouseMotionEvent;
typedef struct { Uint32 type, timestamp, windowID, which; Uint8 button, state, clicks, pad; int x, y; } SDL_MouseButtonEvent;
typedef struct {
    Uint32 type, timestamp;
    SDL_TouchID touchId;
    SDL_FingerID fingerId;
    float x, y, dx, dy, pressure;
    Uint32 windowID;
} SDL_TouchFingerEvent;
typedef union {
    Uint32 type;
    SDL_WindowEvent window;
    SDL_KeyboardEvent key;
    SDL_MouseMotionEvent motion;
    SDL_MouseButtonEvent button;
    SDL_TouchFingerEvent tfinger;
    Uint8 bytes[56];
} SDL_Event;
typedef Uint32 SDL_AudioDeviceID;
typedef struct {
    int freq;
    Uint16 format;
    Uint8 channels, silence;
    Uint16 samples, padding;
    Uint32 size;
    void (*callback)(void *, Uint8 *, int);
    void *userdata;
} SDL_AudioSpec;

extern int SDL_Init(Uint32), SDL_InitSubSystem(Uint32);
extern void SDL_Quit(void);
extern const char *SDL_GetError(void);
extern SDL_bool SDL_SetHint(const char *, const char *);
extern int SDL_GetDesktopDisplayMode(int, SDL_DisplayMode *);
extern SDL_Window *SDL_CreateWindow(const char *, int, int, int, int, Uint32);
extern void SDL_DestroyWindow(SDL_Window *);
extern void SDL_GetWindowSize(SDL_Window *, int *, int *);
extern int SDL_SetWindowFullscreen(SDL_Window *, Uint32);
extern SDL_Surface *SDL_GetWindowSurface(SDL_Window *);
extern SDL_Surface *SDL_CreateRGBSurfaceFrom(void *, int, int, int, int, Uint32, Uint32, Uint32, Uint32);
extern void SDL_FreeSurface(SDL_Surface *);
extern int SDL_FillRect(SDL_Surface *, const SDL_Rect *, Uint32);
extern int SDL_UpperBlitScaled(SDL_Surface *, const SDL_Rect *, SDL_Surface *, SDL_Rect *);
#define SDL_BlitScaled SDL_UpperBlitScaled
extern int SDL_UpdateWindowSurface(SDL_Window *);
extern int SDL_PollEvent(SDL_Event *);
extern int SDL_SetRelativeMouseMode(SDL_bool);
extern Uint64 SDL_GetPerformanceCounter(void), SDL_GetPerformanceFrequency(void);
extern void SDL_Delay(Uint32);
extern SDL_AudioDeviceID SDL_OpenAudioDevice(const char *, int, const SDL_AudioSpec *, SDL_AudioSpec *, int);
extern void SDL_PauseAudioDevice(SDL_AudioDeviceID, int);
extern void SDL_LockAudioDevice(SDL_AudioDeviceID), SDL_UnlockAudioDevice(SDL_AudioDeviceID);
extern void SDL_CloseAudioDevice(SDL_AudioDeviceID);
#endif
#endif
