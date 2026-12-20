/* One server generation = one greeter followed by at most one desktop.
 * The dedicated seat account owns the X connection but never authenticates
 * a login. The caller's logind session must already exist and be active. */
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/extensions/security.h>
#include <cairo-xlib.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include "../splash/paint.h"

int validate_peer(int fd, char role, uid_t *uid);

static int backdrop(Display *d, const char *path)
{
    cairo_surface_t *logo = cairo_image_surface_create_from_png(path);
    int ok = !cairo_surface_status(logo) &&
             paint(d, DefaultRootWindow(d), logo, DisplayWidth(d, 0), DisplayHeight(d, 0));
    cairo_surface_destroy(logo);
    return ok;
}

/* The parent holds only the write end. A change of phase or seat exit
 * drops a stuck cover without giving either login the bootstrap cookie. */
static int cover_start(Display *d, const char *path, const char *phase)
{
    Atom ready = XInternAtom(d, "_ERM_PHONE_FIRST_PAINT", False);
    XDeleteProperty(d, DefaultRootWindow(d), ready);
    XSync(d, False);
    int ends[2];
    if (pipe2(ends, O_CLOEXEC)) return -1;
    pid_t child = fork();
    if (child == 0) {
        close(ConnectionNumber(d));
        if (dup2(ends[0], 0) < 0) _exit(1);
        execl(path, path, phase, (char *)NULL);
        _exit(127);
    }
    close(ends[0]);
    if (child < 0) { close(ends[1]); return -1; }
    return ends[1];
}

static int issue(Display *d, int fd, XSecurityAuthorization *id)
{
    Xauth protocol = {.name_length = 18, .name = "MIT-MAGIC-COOKIE-1"};
    /* GTKGS and the window manager both need trusted X11 access. Only
     * the seat controller ever uses the server's bootstrap credential. */
    XSecurityAuthorizationAttributes attrs = {.trust_level = XSecurityClientTrusted,
                                               .timeout = 0};
    Xauth *auth = XSecurityGenerateAuthorization(d, &protocol,
        XSecurityTrustLevel | XSecurityTimeout, &attrs, id);
    if (!auth) return 0;
    int ok = auth->data_length == 16 &&
             send(fd, auth->data, 16, MSG_NOSIGNAL | MSG_DONTWAIT) == 16;
    explicit_bzero(auth->data, auth->data_length);
    XSecurityFreeXauth(auth);
    return ok;
}

static void server_error(const char *why)
{
    fprintf(stderr, "ERM seat: %s\n", why);
    _exit(1);
}

static int xerror(Display *d, XErrorEvent *event)
{
    (void)d;
    (void)event;
    server_error("X protocol failure, discarding this server");
    return 0;
}

static void revoke_access(Display *d, XSecurityAuthorization id)
{
    /* Wait for the server to process revocation and disconnect clients
     * using this cookie before accepting another request. */
    if (!XSecurityRevokeAuthorization(d, id)) server_error("X revocation failed");
    XSync(d, False);
}

int run_seat(int listener, pid_t server, const char *cover, const char *logo)
{
    alarm(8);
    Display *d = XOpenDisplay(NULL);
    if (!d) server_error("cannot open Xorg");
    struct ucred cred;
    socklen_t n = sizeof cred;
    if (getsockopt(ConnectionNumber(d), SOL_SOCKET, SO_PEERCRED, &cred, &n) ||
        n != sizeof cred || cred.pid != server || cred.uid != 0)
        server_error("unexpected display owner");
    XSetErrorHandler(xerror);
    int major, minor;
    if (!XSecurityQueryExtension(d, &major, &minor))
        server_error("X SECURITY unavailable");
    if (!backdrop(d, logo)) server_error("cannot paint the ERM background");
    if (listen(listener, 12)) server_error("cannot listen");
    if (signal(SIGCHLD, SIG_IGN) == SIG_ERR) return 1;
    int splash = cover_start(d, cover, "greeter");
    int owner = -1;
    char phase = 0;
    XSecurityAuthorization id = 0;
    for (;;) {
        /* Never let a stalled X server outlive its authenticated owner. */
        alarm(8);
        while (XPending(d)) { XEvent ev; XNextEvent(d, &ev); }
        struct pollfd p[] = {{listener, POLLIN, 0}, {owner, POLLIN, 0},
                             {ConnectionNumber(d), POLLIN, 0}};
        int rc = poll(p, 3, 1000);
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0 || (p[2].revents & ~POLLIN)) return 1;
        if (p[1].revents) {
            close(owner);
            owner = -1;
            if (splash >= 0) close(splash);
            if (phase == 'D') {
                /* No X round trip here. Even an unresponsive desktop must
                 * lose the server before the next account sees a prompt. */
                fprintf(stderr, "ERM seat ending desktop Xorg pid=%ld\n", (long)server);
                return 0;
            }
            revoke_access(d, id);
            fprintf(stderr, "ERM seat revoked greeter on Xorg pid=%ld\n", (long)server);
            splash = cover_start(d, cover, "desktop");
        }
        if (!(p[0].revents & POLLIN)) continue;
        int fd = accept4(listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
        if (fd < 0) continue;
        char role;
        uid_t uid;
        struct pollfd request = {fd, POLLIN, 0};
        if (owner >= 0 || poll(&request, 1, 250) != 1 ||
            recv(fd, &role, 1, MSG_TRUNC) != 1 ||
            !(role == 'G' || (role == 'D' && phase == 'G')) ||
            (owner = validate_peer(fd, role, &uid)) < 0) {
            close(fd);
            continue;
        }
        if (phase == 'G' && role == 'G') {
            /* greetd retried after a failed greeter, without a desktop. */
            if (splash >= 0) close(splash);
            splash = cover_start(d, cover, "greeter");
        }
        phase = role;
        if (!issue(d, fd, &id)) server_error("cannot issue X authorization");
        close(fd);
        fprintf(stderr, "ERM seat %s uid=%lu Xorg pid=%ld\n",
                phase == 'G' ? "greeter" : "desktop", (unsigned long)uid, (long)server);
        if (phase == 'D') {
            /* No further connections, even across a logout/restart race. */
            close(listener);
            listener = -1;
        }
    }
}
