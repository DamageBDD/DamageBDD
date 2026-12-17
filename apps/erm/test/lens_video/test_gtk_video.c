/* Real GTK allocation, clipping, playback gating and source cleanup.
 * A deterministic GtkMediaStream isolates lifecycle behavior from codecs. */
#include <assert.h>
#define ei_reg_send lens_test_send
#define main gtknode4_program_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send

static unsigned events, video_errors, video_states, prepared_events;
static char last_changed[64];
static gboolean last_playing, last_muted;
static long last_source;
static char last_error_reason[64];
static gboolean last_has_video, last_has_audio;
static long long last_duration;
int lens_test_send(ei_cnode *ec, int fd, char *name, char *buf, int len) {
  (void)ec; (void)fd; (void)name; (void)len;
  int index = 0, version, arity; char atom[64]; long id; unsigned long long sequence;
  assert(!ei_decode_version(buf, &index, &version));
  assert(!ei_decode_tuple_header(buf, &index, &arity) && arity == 6);
  assert(!ei_decode_atom(buf, &index, atom));
  assert(!ei_decode_atom(buf, &index, atom));
  assert(!ei_decode_ulonglong(buf, &index, &sequence));
  assert(!ei_decode_long(buf, &index, &id));
  assert(!ei_decode_atom(buf, &index, atom));
  if (!strcmp(atom, "video_error")) {
    video_errors++;
    assert(!ei_decode_map_header(buf, &index, &arity) && arity == 3);
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "source"));
    assert(!ei_decode_long(buf, &index, &last_source));
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "reason"));
    assert(!ei_decode_atom(buf, &index, last_error_reason));
  }
  if (!strcmp(atom, "video_prepared")) {
    prepared_events++;
    assert(!ei_decode_map_header(buf, &index, &arity) && arity == 4);
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "source"));
    assert(!ei_decode_long(buf, &index, &last_source));
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "has_video"));
    assert(!ei_decode_atom(buf, &index, atom)); last_has_video = !strcmp(atom, "true");
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "has_audio"));
    assert(!ei_decode_atom(buf, &index, atom)); last_has_audio = !strcmp(atom, "true");
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "duration_us"));
    assert(!ei_decode_longlong(buf, &index, &last_duration));
  }
  if (!strcmp(atom, "video_state")) {
    video_states++;
    assert(!ei_decode_map_header(buf, &index, &arity) && arity == 3);
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "changed"));
    assert(!ei_decode_atom(buf, &index, last_changed));
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "playing"));
    assert(!ei_decode_atom(buf, &index, atom)); last_playing = !strcmp(atom, "true");
    assert(!ei_decode_atom(buf, &index, atom) && !strcmp(atom, "muted"));
    assert(!ei_decode_atom(buf, &index, atom)); last_muted = !strcmp(atom, "true");
  }
  events++;
  return 0;
}

typedef struct { GtkMediaStream parent; } LensTestStream;
typedef struct { GtkMediaStreamClass parent; } LensTestStreamClass;
static int test_intrinsic_width(GdkPaintable *paintable) { (void)paintable; return 720; }
static int test_intrinsic_height(GdkPaintable *paintable) { (void)paintable; return 1280; }
static double test_intrinsic_ratio(GdkPaintable *p) { (void)p; return 720.0 / 1280.0; }
static void test_paintable_init(GdkPaintableInterface *iface) {
  iface->get_intrinsic_width = test_intrinsic_width;
  iface->get_intrinsic_height = test_intrinsic_height;
  iface->get_intrinsic_aspect_ratio = test_intrinsic_ratio;
}
G_DEFINE_TYPE_WITH_CODE(LensTestStream, lens_test_stream, GTK_TYPE_MEDIA_STREAM,
                       G_IMPLEMENT_INTERFACE(GDK_TYPE_PAINTABLE, test_paintable_init))
