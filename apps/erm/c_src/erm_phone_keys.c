/* Session-local X11 port. Only the three phone buttons have passive grabs.
 * ERM owns press timing and all actions. Closing its pipe drops the grabs. */
#include <X11/Xlib.h>
#include <X11/XKBlib.h>
#include <X11/XF86keysym.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <unistd.h>

struct button {
    KeySym symbol;
    const char *press;
    KeyCode code;
};
static struct button buttons[] = {
    {XF86XK_PowerOff, "down", 0},
    {XF86XK_PowerDown, "down", 0},
    {XF86XK_AudioRaiseVolume, "volume-up", 0},
    {XF86XK_AudioLowerVolume, "volume-down", 0}
};
#define COUNT (sizeof buttons / sizeof buttons[0])

/* A desktop binding may already own a volume key. Probe each grab separately
 * so it cannot disable power handling or silently steal another binding. */
static int grab_error;
static int grab_failed(Display *d, XErrorEvent *e) {
    (void)d;
    grab_error = e->error_code;
    return 0;
}

static int bind_buttons(Display *d) {
    Window root = DefaultRootWindow(d);
    for (size_t i = 0; i < COUNT; ++i) {
        if (buttons[i].code) XUngrabKey(d, buttons[i].code, AnyModifier, root);
        buttons[i].code = 0;
    }
    XSync(d, False);
    XErrorHandler previous = XSetErrorHandler(grab_failed);
    for (size_t i = 0; i < COUNT; ++i) {
        KeyCode code = XKeysymToKeycode(d, buttons[i].symbol);
        /* Zero would be AnyKey. Don't grab a typing key with a secondary
         * multimedia symbol either. */
        if (!code || XkbKeycodeToKeysym(d, code, 0, 0) != buttons[i].symbol) continue;
        grab_error = 0;
        XGrabKey(d, code, AnyModifier, root, False, GrabModeAsync, GrabModeAsync);
        XSync(d, False);
        if (!grab_error) buttons[i].code = code;
    }
    XSetErrorHandler(previous);
    return buttons[0].code || buttons[1].code;
}

static int listen_buttons(Display *d) {
    Bool detectable = False;
    if (!XkbSetDetectableAutoRepeat(d, True, &detectable) || !detectable ||
        !bind_buttons(d)) return 1;
    puts("ready");
    const struct button *held = NULL;
    KeyCode active = 0;
    struct pollfd fds[] = {{STDIN_FILENO, POLLIN, 0}, {ConnectionNumber(d), POLLIN, 0}};
    for (;;) {
        while (XPending(d)) {
            XEvent event;
            XNextEvent(d, &event);
            if (event.xany.send_event) continue;
            if (event.type == MappingNotify && event.xmapping.request == MappingKeyboard) {
                XRefreshKeyboardMapping(&event.xmapping);
                if (!bind_buttons(d)) return 1;
            } else if (event.type == KeyPress && !held) {
                for (size_t i = 0; i < COUNT; ++i) {
                    if (!buttons[i].code || buttons[i].code != event.xkey.keycode) continue;
                    held = &buttons[i];
                    active = held->code;
                    puts(held->press);
                    break;
                }
            } else if (event.type == KeyRelease && held && event.xkey.keycode == active) {
                if (held->symbol == XF86XK_PowerOff || held->symbol == XF86XK_PowerDown)
                    puts("up");
                held = NULL;
            }
        }
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        /* No commands are accepted on the input pipe. */
        if (fds[0].revents) return 0;
        if (fds[1].revents & (POLLHUP | POLLERR | POLLNVAL)) return 1;
    }
}

int main(void) {
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    setvbuf(stdout, NULL, _IOLBF, 0);
    int result = listen_buttons(d);
    XCloseDisplay(d);
    return result;
}
