#!/usr/bin/env bash
# Exercise the real PNG and renderer with a fake tty. Never open a live VT.
set -euo pipefail
src=$(cd -- "$(dirname "$0")/../../packaging/desktop/pinephone/splash" && pwd -P)
lab=$(mktemp -d)
trap 'rm -rf -- "$lab"' EXIT
cd "$lab"
build() {
    "${CC:-cc}" -O2 -std=c11 -Wall -Wextra -Werror "$@" $(pkg-config --cflags --libs cairo)
}
build "$src/artwork.c" -o artwork
./artwork
sed -e 's|/usr/share/plymouth/themes/erm-pinephone/logo.png|logo.png|' \
    -e 's|/dev/tty1|private-tty|' "$src/console.c" > console.c
cat > test.c <<'C'
#define _GNU_SOURCE
#include <assert.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static int vt = 1, mode = KD_TEXT, device = 1, owner = 1, cols = 90, rows = 90;
static int revoke_at, checks, target;
static char output[65536];
static size_t used;
static int device_stat(int fd, struct stat *s) {
    assert(fd == target);
    s->st_mode = S_IFCHR;
    s->st_rdev = makedev(4, device);
    return 0;
}
static int request(int fd, unsigned long op, void *arg) {
    assert(fd == target);
    if (op == VT_GETSTATE) ((struct vt_stat *)arg)->v_active = vt;
    else if (op == KDGETMODE) *(int *)arg = ++checks == revoke_at ? KD_GRAPHICS : mode;
    else if (op == TIOCGWINSZ) *(struct winsize *)arg =
        (struct winsize){.ws_row = rows, .ws_col = cols};
    else assert(0);
    return 0;
}
static ssize_t capture(int fd, const void *buf, size_t len) {
    assert(fd == target);
    if (len > 61) len = 61;
    assert(used + len < sizeof output);
    memcpy(output + used, buf, len);
    used += len;
    return len;
}
#define fstat(fd,s) device_stat(fd,s)
#define ioctl(fd,op,arg) request(fd,op,arg)
#define tcgetsid(fd) (owner ? getsid(0) : -1)
#define open(path,flags) (assert(!strcmp(path,"private-tty")), 9)
#define write(fd,buf,n) capture(fd,buf,n)
#define main console_main
#include "console.c"
#undef main
static void run(char *action) {
    target = !strcmp(action, "draw") ? 0 : 9;
    used = checks = 0;
    assert(console_main(2, (char *[]){"console", action, NULL}) == 0);
    alarm(0);
    output[used] = 0;
}
static void check_logo(void) {
    run("draw");
    const char *p = strstr(output, "\033[H\033[2J");
    assert(p && !strchr(output, '\n'));
    p += 7;
    int x = 0, y = 0, cells = 0, left = cols, right = 0, top = rows, bottom = 0;
    while (strcmp(p,"\033[0m\033[H")) {
        int n = 0, slot, next_y, next_x;
        if (*p == ' ') {
            assert(x > 1 && x < cols && y > 1 && y < rows);
            if (x < left) left = x;
            if (x > right) right = x;
            if (y < top) top = y;
            if (y > bottom) bottom = y;
            x++; cells++; p++;
        } else if (sscanf(p, "\033[%d;%dH%n", &next_y, &next_x, &n) == 2 && n) {
            x = next_x;
            y = next_y;
            p += n;
        } else {
            assert(sscanf(p, "\033[4%dm%n", &slot, &n) == 1 && n && slot > 0 && slot < 8);
            p += n;
        }
    }
    assert(cells > 20 && abs(left + right - cols - 1) <= 2 && abs(top + bottom - rows - 1) <= 3);
    assert(right - left <= cols * 256 / 720 && bottom - top <= rows * 300 / 1440);
}
int main(void) {
    run("prepare");
    assert(strstr(output, "\033[?25l") && strstr(output, "\033]P0f1f5f1") &&
           strstr(output, "\033]P718332e") && !strstr(output, "\033[2J"));
    run("restore");
    assert(!strcmp(output, "\033]R\033[0m\033[?25h"));
    check_logo();
    cols = rows = 45; check_logo();
    cols = 90; rows = 60; check_logo();
    mode = KD_GRAPHICS; run("draw"); assert(!used);
    run("prepare"); assert(strstr(output, "\033]P0f1f5f1") && !strstr(output, "\033[2J"));
    run("restore"); assert(!strcmp(output, "\033]R\033[0m\033[?25h"));
    mode = KD_TEXT; vt = 2; run("draw"); assert(!used);
    vt = 1; device = 2; run("draw"); assert(!used);
    device = 1; owner = 0; run("draw"); assert(!used);
    owner = 1; revoke_at = 2; run("draw"); assert(!used);
    revoke_at = 0; cols = 0; run("draw"); assert(used && !strchr(output,' '));
    cols = 90; assert(!unlink("logo.png"));
    run("draw"); assert(used && !strchr(output,' '));
    puts("ok - tty1 logo, palette, cursor, clipping, lost VT and missing artwork");
}
C
build test.c -o test
./test
