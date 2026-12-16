/* Production C-node with test-only rendering/geometry capture. */
#define main lens_production_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main

static gboolean capture(gpointer data) {
  Gn4State *st = data;
  const char *dir = g_getenv("LENS_CAPTURE_DIR");
  if (!dir) return G_SOURCE_CONTINUE;
  char *input = g_build_filename(dir, "input.request", NULL);
  char *button_id = NULL;
  if (g_file_get_contents(input, &button_id, NULL, NULL)) {
    Gn4Widget *button = gn4_widget_lookup(st, strtol(button_id, NULL, 10));
    if (button && GTK_IS_BUTTON(button->widget))
      g_signal_emit_by_name(button->widget, "clicked");
    unlink(input); g_free(button_id);
  }
  g_free(input);
  char *volume_request = g_build_filename(dir, "volume.request", NULL);
  char *volume_text = NULL;
  if (g_file_get_contents(volume_request, &volume_text, NULL, NULL)) {
    double volume = g_ascii_strtod(volume_text, NULL);
    if (volume >= 0.0 && volume <= 1.0) {
      GHashTableIter volume_iter; gpointer volume_value;
      g_hash_table_iter_init(&volume_iter, st->widgets);
      while (g_hash_table_iter_next(&volume_iter, NULL, &volume_value)) {
        Gn4Widget *entry = volume_value;
        if (entry->video_stream && gtk_media_stream_get_playing(entry->video_stream))
          gtk_media_stream_set_volume(entry->video_stream, volume);
      }
    }
    unlink(volume_request); g_free(volume_text);
  }
  g_free(volume_request);
  char *request = g_build_filename(dir, "capture.request", NULL);
  char *stem = NULL;
  if (!g_file_get_contents(request, &stem, NULL, NULL)) {
    g_free(request); return G_SOURCE_CONTINUE;
  }
  g_strstrip(stem);
  GtkWidget *window = NULL;
  GHashTableIter iter; gpointer value;
  g_hash_table_iter_init(&iter, st->widgets);
  while (g_hash_table_iter_next(&iter, NULL, &value)) {
    Gn4Widget *entry = value;
    if (GTK_IS_WINDOW(entry->widget) && gtk_widget_get_mapped(entry->widget)) {
      window = entry->widget; break;
    }
  }
  if (!window) { g_free(stem); g_free(request); return G_SOURCE_CONTINUE; }
  int width = gtk_widget_get_width(window), height = gtk_widget_get_height(window);
  char *base = g_build_filename(dir, stem, NULL);
  char *png = g_strconcat(base, ".png", NULL);
  char *tsv = g_strconcat(base, ".tsv", NULL);
  FILE *out = fopen(tsv, "w");
  if (out) {
    fprintf(out, "id\tparent\ttype\tclass\tx\ty\twidth\theight\tmapped\tmin_width\tmin_height\tmedia_prepared\tmedia_playing\tmedia_error\tmedia_has_audio\tmedia_muted\tmedia_volume\n");
    g_hash_table_iter_init(&iter, st->widgets);
    while (g_hash_table_iter_next(&iter, NULL, &value)) {
      Gn4Widget *entry = value;
      graphene_rect_t bounds = GRAPHENE_RECT_INIT(0, 0, 0, 0);
      gboolean mapped = gtk_widget_get_mapped(entry->widget);
      if (!gtk_widget_compute_bounds(entry->widget, window, &bounds)) continue;
      char **classes = gtk_widget_get_css_classes(entry->widget);
      char *joined = g_strjoinv(" ", classes);
      int minw = 0, minh = 0;
      gtk_widget_measure(entry->widget, GTK_ORIENTATION_HORIZONTAL, -1, &minw, NULL, NULL, NULL);
      gtk_widget_measure(entry->widget, GTK_ORIENTATION_VERTICAL,
                         MAX(minw, (int)bounds.size.width), &minh, NULL, NULL, NULL);
      fprintf(out, "%ld\t%ld\t%s\t%s\t%.1f\t%.1f\t%.1f\t%.1f\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%.3f\n",
              entry->id, entry->parent_id, entry->type, joined,
              bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height,
              mapped, minw, minh,
              entry->video_stream && gtk_media_stream_is_prepared(entry->video_stream),
              entry->video_stream && gtk_media_stream_get_playing(entry->video_stream),
              entry->video_stream && gtk_media_stream_get_error(entry->video_stream) != NULL,
              entry->video_stream && gtk_media_stream_has_audio(entry->video_stream),
              entry->video_stream && gtk_media_stream_get_muted(entry->video_stream),
              entry->video_stream ? gtk_media_stream_get_volume(entry->video_stream) : 0.0);
      g_strfreev(classes); g_free(joined);
    }
    fclose(out);
  }
  GdkPaintable *paintable = gtk_widget_paintable_new(window);
  GtkSnapshot *snapshot = gtk_snapshot_new();
  gdk_paintable_snapshot(paintable, GDK_SNAPSHOT(snapshot), width, height);
  GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
  if (node) {
    graphene_rect_t rect = GRAPHENE_RECT_INIT(0, 0, width, height);
    GdkTexture *texture = gsk_renderer_render_texture(
        gtk_native_get_renderer(GTK_NATIVE(window)), node, &rect);
    if (texture) { gdk_texture_save_to_png(texture, png); g_object_unref(texture); }
    gsk_render_node_unref(node);
  }
  g_object_unref(paintable);
  char *done = g_strconcat(base, ".done", NULL);
  g_file_set_contents(done, "captured\n", -1, NULL);
  unlink(request);
  g_free(done); g_free(tsv); g_free(png); g_free(base); g_free(stem); g_free(request);
  return G_SOURCE_CONTINUE;
}

int main(int argc, char **argv) {
  Gn4State state;
  if (!gn4_parse_args(&state, argc, argv)) return 1;
  if (!gn4_init_erlang(&state) || !gn4_init_gtk(&state, &argc, &argv) ||
      !gn4_send_hello(&state)) { gn4_cleanup(&state); return 1; }
  guint timer = g_timeout_add(100, capture, &state);
  gboolean clean = gn4_main_loop(&state);
  g_source_remove(timer);
  gn4_cleanup(&state);
  return clean ? 0 : 1;
}
