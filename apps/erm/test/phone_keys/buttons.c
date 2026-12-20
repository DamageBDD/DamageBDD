/* Test stimulus for the private Xvfb instance in run.sh. */
#include <X11/Xlib.h>
#include <X11/XF86keysym.h>
#include <X11/keysym.h>
#include <assert.h>
#include <string.h>
#include <unistd.h>

extern int XTestFakeKeyEvent(Display *, unsigned int, Bool, unsigned long);

static void press(Display *d, KeySym symbol, int hold) {
    KeyCode code = XKeysymToKeycode(d, symbol);
    assert(code);
    if (hold) {
        XKeyboardControl repeat = {.key = code, .auto_repeat_mode = AutoRepeatModeOn};
        XChangeKeyboardControl(d, KBKey | KBAutoRepeatMode, &repeat);
    }
    assert(XTestFakeKeyEvent(d, code, True, 0));
    XSync(d, False);
    if (hold) {
        usleep(1100000);
        assert(XTestFakeKeyEvent(d, code, True, 0));
    }
    assert(XTestFakeKeyEvent(d, code, False, 0));
    XSync(d, False);
}

int main(int argc, char **argv) {
    Display *d = XOpenDisplay(NULL);
    assert(d);
    if (argc == 2) {
        press(d, XF86XK_PowerOff, !strcmp(argv[1], "hold"));
        XCloseDisplay(d);
        return 0;
    }
    press(d, XK_j, 0);
    press(d, XF86XK_PowerOff, 1);
    press(d, XF86XK_AudioRaiseVolume, 0);
    press(d, XF86XK_AudioLowerVolume, 0);
    press(d, XF86XK_PowerOff, 0);
    XCloseDisplay(d);
    return 0;
}
