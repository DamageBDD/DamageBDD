/* Compile the real window identity and frame handlers. Use a fresh Xvfb
 * server so no ordinary desktop receives our test windows or properties. */
#define main gtknode4_main
#include "gtknode4.c"
#undef main
#include <assert.h>
#include <sys/wait.h>
#include <X11/Xlib-xcb.h>
#include <xcb/screensaver.h>

static Display *d;
static Window root;
static Atom ready;
static GPid pid;
static int writer;

static void pump(void)
{
    g_main_context_iteration(NULL, FALSE);
    g_usleep(2000);
}

static unsigned long pixel(int x, int y)
{
    XImage *img = XGetImage(d, root, x, y, 1, 1, AllPlanes, ZPixmap);
    assert(img);
    unsigned long value = XGetPixel(img, 0, 0);
    XDestroyImage(img);
    return value;
}

static void start_cover(char *role)
{
    XDeleteProperty(d, root, ready);
    XSync(d, False);
    char *args[] = {"./cover", role, NULL};
    assert(g_spawn_async_with_pipes(NULL, args, NULL, G_SPAWN_DO_NOT_REAP_CHILD,
           NULL, NULL, &pid, &writer, NULL, NULL, NULL));
    gint64 end = g_get_monotonic_time() + 2000000;
    while (pixel(282, 655) != 0x146552 && g_get_monotonic_time() < end) pump();
    assert(pixel(282, 655) == 0x146552 && pixel(20, 20) == 0xf1f5f1);
}

static void finish_cover(int timeout_ms)
{
    gint64 end = g_get_monotonic_time() + timeout_ms * 1000;
    int status;
    pid_t got;
    while ((got = waitpid(pid, &status, WNOHANG)) == 0 && g_get_monotonic_time() < end)
        pump();
    assert(got == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    if (writer != -1) close(writer);
    g_spawn_close_pid(pid);
    assert(pixel(282, 655) == 0xde1234);
}

static GtkWidget *build(char *role)
{
    GtkWidget *w = gtk_window_new();
    gtk_window_set_default_size(GTK_WINDOW(w), 180, 160);
    gtk_window_set_child(GTK_WINDOW(w), gtk_label_new(role));
    Gn4Widget widget = {.widget = w};
    Gn4Options opts = {.window_role = role};
    gn4_apply_window_identity(&widget, &opts);
    return w;
}

static void check_property(const char *expected)
{
    Atom type;
    int format;
    unsigned long count, more;
    unsigned char *value = NULL;
    assert(XGetWindowProperty(d, root, ready, 0, 32, True, XA_STRING, &type, &format,
                              &count, &more, &value) == Success);
    if (expected) {
        assert(type == XA_STRING && format == 8 && !more && count == strlen(expected)
               && !memcmp(value, expected, count));
    } else assert(type == None);
    if (value) XFree(value);
}

static void check_paint(char *phase, char *identity, const char *other)
{
    start_cover(phase);
    /* A mapped auxiliary window, a signal for the other phase and an
     * allocated but hidden GTKGS window must all leave the logo visible. */
    GtkWidget *aux = build("erm-other");
    gtk_window_present(GTK_WINDOW(aux));
    GtkWidget *main_window = build(identity);
    XChangeProperty(d, root, ready, XA_STRING, 8, PropModeReplace,
                    (const unsigned char *)other, strlen(other));
    XSync(d, False);
    for (int i = 0; i < 50; ++i) pump();
    check_property(other);
    assert(pixel(282, 655) == 0x146552);
    gtk_window_present(GTK_WINDOW(main_window));
    finish_cover(1600);
    check_property(phase);
    gtk_widget_set_visible(main_window, FALSE);
    gtk_window_present(GTK_WINDOW(main_window));
    for (int i = 0; i < 50; ++i) pump();
    check_property(NULL);
    gtk_window_destroy(GTK_WINDOW(main_window));
    gtk_window_destroy(GTK_WINDOW(aux));
}

static int saver_state(void)
{
    xcb_connection_t *c = XGetXCBConnection(d);
    xcb_screensaver_query_info_reply_t *r = xcb_screensaver_query_info_reply(
        c, xcb_screensaver_query_info(c, root), NULL);
    assert(r);
    int state = r->state;
    free(r);
    return state;
}

int main(void)
{
    alarm(20);
    gtk_init();
    d = gdk_x11_display_get_xdisplay(gdk_display_get_default());
    root = DefaultRootWindow(d);
    ready = XInternAtom(d, "_ERM_PHONE_FIRST_PAINT", False);
    Window under = XCreateSimpleWindow(d, root, 0, 0, 720, 1440, 0, 0, 0xde1234);
    XMapWindow(d, under);
    check_paint("greeter", "erm-phone-greeter", "desktop");
    check_paint("desktop", "erm-phone-desktop", "greeter");
    puts("ok - the greeter and desktop release their own covers after first paint");
    start_cover("greeter");
    close(writer);
    writer = -1;
    finish_cover(1000);
    puts("ok - ending the owner session drops its cover");
    gint64 start = g_get_monotonic_time();
    start_cover("desktop");
    XResetScreenSaver(d);
    XSetScreenSaver(d, 1, 0, PreferBlanking, AllowExposures);
    XSync(d, False);
    gint64 until = g_get_monotonic_time() + 1450000;
    while (g_get_monotonic_time() < until) pump();
    assert(saver_state() != XCB_SCREENSAVER_STATE_ON);
    finish_cover(5000);
    assert(g_get_monotonic_time() - start >= 2900000);
    puts("ok - missing first paint times out and reveals the underlying display");
    until = g_get_monotonic_time() + 2400000;
    while (saver_state() != XCB_SCREENSAVER_STATE_ON && g_get_monotonic_time() < until)
        pump();
    assert(saver_state() == XCB_SCREENSAVER_STATE_ON);
    puts("ok - idle blanking pauses for the splash and resumes on exit");
    return 0;
}