static gboolean test_play(GtkMediaStream *stream) { (void)stream; return TRUE; }
static void test_pause(GtkMediaStream *stream) { (void)stream; }
static void lens_test_stream_class_init(LensTestStreamClass *klass) {
  GTK_MEDIA_STREAM_CLASS(klass)->play = test_play;
  GTK_MEDIA_STREAM_CLASS(klass)->pause = test_pause;
}
static void lens_test_stream_init(LensTestStream *self) {
  gtk_media_stream_stream_prepared(GTK_MEDIA_STREAM(self), TRUE, TRUE, FALSE, 1000000);
}
static void settle(void) {
  gint64 deadline = g_get_monotonic_time() + 250000;
  do {
    for (unsigned i = 0; i < 64 && g_main_context_pending(NULL); i++)
      g_main_context_iteration(NULL, FALSE);
    g_usleep(1000);
  } while (g_get_monotonic_time() < deadline);
}
static void install_stream(Gn4Widget *entry) {
  entry->video_stream = g_object_new(lens_test_stream_get_type(), NULL);
  gtk_video_set_media_stream(GTK_VIDEO(entry->widget), entry->video_stream);
  g_signal_connect(entry->video_stream, "notify::playing", G_CALLBACK(gn4_on_video_playing), entry);
  g_signal_connect(entry->video_stream, "notify::muted", G_CALLBACK(gn4_on_video_muted), entry);
  g_signal_connect(entry->video_stream, "notify::volume", G_CALLBACK(gn4_on_video_volume), entry);
}

typedef struct {
  gboolean available, prepared, has_audio, muted, playing, volume_defined;
  double volume;
  char backend[128], error[1600];
} AudioState;

static gboolean decode_audio_bool(ei_x_buff *buffer, int *index, const char *key) {
  char atom[64];
  assert(!ei_decode_atom(buffer->buff, index, atom) && !strcmp(atom, key));
  assert(!ei_decode_atom(buffer->buff, index, atom));
  assert(!strcmp(atom, "true") || !strcmp(atom, "false"));
  return !strcmp(atom, "true");
}

static void decode_audio_text(ei_x_buff *buffer, int *index, const char *key,
                              char *result, int capacity) {
  char atom[64]; int type, size;
  assert(!ei_decode_atom(buffer->buff, index, atom) && !strcmp(atom, key));
  assert(!ei_get_type(buffer->buff, index, &type, &size));
  if (type == ERL_BINARY_EXT) {
    long length;
    assert(size < capacity);
    assert(!ei_decode_binary(buffer->buff, index, result, &length));
    result[length] = '\0';
  } else {
    assert(!ei_decode_atom(buffer->buff, index, atom) && !strcmp(atom, "undefined"));
    result[0] = '\0';
  }
}

static AudioState audio_state(Gn4Widget *entry) {
  ei_x_buff buffer; int index = 0, arity, type, size; char atom[64];
  AudioState audio = {0};
  ei_x_new(&buffer);
  gn4_encode_video_audio(&buffer, entry);
  assert(!ei_decode_map_header(buffer.buff, &index, &arity) && arity == 8);
  audio.available = decode_audio_bool(&buffer, &index, "available");
  audio.prepared = decode_audio_bool(&buffer, &index, "prepared");
  audio.has_audio = decode_audio_bool(&buffer, &index, "has_audio");
  audio.muted = decode_audio_bool(&buffer, &index, "muted");
  assert(!ei_decode_atom(buffer.buff, &index, atom) && !strcmp(atom, "volume"));
  assert(!ei_get_type(buffer.buff, &index, &type, &size));
  if (type == NEW_FLOAT_EXT || type == ERL_FLOAT_EXT) {
    assert(!ei_decode_double(buffer.buff, &index, &audio.volume));
    audio.volume_defined = TRUE;
  } else assert(!ei_decode_atom(buffer.buff, &index, atom) && !strcmp(atom, "undefined"));
  audio.playing = decode_audio_bool(&buffer, &index, "playing");
  decode_audio_text(&buffer, &index, "backend", audio.backend, sizeof(audio.backend));
  decode_audio_text(&buffer, &index, "error", audio.error, sizeof(audio.error));
  assert(index == buffer.index);
  ei_x_free(&buffer);
  return audio;
}

