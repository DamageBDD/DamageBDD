#include "gtknode4_orbit.h"

/* Capture an actual GTK snapshot at a fixed pose. Without a main-loop
 * iteration between snapshots, any change comes from the supplied onset. */
static GBytes *pixels(Gn4Orbit *orbit) {
  GtkWidget *widget = GTK_WIDGET(orbit);
  int w = gtk_widget_get_width(widget), h = gtk_widget_get_height(widget);
  GtkSnapshot *snapshot = gtk_snapshot_new();
  GTK_WIDGET_GET_CLASS(widget)->snapshot(widget, snapshot);
  GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
  g_assert_nonnull(node);
  cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h);
  cairo_t *cr = cairo_create(image);
  gsk_render_node_draw(node, cr);
  cairo_surface_flush(image);
  GBytes *bytes = g_bytes_new(cairo_image_surface_get_data(image),
                              cairo_image_surface_get_stride(image) * h);
  cairo_destroy(cr);
  cairo_surface_destroy(image);
  gsk_render_node_unref(node);
  return bytes;
}

static void expect_still(Gn4Orbit *orbit, GBytes *baseline) {
  GBytes *actual = pixels(orbit);
  g_assert_true(g_bytes_equal(actual, baseline));
  g_bytes_unref(actual);
}

int main(void) {
  gtk_init();
  GtkWidget *window = gtk_window_new();
  Gn4Orbit *orbit = g_object_new(gn4_orbit_get_type(), NULL);
  GtkSettings *settings = gtk_widget_get_settings(GTK_WIDGET(orbit));
  gtk_window_set_default_size(GTK_WINDOW(window), 1000, 500);
  gtk_window_set_child(GTK_WINDOW(window), GTK_WIDGET(orbit));
  gtk_window_present(GTK_WINDOW(window));
  gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
  while (gtk_widget_get_width(GTK_WIDGET(orbit)) < 1 && g_get_monotonic_time() < deadline) {
    g_main_context_iteration(NULL, FALSE);
    g_usleep(1000);
  }
  g_assert_cmpint(gtk_widget_get_width(GTK_WIDGET(orbit)), >, 0);
  GBytes *baseline[GN4_SCENE_COUNT];
  for (int mode = 0; mode < GN4_SCENE_COUNT; mode++) {
    gn4_orbit_set_scene(orbit, mode);
    g_object_set(settings, "gtk-enable-animations", TRUE, NULL);
    orbit->playing = TRUE;
    gn4_orbit_sync(orbit);
    g_assert_cmpuint(orbit->tick, >, 0);
    baseline[mode] = pixels(orbit);
    for (int prior = 0; prior < mode; prior++)
      g_assert_false(g_bytes_equal(baseline[mode], baseline[prior]));

    gn4_orbit_pulse(orbit, 1.);
    GBytes *hit = pixels(orbit);
    g_assert_false(g_bytes_equal(hit, baseline[mode]));
    g_bytes_unref(hit);
    orbit->beat_start -= 3 * G_TIME_SPAN_SECOND;
    expect_still(orbit, baseline[mode]);

    orbit->playing = FALSE;
    gn4_orbit_sync(orbit);
    gn4_orbit_pulse(orbit, 1.);
    expect_still(orbit, baseline[mode]);
    g_object_set(settings, "gtk-enable-animations", FALSE, NULL);
    orbit->playing = TRUE;
    gn4_orbit_sync(orbit);
    gn4_orbit_pulse(orbit, 1.);
    expect_still(orbit, baseline[mode]);
  }
  for (int i = 0; i < GN4_SCENE_COUNT; i++)
    g_bytes_unref(baseline[i]);
  gtk_window_destroy(GTK_WINDOW(window));
  g_print("GTK scene, beat, decay, pause and reduced-motion checks passed\n");
  return 0;
}
