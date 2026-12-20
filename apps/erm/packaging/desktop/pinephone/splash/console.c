/* The Linux VT between greetd's two X servers. Only tty1's text cells are
 * touched. No framebuffer access, mode changes, font changes or VT switches. */
#define _GNU_SOURCE
#include <cairo.h>
#include <fcntl.h>
#include <linux/kd.h>
#include <linux/vt.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <termios.h>
#include <unistd.h>

/* ANSI background slots. Zero and seven are also the default erase and
 * foreground colors. Intermediate shades soften edges on the coarse VT.
 * Linux maps BOTH OSC Pn and SGR 4n through color_table to VGA slots. */
static const unsigned palette[] = {
    0xf1f5f1, 0x146552, 0x2a8d6e, 0x75ad99,
    0xadcfc1, 0xd3e5dc, 0x647971, 0x18332e
};

static unsigned nearest(unsigned rgb)
{
    unsigned best = 0, distance = UINT32_MAX;
    for (unsigned i = 0; i < 8; i++) {
        unsigned d = 0;
        for (unsigned shift = 0; shift < 24; shift += 8) {
            int delta = (int)((rgb >> shift) & 255) - (int)((palette[i] >> shift) & 255);
            d += delta * delta;
        }
        if (d < distance) { best = i; distance = d; }
    }
    return best;
}

static void logo(FILE *out, unsigned cols, unsigned rows)
{
    if (cols < 24 || rows < 24 || cols > 180 || rows > 180) return;
    cairo_surface_t *png = cairo_image_surface_create_from_png(
        "/usr/share/plymouth/themes/erm-pinephone/logo.png");
    if (cairo_surface_status(png) != CAIRO_STATUS_SUCCESS ||
        cairo_image_surface_get_width(png) != 256 || cairo_image_surface_get_height(png) != 300) {
        cairo_surface_destroy(png);
        return;
    }
    /* Scale the whole portrait panel to the cell grid. Independent X and Y
     * scales account for rectangular console fonts. Spaces work in any font. */
    cairo_surface_t *grid = cairo_image_surface_create(CAIRO_FORMAT_RGB24, cols, rows);
    cairo_t *cr = cairo_create(grid);
    cairo_set_source_rgb(cr, 241/255., 245/255., 241/255.);
    cairo_paint(cr);
    cairo_scale(cr, cols/720., rows/1440.);
    cairo_set_source_surface(cr, png, (720-256)/2, (1440-300)/2);
    cairo_pattern_set_filter(cairo_get_source(cr), CAIRO_FILTER_BEST);
    cairo_paint(cr);
    cairo_surface_flush(grid);
    if (cairo_status(cr) == CAIRO_STATUS_SUCCESS && cairo_surface_status(grid) == CAIRO_STATUS_SUCCESS) {
        const unsigned char *data = cairo_image_surface_get_data(grid);
        int stride = cairo_image_surface_get_stride(grid);
        unsigned color = 0;
        /* Leave a margin. Even the last cell must not wrap or scroll. */
        for (unsigned y = 1; y + 1 < rows; ++y) {
            const uint32_t *row = (const uint32_t *)(data + y * stride);
            unsigned last = 0;
            for (unsigned x = 1; x + 1 < cols; ++x) {
                unsigned slot = nearest(row[x]);
                if (!slot) continue;
                if (x != last) fprintf(out, "\033[%u;%uH", y+1, x+1);
                if (slot != color) fprintf(out, "\033[4%um", slot);
                fputc(' ', out);
                last = x+1;
                color = slot;
            }
        }
    }
    cairo_destroy(cr);
    cairo_surface_destroy(grid);
    cairo_surface_destroy(png);
}

static int suitable_tty(int fd, int draw)
{
    struct stat st;
    struct vt_stat vt;
    int mode = -1;
    if (fstat(fd, &st) || !S_ISCHR(st.st_mode) || st.st_rdev != makedev(4, 1) ||
        ioctl(fd, KDGETMODE, &mode)) return 0;
    /* The kernel remembers this VT's palette during KD_GRAPHICS without
     * touching the display. Only prepare/restore use non-drawing controls. */
    if (!draw) return mode == KD_TEXT || mode == KD_GRAPHICS;
    return mode == KD_TEXT && !ioctl(fd, VT_GETSTATE, &vt) && vt.v_active == 1 &&
        tcgetsid(fd) == getsid(0);
}

int main(int argc, char **argv)
{
    if (argc != 2) return 64;
    int draw = !strcmp(argv[1], "draw"), restore = !strcmp(argv[1], "restore");
    if (!draw && !restore && strcmp(argv[1], "prepare")) return 64;
    /* Cosmetic only. Never stall the login on stopped terminal output. */
    alarm(2);
    int fd = draw ? STDIN_FILENO :
        open("/dev/tty1", O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NOCTTY | O_NONBLOCK);
    if (fd < 0 || !suitable_tty(fd, draw)) return 0;
    char *data = NULL;
    size_t size = 0;
    FILE *out = open_memstream(&data, &size);
    if (!out) return 0;
    if (restore) {
        /* Reset this console to the kernel's configured palette and cursor. */
        fputs("\033]R\033[0m\033[?25h", out);
    } else {
        /* Set the erase color before greetd clears. Never blank a retained
         * Plymouth frame in prepare. Redraw after PAM, before BEAM starts. */
        fputs("\033[?25l", out);
        for (unsigned i = 0; i < 8; ++i) fprintf(out, "\033]P%u%06x", i, palette[i]);
        fputs("\033[0m", out);
        if (draw) {
            struct winsize ws;
            fputs("\033[H\033[2J", out);
            if (!ioctl(fd, TIOCGWINSZ, &ws)) logo(out, ws.ws_col, ws.ws_row);
            fputs("\033[0m\033[H", out);
        }
    }
    if (!fclose(out)) {
        for (size_t sent = 0; sent < size && suitable_tty(fd, draw); ) {
            ssize_t n = write(fd, data + sent, size - sent);
            if (n <= 0) break;
            sent += (size_t)n;
        }
    }
    free(data);
    return 0;
}
