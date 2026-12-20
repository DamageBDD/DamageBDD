/* Run only against the test's private, authenticated Xvfb. */
#include "broker.c"
#include <assert.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>

int validate_peer(int fd, char role, uid_t *uid)
{
    (void)fd; (void)role; (void)uid;
    abort(); /* Session provenance has a separate socket/pidfd fixture. */
}

static XSecurityAuthorization grant(Display *d, char *key)
{
    int fds[2];
    XSecurityAuthorization id;
    assert(!socketpair(AF_UNIX, SOCK_SEQPACKET, 0, fds));
    assert(issue(d, fds[0], &id));
    assert(recv(fds[1], key, 16, MSG_TRUNC) == 16);
    close(fds[0]); close(fds[1]);
    return id;
}

static Display *connect_with(char *key)
{
    XSetAuthorization("MIT-MAGIC-COOKIE-1", 18, key, 16);
    return XOpenDisplay(NULL);
}

static void pixel(Display *d, unsigned long expected)
{
    for (int i = 0; i < 120; ++i) {
        XImage *im = XGetImage(d, DefaultRootWindow(d), 282, 655, 1, 1, AllPlanes, ZPixmap);
        assert(im);
        unsigned long seen = XGetPixel(im, 0, 0);
        XDestroyImage(im);
        if (seen == expected) return;
        usleep(10000);
    }
    fprintf(stderr,"missing expected pixel %lx\n", expected);
    abort();
}

static void show(Display *client, const char *role, unsigned long color)
{
    Window root = DefaultRootWindow(client);
    Window w = XCreateSimpleWindow(client, root, 0, 0, 720, 1440, 0, 0, color);
    XMapWindow(client, w);
    XSync(client, False);
    usleep(60000);
    pixel(client, 0x146552);
    XChangeProperty(client, root, XInternAtom(client, "_ERM_PHONE_FIRST_PAINT", False),
                  XA_STRING, 8, PropModeReplace, (const unsigned char *)role, strlen(role));
    XFlush(client);
    pixel(client, color);
    int status;
    assert(wait(&status) > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

int main(void)
{
    alarm(12);
    int major, minor;
    Display *controller = XOpenDisplay(NULL);
    assert(controller && XSecurityQueryExtension(controller, &major, &minor));
    assert(backdrop(controller, "logo.png"));
    Window root = DefaultRootWindow(controller);
    char greeter[16], desktop[16];
    int pipe = cover_start(controller, "./cover", "greeter");
    assert(pipe >= 0);
    XSecurityAuthorization first = grant(controller, greeter);
    Display *login = connect_with(greeter);
    assert(login);
    show(login, "greeter", 0xff2222);
    close(pipe);
    /* Leave a greeter window and connection open while revoking. */
    revoke_access(controller, first);
    pixel(controller, 0x146552);
    int fd = ConnectionNumber(login);
    struct pollfd p = {fd, POLLIN, 0};
    char buf[512];
    while (poll(&p, 1, 1500) == 1 && recv(fd, buf, sizeof buf, MSG_DONTWAIT) > 0) {}
    assert(recv(fd, buf, sizeof buf, MSG_DONTWAIT) == 0);
    /* Xlib regards closing a revoked connection as fatal. Never use it again. */
    fputs("Checking that the old key is refused (expect an invalid key message)\n", stderr);
    assert(!connect_with(greeter));
    puts("ok - revocation disconnected the old client and denied the greeter cookie");
    pipe = cover_start(controller, "./cover", "desktop");
    assert(pipe >= 0);
    XSecurityAuthorization second = grant(controller, desktop);
    assert(memcmp(greeter, desktop, sizeof desktop));
    Display *session = connect_with(desktop);
    assert(session && DefaultRootWindow(session) == root);
    show(session, "desktop", 0x118833);
    close(pipe);
    XCloseDisplay(session);
    revoke_access(controller, second);
    XCloseDisplay(controller);
    puts("ok - one live X server, distinct credentials, ERM backdrop and two first paints");
    return 0;
}