static void test_audio_diagnostics(void) {
  Gn4Widget entry = {.video_muted = TRUE};
  AudioState audio = audio_state(&entry);
  assert(!audio.available && !audio.prepared && !audio.has_audio && audio.muted);
  assert(!audio.volume_defined && !audio.playing && !audio.backend[0] && !audio.error[0]);

  entry.video_stream = g_object_new(lens_test_stream_get_type(), NULL);
  gtk_media_stream_set_muted(entry.video_stream, FALSE);
  gtk_media_stream_set_volume(entry.video_stream, 0.25);
  audio = audio_state(&entry);
  assert(audio.available && audio.prepared && audio.has_audio && !audio.muted);
  assert(audio.volume_defined && audio.volume == 0.25);
  assert(!strcmp(audio.backend, "LensTestStream") && !audio.error[0]);
  /* Diagnostics report the stream, not the still-muted cached intent. */
  assert(entry.video_muted);
  gtk_media_stream_set_volume(entry.video_stream, 0.0);
  assert(audio_state(&entry).volume == 0.0);
  gtk_media_stream_stream_unprepared(entry.video_stream);
  audio = audio_state(&entry);
  assert(audio.available && !audio.prepared && !audio.has_audio);
  gtk_media_stream_stream_prepared(entry.video_stream, FALSE, TRUE, FALSE, 1000000);
  audio = audio_state(&entry);
  assert(audio.prepared && !audio.has_audio); /* Prepared silent source. */
  gtk_media_stream_error(entry.video_stream, g_quark_from_static_string("lens-audio"), 1,
                         "test audio decoder error");
  assert(!strcmp(audio_state(&entry).error, "test audio decoder error"));
  g_object_unref(entry.video_stream);
}

static void test_prepared_lifecycle(void) {
  Gn4State st = {0};
  Gn4Widget entry = {.id = 99, .state = &st, .video_source = 1,
                    .video_muted = TRUE, .video_volume = 0.4};
  entry.widget = gtk_video_new();
  g_object_ref_sink(entry.widget);
  entry.video_stream = g_object_new(lens_test_stream_get_type(), NULL);
  gtk_video_set_media_stream(GTK_VIDEO(entry.widget), entry.video_stream);
  gtk_media_stream_stream_unprepared(entry.video_stream);
  gtk_media_stream_set_muted(entry.video_stream, TRUE);
  gtk_media_stream_set_volume(entry.video_stream, 0.4);
  g_signal_connect(entry.video_stream, "notify::prepared", G_CALLBACK(gn4_on_video_prepared), &entry);
  gn4_video_prepared(&entry);
  assert(prepared_events == 0);
  entry.suppress_events = TRUE;
  gtk_media_stream_stream_prepared(entry.video_stream, FALSE, TRUE, FALSE, 2000000);
  assert(prepared_events == 0 && !entry.video_prepared_reported);
  entry.suppress_events = FALSE;
  gn4_video_prepared(&entry); /* Tick fallback after synchronous config. */
  gn4_video_prepared(&entry);
  assert(prepared_events == 1 && last_source == 1 && last_has_video && !last_has_audio);
  assert(last_duration == 2000000 && !gtk_media_stream_get_playing(entry.video_stream));
  assert(gtk_media_stream_get_muted(entry.video_stream));
  assert(gtk_media_stream_get_volume(entry.video_stream) == 0.4);

  GtkMediaStream *old = g_object_ref(entry.video_stream);
  gn4_video_file(&entry, "");
  assert(!entry.video_stream && entry.video_source == 2 && !entry.video_prepared_reported);
  gtk_media_stream_stream_unprepared(old);
  gtk_media_stream_stream_prepared(old, TRUE, TRUE, FALSE, 3000000);
  gn4_on_video_prepared(G_OBJECT(old), NULL, &entry);
  assert(prepared_events == 1); /* Replaced source cannot report readiness. */

  entry.video_stream = g_object_new(lens_test_stream_get_type(), NULL);
  gtk_video_set_media_stream(GTK_VIDEO(entry.widget), entry.video_stream);
  entry.video_source = 3;
  gtk_media_stream_stream_unprepared(entry.video_stream);
  g_signal_connect(entry.video_stream, "notify::prepared", G_CALLBACK(gn4_on_video_prepared), &entry);
  gtk_media_stream_stream_prepared(entry.video_stream, TRUE, FALSE, FALSE, 4000000);
  assert(prepared_events == 2 && last_source == 3 && !last_has_video && last_has_audio);
  gtk_media_stream_play(entry.video_stream);
  entry.video_playing = TRUE;
  g_signal_connect(entry.video_stream, "notify::playing", G_CALLBACK(gn4_on_video_playing), &entry);
  entry.video_prepared_reported = FALSE;
  gtk_media_stream_error(entry.video_stream, g_quark_from_static_string("lens-ready"), 1,
                         "test prepare failure");
  gn4_video_prepared(&entry);
  assert(prepared_events == 2); /* A prepared stream with an error is not ready. */
  gn4_video_error(&entry); gn4_video_error(&entry);
  assert(video_errors == 1 && last_source == 3);
  assert(!strcmp(last_error_reason, "media_decode_failed"));
  assert(!video_states); /* Decoder stopping is not a user-pause action. */
  entry.video_error_reported = FALSE;
  entry.destroying = TRUE;
  gn4_video_error(&entry); gn4_video_prepared(&entry);
  assert(video_errors == 1 && prepared_events == 2);
  gn4_video_file(&entry, "");
  g_object_unref(old);
  g_object_unref(entry.widget);
  events = video_errors = video_states = prepared_events = 0;
}

