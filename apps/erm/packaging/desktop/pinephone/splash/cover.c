/* One short-lived client per *new* X server. No screenshots, grabs, or
 * cross-login state. The role hint is cosmetic, never used to grant access. */
#define _POSIX_C_SOURCE 200809L
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xlib-xcb.h>
#include <X11/extensions/Xcomposite.h>
#include <xcb/screensaver.h>
#include <cairo-xlib.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifndef ERM_LOGO
#define ERM_LOGO "/usr/share/plymouth/themes/erm-pinephone/logo.png"
#endif
#ifndef ERM_COVER_MS
#define ERM_COVER_MS 45000
#endif

static long long now_ms(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) _exit(1);
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static int painted(Display *d, Window root, Atom key, const char *role)
{
    Atom type;
    int format;
    unsigned long length, more;
    unsigned char *value = NULL;
    int ok = XGetWindowProperty(d, root, key, 0, 8, False, XA_STRING,
                                &type, &format, &length, &more, &value) == Success &&
             type == XA_STRING && format == 8 && !more && length == strlen(role) &&
             value && !memcmp(value, role, length);
    if (value) XFree(value);
    return ok;
}

/* Prepare a complete frame before mapping. The server can repaint the
 * background pixmap itself on exposure, even during WM initialization. */
static int paint(Display *d, Window cover, cairo_surface_t *logo, int w, int h)
{
    int s = DefaultScreen(d);
    if (w <= 0 || h <= 0) return 0;
    Pixmap pix = XCreatePixmap(d, cover, w, h, DefaultDepth(d, s));
    cairo_surface_t *out = cairo_xlib_surface_create(d, pix, DefaultVisual(d, s), w, h);
    cairo_t *cr = cairo_create(out);
    cairo_set_source_rgb(cr, 241/255., 245/255., 241/255.);
    cairo_paint(cr);
    if (w == 360 && h == 720) cairo_scale(cr, 0.5, 0.5);
    double x = w, y = h;
    cairo_device_to_user(cr, &x, &y);
    cairo_set_source_surface(cr, logo, ((int)x - 256)/2, ((int)y - 300)/2);
    cairo_paint(cr);
    cairo_surface_flush(out);
    int ok = !cairo_status(cr) && !cairo_surface_status(out);
    cairo_destroy(cr);
    cairo_surface_destroy(out);
    if (ok) {
        XSetWindowBackgroundPixmap(d, cover, pix);
        XClearWindow(d, cover);
    }
    XFreePixmap(d, pix);
    XFlush(d);
    return ok;
}

int main(int argc, char **argv)
{
    if (argc != 2 || (strcmp(argv[1], "greeter") && strcmp(argv[1], "desktop"))) return 64;
    /* Also bound a stalled XOpenDisplay or server roundtrip. The server
     * releases this client's overlay and redirection on disconnection. */
    alarm(16);
    cairo_surface_t *logo = cairo_image_surface_create_from_png(ERM_LOGO);
    if (cairo_surface_status(logo) || cairo_image_surface_get_width(logo) != 256 ||
        cairo_image_surface_get_height(logo) != 300) return 1;

    Display *d = NULL;
    struct pollfd owner = { STDIN_FILENO, POLLIN, 0 };
    while (!(d = XOpenDisplay(NULL))) {
        if (poll(&owner, 1, 16) != 0) return 0;
    }
    Window root = DefaultRootWindow(d);
    Atom ready = XInternAtom(d, "_ERM_PHONE_FIRST_PAINT", False);
    int event, error, major, minor;
    if (!XCompositeQueryExtension(d, &event, &error) ||
        !XCompositeQueryVersion(d, &major, &minor) || (major == 0 && minor < 3)) return 0;
    /* A running compositor owns this server's overlay. Never draw over it. */
    char selection[48];
    snprintf(selection, sizeof selection, "_NET_WM_CM_S%d", DefaultScreen(d));
    if (XGetSelectionOwner(d, XInternAtom(d, selection, False)) != None) return 0;
    XSelectInput(d, root, PropertyChangeMask | StructureNotifyMask);
    if (painted(d, root, ready, argv[1])) return 0;

    XWindowAttributes attr;
    if (!XGetWindowAttributes(d, root, &attr)) return 1;
    /* Keep the application windows backed while the splash is above them.
     * Ordinary override-redirect covers can suppress the very frame we await. */
    XCompositeRedirectSubwindows(d, root, CompositeRedirectAutomatic);
    Window overlay = XCompositeGetOverlayWindow(d, root);
    /* Keep the pointer off the artwork without changing the root cursor. */
    XColor black = {0};
    Pixmap empty = XCreateBitmapFromData(d, overlay, "\0", 1, 1);
    Cursor cursor = XCreatePixmapCursor(d, empty, empty, &black, &black, 0, 0);
    XDefineCursor(d, overlay, cursor);
    XFreeCursor(d, cursor);
    XFreePixmap(d, empty);
    if (!paint(d, overlay, logo, attr.width, attr.height)) return 1;
    XSync(d, False);
    /* Inhibit idle blanking only for this connection. The server drops the
     * inhibitor on disconnect, including a crash. Don't alter the user's
     * timeout or synthesize input which could undo an explicit power tap. */
    xcb_connection_t *conn = XGetXCBConnection(d);
    int opcode;
    if (conn && XQueryExtension(d, "MIT-SCREEN-SAVER", &opcode, &event, &error))
        free(xcb_request_check(conn, xcb_screensaver_suspend_checked(conn, 1)));
    long long deadline = now_ms() + ERM_COVER_MS;
    alarm(ERM_COVER_MS/1000 + 2);
    struct pollfd fds[] = {owner, {ConnectionNumber(d), POLLIN, 0}};
    for (;;) {
        int remaining = (int)(deadline - now_ms());
        if (remaining <= 0) { fprintf(stderr, "ERM splash timed out waiting for %s\n", argv[1]); break; }
        if (!XPending(d)) {
            int n = poll(fds, 2, remaining);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 || fds[0].revents || (fds[1].revents & (POLLHUP|POLLERR|POLLNVAL))) break;
            if (!n || !XPending(d)) continue;
        }
        XEvent ev;
        XNextEvent(d, &ev);
        if (ev.type == PropertyNotify && ev.xproperty.atom == ready &&
            painted(d, root, ready, argv[1])) break;
        if (ev.type == ConfigureNotify && ev.xconfigure.window == root &&
            !paint(d, overlay, logo, ev.xconfigure.width, ev.xconfigure.height)) break;
    }
    XUndefineCursor(d, overlay);
    XCompositeReleaseOverlayWindow(d, root);
    XCompositeUnredirectSubwindows(d, root, CompositeRedirectAutomatic);
    XCloseDisplay(d);
    cairo_surface_destroy(logo);
    return 0;
}
