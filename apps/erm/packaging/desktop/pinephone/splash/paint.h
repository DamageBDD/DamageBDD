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