/* Run this mode in a fresh process with GTK_MEDIA=none and a real valid clip.
 * A dummy backend is a local setup failure, not a reason to reject every URL. */
static void test_backend_unavailable(const char *filename) {
  Gn4State st = {0};
  Gn4Widget entry = {.id = 99, .state = &st,
                    .video_muted = TRUE, .video_volume = 0.4};
  entry.widget = gtk_video_new();
  g_object_ref_sink(entry.widget);
  GtkWidget *window = gtk_window_new();
  gtk_window_set_child(GTK_WINDOW(window), entry.widget);
  gn4_video_file(&entry, filename);
  assert(entry.video_stream);
  assert(!strcmp(G_OBJECT_TYPE_NAME(entry.video_stream), "GtkNoMediaFile"));
  gtk_window_present(GTK_WINDOW(window));
  settle();
  gn4_video_error(&entry); gn4_video_error(&entry);
  gn4_video_prepared(&entry);
  assert(video_errors == 1 && last_source == entry.video_source);
  assert(!strcmp(last_error_reason, "media_backend_unavailable"));
  assert(!prepared_events && !video_states && !entry.video_playing);
  gn4_video_file(&entry, "");
  gtk_window_destroy(GTK_WINDOW(window));
  g_object_unref(entry.widget);
  puts("GTK Lens: real missing backend reports local failure once without readiness or pause intent");
}

