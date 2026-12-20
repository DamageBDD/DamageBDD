/* The bootloader, Plymouth and the greeter all use the same unhinted geometry. */
#include <cairo.h>
#include <stdint.h>
#include <stdio.h>

enum { WIDTH = 720, HEIGHT = 1440, LOGO_W = 256, LOGO_H = 300 };

static void draw_logo(cairo_t *c)
{
    /* The two faces meet along the ridge of the E and M. */
    cairo_set_source_rgb(c, 20/255., 101/255., 82/255.);
    cairo_move_to(c, 34, 70);
    cairo_line_to(c, 122, 19);
    cairo_line_to(c, 122, 44);
    cairo_line_to(c, 57, 82);
    cairo_line_to(c, 57, 104);
    cairo_line_to(c, 105, 76);
    cairo_line_to(c, 105, 101);
    cairo_line_to(c, 57, 129);
    cairo_line_to(c, 57, 152);
    cairo_line_to(c, 122, 114);
    cairo_line_to(c, 122, 139);
    cairo_line_to(c, 34, 190);
    cairo_fill(c);

    cairo_set_source_rgb(c, 42/255., 141/255., 110/255.);
    cairo_move_to(c, 134, 19);
    cairo_line_to(c, 157, 32);
    cairo_line_to(c, 178, 90);
    cairo_line_to(c, 199, 57);
    cairo_line_to(c, 222, 70);
    cairo_line_to(c, 222, 190);
    cairo_line_to(c, 199, 177);
    cairo_line_to(c, 199, 107);
    cairo_line_to(c, 178, 140);
    cairo_line_to(c, 157, 82);
    cairo_line_to(c, 157, 152);
    cairo_line_to(c, 134, 139);
    cairo_fill(c);

    /* Draw ERM without consulting a font cache inside the build container. */
    cairo_set_source_rgb(c, 24/255., 51/255., 46/255.);
    cairo_set_line_width(c, 9);
    cairo_move_to(c, 73, 230);
    cairo_line_to(c, 39, 230);
    cairo_line_to(c, 39, 276);
    cairo_line_to(c, 73, 276);
    cairo_move_to(c, 39, 253);
    cairo_line_to(c, 68, 253);
    cairo_move_to(c, 104, 281);
    cairo_line_to(c, 104, 230);
    cairo_line_to(c, 124, 230);
    cairo_curve_to(c, 146, 230, 146, 258, 124, 258);
    cairo_line_to(c, 104, 258);
    cairo_move_to(c, 125, 258);
    cairo_line_to(c, 142, 281);
    cairo_move_to(c, 171, 281);
    cairo_line_to(c, 171, 230);
    cairo_line_to(c, 173, 230);
    cairo_line_to(c, 194, 262);
    cairo_line_to(c, 215, 230);
    cairo_line_to(c, 217, 230);
    cairo_line_to(c, 217, 281);
    cairo_stroke(c);
}

static void put32(uint8_t *p, uint32_t value)
{
    for (unsigned i = 0; i < 4; ++i)
        p[i] = value >> (8*i);
}

/* U-Boot's BMP reader expects a Windows DIB with bottom-up, padded BGR rows. */
static int write_bmp(cairo_surface_t *screen)
{
    enum { ROW = (WIDTH * 3 + 3) & ~3 };
    uint8_t header[54] = {'B', 'M', [10] = 54, [14] = 40, [26] = 1, [28] = 24};
    uint8_t row[ROW] = {0};
    put32(header + 2, sizeof header + ROW * HEIGHT);
    put32(header + 18, WIDTH);
    put32(header + 22, HEIGHT);
    put32(header + 34, ROW * HEIGHT);
    FILE *out = fopen("erm.bmp", "wb");
    if (!out) return 1;
    cairo_surface_flush(screen);
    const uint8_t *data = cairo_image_surface_get_data(screen);
    int stride = cairo_image_surface_get_stride(screen);
    fwrite(header, sizeof header, 1, out);
    for (int y = HEIGHT - 1; y >= 0; --y) {
        const uint32_t *pixels = (const uint32_t *)(data + y * stride);
        for (int x = 0; x < WIDTH; ++x) {
            row[3*x] = pixels[x];
            row[3*x+1] = pixels[x] >> 8;
            row[3*x+2] = pixels[x] >> 16;
        }
        fwrite(row, sizeof row, 1, out);
    }
    int failed = ferror(out);
    return fclose(out) || failed;
}

int main(void)
{
    cairo_surface_t *logo = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, LOGO_W, LOGO_H);
    cairo_t *c = cairo_create(logo);
    draw_logo(c);
    if (cairo_status(c) || cairo_surface_write_to_png(logo, "logo.png")) return 1;
    cairo_destroy(c);
    cairo_surface_t *screen = cairo_image_surface_create(CAIRO_FORMAT_RGB24, WIDTH, HEIGHT);
    c = cairo_create(screen);
    cairo_set_source_rgb(c, 241/255., 245/255., 241/255.);
    cairo_paint(c);
    cairo_set_source_surface(c, logo, (WIDTH - LOGO_W)/2, (HEIGHT - LOGO_H)/2);
    cairo_paint(c);
    int failed = cairo_status(c) || write_bmp(screen);
    cairo_destroy(c);
    cairo_surface_destroy(screen);
    cairo_surface_destroy(logo);
    return failed;
}