int main(int argc, char **argv) {
  gtk_init();
  if (argc == 3 && !strcmp(argv[1], "--backend-unavailable")) {
    test_backend_unavailable(argv[2]);
    return 0;
  }
  test_audio_diagnostics();
  test_prepared_lifecycle();
  Gn4State st = {0};
  st.app = gtk_application_new("org.erm.LensVideoTest", G_APPLICATION_NON_UNIQUE);
  assert(g_application_register(G_APPLICATION(st.app), NULL, NULL));
  st.widgets = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, gn4_widget_free);
  Gn4Options opts;
  gn4_options_init(&opts);
  opts.has_width = opts.has_height = TRUE; opts.width = 320; opts.height = 280;
  Gn4Widget *window = gn4_create_widget(&st, 1, "window", 0, &opts); assert(window);
  gn4_options_clear(&opts); gn4_options_init(&opts);
  opts.has_expand = TRUE; opts.expand = TRUE;
  Gn4Widget *scroll = gn4_create_widget(&st, 2, "scrolled_box", 1, &opts); assert(scroll);
  gn4_options_clear(&opts); gn4_options_init(&opts);
  Gn4Widget *page = gn4_create_widget(&st, 5, "box", 2, &opts); assert(page);
  Gn4Widget *card_a = gn4_create_widget(&st, 6, "box", 5, &opts); assert(card_a);
  Gn4Widget *card_b = gn4_create_widget(&st, 7, "box", 5, &opts); assert(card_b);
  opts.has_expand = TRUE; opts.expand = TRUE;
  opts.has_min_height = TRUE; opts.min_height = 240;
  opts.has_viewport = TRUE; opts.viewport = TRUE;
  Gn4Widget *a = gn4_create_widget(&st, 3, "video", 6, &opts); assert(a);
  Gn4Widget *b = gn4_create_widget(&st, 4, "video", 7, &opts); assert(b);
  gtk_window_present(GTK_WINDOW(window->widget)); settle();
  install_stream(a); install_stream(b);
  gdk_paintable_invalidate_size(GDK_PAINTABLE(a->video_stream));
  gdk_paintable_invalidate_size(GDK_PAINTABLE(b->video_stream));
  assert(a->video_muted && !a->video_playing);
  assert(gdk_paintable_get_intrinsic_width(GDK_PAINTABLE(a->video_stream)) == 720);
  assert(gdk_paintable_get_intrinsic_height(GDK_PAINTABLE(a->video_stream)) == 1280);
  gtk_window_present(GTK_WINDOW(window->widget)); settle();
  gboolean mapped;
  assert(gtk_widget_get_width(a->widget) == 320);
  assert(gtk_widget_get_height(a->widget) == 240);
  assert(gn4_viewport_fraction(a, &mapped) > 0.9 && mapped);
  assert(gn4_viewport_fraction(b, &mapped) < 0.5 && mapped);
  assert(events > 0);
  gn4_options_clear(&opts); gn4_options_init(&opts);
  opts.has_playing = TRUE; opts.playing = TRUE;
  assert(gn4_apply_options(a, &opts));
  assert(gtk_media_stream_get_playing(a->video_stream));
  assert(gn4_apply_options(b, &opts));
  assert(!gtk_media_stream_get_playing(a->video_stream));
  assert(gtk_media_stream_get_playing(b->video_stream));
  assert(!a->video_playing && b->video_playing);
  assert(video_states == 0); /* Config/viewport changes are not user intent. */
  gtk_media_stream_pause(b->video_stream);
  assert(!b->video_playing && video_states == 1);
  assert(!strcmp(last_changed, "playing") && !last_playing);
  gtk_media_stream_set_muted(b->video_stream, FALSE); /* Mute while paused. */
  assert(!b->video_muted && video_states == 2);
  assert(!strcmp(last_changed, "muted") && !last_muted && !last_playing);
  gtk_media_stream_play(b->video_stream);
  assert(b->video_playing && video_states == 3);
  assert(!strcmp(last_changed, "playing") && last_playing);
  gtk_media_stream_set_muted(b->video_stream, TRUE);
  assert(b->video_muted && video_states == 4);
  assert(!strcmp(last_changed, "muted") && last_muted);
  Gn4Options mute_opts = {.has_muted = TRUE, .muted = FALSE};
  assert(gn4_apply_options(b, &mute_opts));
  assert(!b->video_muted && video_states == 4);
  settle(); assert(video_states == 4); /* No delayed config notifications. */
  /* GTK's muted controls can leave gain at zero. Explicit unmute restores
   * the most recent positive gain, and preserves an already-positive gain. */
  gtk_media_stream_set_volume(b->video_stream, 0.35);
  assert(b->video_volume == 0.35);
  mute_opts.muted = TRUE;
  assert(gn4_apply_options(b, &mute_opts));
  gtk_media_stream_set_volume(b->video_stream, 0.0);
  assert(b->video_volume == 0.35);
  mute_opts.muted = FALSE;
  assert(gn4_apply_options(b, &mute_opts));
  assert(gtk_media_stream_get_volume(b->video_stream) == 0.35);
  gtk_media_stream_set_volume(b->video_stream, 0.2);
  assert(gn4_apply_options(b, &mute_opts));
  assert(gtk_media_stream_get_volume(b->video_stream) == 0.2);
  gtk_media_stream_set_volume(b->video_stream, 0.0);
  assert(!b->video_muted);
  assert(gn4_apply_options(b, &mute_opts)); /* Already unmuted: reconciliation. */
  assert(gtk_media_stream_get_volume(b->video_stream) == 0.0);
  assert(gn4_apply_options(b, &opts)); /* Unrelated playback is not unmute. */
  assert(gtk_media_stream_get_volume(b->video_stream) == 0.0);
  mute_opts.muted = TRUE;
  assert(gn4_apply_options(b, &mute_opts));
  mute_opts.muted = FALSE;
  assert(gn4_apply_options(b, &mute_opts)); /* Actual mute -> unmute action. */
  assert(gtk_media_stream_get_volume(b->video_stream) == 0.2);
  settle(); assert(video_states == 4);
  GtkAdjustment *adjustment = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll->widget));
  gtk_adjustment_set_value(adjustment, gtk_adjustment_get_upper(adjustment)); settle();
  assert(gn4_viewport_fraction(a, &mapped) < 0.2);
  assert(gn4_viewport_fraction(b, &mapped) > 0.9);
  /* Zero visibility, as distinct from unmapping, stops a selected stream. */
  gtk_adjustment_set_value(adjustment, 0); settle();
  gtk_widget_set_size_request(b->widget, -1, 500);
  gtk_widget_set_size_request(a->widget, -1, 500); settle();
  assert(gn4_viewport_fraction(b, &mapped) == 0 && mapped);
  assert(!gtk_media_stream_get_playing(b->video_stream));
  assert(gn4_apply_options(a, &opts)); assert(gtk_media_stream_get_playing(a->video_stream));
  gtk_media_stream_play(b->video_stream); /* Reject native play while fully clipped. */
  assert(!gtk_media_stream_get_playing(b->video_stream) && !b->video_playing);
  assert(gtk_media_stream_get_playing(a->video_stream));
  assert(video_states == 5 && !strcmp(last_changed, "playing") && !last_playing);
  gtk_widget_set_visible(window->widget, FALSE);
  assert(!gtk_media_stream_get_playing(a->video_stream));
  settle();
  assert(video_states == 5); /* Hide/offscreen gating must not set global pause. */
  assert(gn4_viewport_fraction(a, &mapped) == 0 && !mapped);
  gtk_media_stream_error(b->video_stream, g_quark_from_static_string("lens-test"), 1,
                         "test codec unavailable");
  gn4_viewport_tick(b); gn4_viewport_tick(b);
  assert(video_errors == 1 && !b->video_playing);
  opts.has_playing = FALSE; opts.text = g_strdup("https://example.org/remote.mp4");
  assert(!gn4_apply_options(a, &opts));
  gn4_options_clear(&opts); gn4_options_init(&opts);
  opts.text = g_strdup("relative.mp4"); assert(!gn4_apply_options(a, &opts));
  gn4_options_clear(&opts);
  gn4_destroy_widget(&st, 1);
  assert(g_hash_table_size(st.widgets) == 0);
  unsigned after = events; settle(); assert(events == after);
  g_hash_table_unref(st.widgets); g_object_unref(st.app);
  puts("GTK Lens: clipping, viewport events, exclusive playback, offscreen/hide pause, local-path checks, one-shot media errors and destruction passed");
  return 0;
}
