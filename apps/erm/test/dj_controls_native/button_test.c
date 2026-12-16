/* Exercise production option decoding, GtkButton images and the real GTK
 * accessibility context. A mock-only tooltip assertion would miss AT labels. */
#include <ei.h>
static int capture_reg_send(ei_cnode *, int, char *, char *, int);
#define ei_reg_send capture_reg_send
#define main gtknode4_application_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send

static char *last_reply;

static int capture_reg_send(ei_cnode *ec, int fd, char *server,
                             char *buffer, int length) {
  (void)ec; (void)fd; (void)server;
  g_free(last_reply);
  last_reply = g_memdup2(buffer, (gsize)length);
  return 0;
}

static Gn4Widget fixture(GtkWidget *widget, Gn4State *state) {
  g_object_ref_sink(widget);
  return (Gn4Widget){.id = 12, .widget = widget, .signal_widget = widget,
                     .state = state};
}

static void clear_fixture(Gn4Widget *entry) {
  gn4_disconnect_widget_signals(entry);
  g_object_unref(entry->widget);
}

static void encode_string(ei_x_buff *term, const char *key, const char *value) {
  ei_x_encode_atom(term, key);
  ei_x_encode_binary(term, value, (long)strlen(value));
}

static Gn4Options decode_button(const char *icon, int size,
                                const char *label, const char *hint) {
  ei_x_buff term;
  ei_x_new(&term);
  ei_x_encode_map_header(&term, 5);
  encode_string(&term, "icon_name", icon);
  ei_x_encode_atom(&term, "icon_size");
  ei_x_encode_long(&term, size);
  encode_string(&term, "accessible_label", label);
  encode_string(&term, "accessible_description", hint);
  encode_string(&term, "tooltip", hint);
  Gn4Options options;
  gn4_options_init(&options);
  int index = 0;
  g_assert_true(gn4_decode_options(term.buff, &index, &options));
  g_assert_cmpint(index, ==, term.index);
  ei_x_free(&term);
  return options;
}

static void assert_read_string(Gn4Widget *entry, const char *key, const char *value) {
  erlang_ref ref = {0};
  strcpy(ref.node, "controls@localhost");
  ref.len = 1;
  ref.n[0] = 1;
  gn4_handle_read(entry->state, &ref, entry, key);
  int index = 0, version, arity;
  char atom[128];
  g_assert_cmpint(ei_decode_version(last_reply, &index, &version), ==, 0);
  ei_decode_tuple_header(last_reply, &index, &arity);
  g_assert_cmpint(arity, ==, 4);
  ei_decode_atom(last_reply, &index, atom);
  g_assert_cmpstr(atom, ==, "gtknode4");
  ei_decode_atom(last_reply, &index, atom);
  g_assert_cmpstr(atom, ==, "reply");
  ei_skip_term(last_reply, &index);
  ei_decode_tuple_header(last_reply, &index, &arity);
  g_assert_cmpint(arity, ==, 2);
  ei_decode_atom(last_reply, &index, atom);
  g_assert_cmpstr(atom, ==, "ok");
  char *actual = gn4_decode_string(last_reply, &index);
  g_assert_cmpstr(actual, ==, value);
  g_free(actual);
}

static void test_icon_accessibility_and_state_updates(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_button_new_with_label("Old text"), &state);
  Gn4Options options = decode_button("media-playback-start-symbolic", 26,
                                     "Play", "Start or resume music playback.");
  g_assert_true(gn4_apply_options(&entry, &options));
  g_assert_null(gtk_button_get_label(GTK_BUTTON(entry.widget)));
  g_assert_true(GTK_IS_IMAGE(gtk_button_get_child(GTK_BUTTON(entry.widget))));
  g_assert_cmpint(gtk_image_get_pixel_size(GTK_IMAGE(
      gtk_button_get_child(GTK_BUTTON(entry.widget)))), ==, 26);
  g_assert_true(gtk_widget_get_focusable(entry.widget));
  gtk_test_accessible_assert_role(entry.widget, GTK_ACCESSIBLE_ROLE_BUTTON);
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_LABEL, "Play");
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
                                     "Start or resume music playback.");
  assert_read_string(&entry, "icon_name", "media-playback-start-symbolic");
  assert_read_string(&entry, "tooltip", "Start or resume music playback.");
  gn4_options_clear(&options);

  options = decode_button("media-playback-pause-symbolic", 26,
                           "Pause", "Pause music playback.");
  g_assert_true(gn4_apply_options(&entry, &options));
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_LABEL, "Pause");
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
                                     "Pause music playback.");
  assert_read_string(&entry, "icon_name", "media-playback-pause-symbolic");
  assert_read_string(&entry, "label", "");
  gn4_options_clear(&options);

  /* Native reads reflect actual GTK state rather than replaying requested
   * options. Text-only clients can still replace an icon with their label. */
  options = (Gn4Options){.label = "Text button"};
  g_assert_true(gn4_apply_options(&entry, &options));
  assert_read_string(&entry, "label", "Text button");
  assert_read_string(&entry, "icon_name", "");
  clear_fixture(&entry);
}

static void test_invalid_icon_options_do_not_mutate(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_button_new_with_label("Retained"), &state);
  Gn4Options options = {.icon_name = "media-skip-backward-symbolic",
                        .has_icon_size = TRUE, .icon_size = 0,
                        .accessible_label = "Must not be applied"};
  g_assert_false(gn4_apply_options(&entry, &options));
  g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(entry.widget)), ==, "Retained");
  options.icon_size = 257;
  g_assert_false(gn4_apply_options(&entry, &options));
  options.icon_size = NAN;
  g_assert_false(gn4_apply_options(&entry, &options));
  options.icon_size = 18.5;
  g_assert_false(gn4_apply_options(&entry, &options));
  options.icon_size = 18;
  g_assert_true(gn4_apply_options(&entry, &options));
  clear_fixture(&entry);

  entry = fixture(gtk_label_new("Retained"), &state);
  g_assert_false(gn4_apply_options(&entry, &options));
  g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(entry.widget)), ==, "Retained");
  clear_fixture(&entry);
}

static void test_previous_hint_survives_disabled_state(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_button_new(), &state);
  Gn4Options options = decode_button("media-skip-backward-symbolic", 18,
      "Previous track", "No previous track in this listening session yet.");
  options.has_enabled = TRUE;
  options.enabled = FALSE;
  g_assert_true(gn4_apply_options(&entry, &options));
  g_assert_false(gtk_widget_get_sensitive(entry.widget));
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_LABEL,
                                     "Previous track");
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
                                     "No previous track in this listening session yet.");
  gn4_options_clear(&options);
  options = (Gn4Options){.has_enabled = TRUE, .enabled = TRUE,
      .accessible_description = "Replay the previous track from this listening session."};
  g_assert_true(gn4_apply_options(&entry, &options));
  g_assert_true(gtk_widget_get_sensitive(entry.widget));
  g_assert_true(gtk_widget_get_focusable(entry.widget));
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_LABEL,
                                     "Previous track");
  gtk_test_accessible_assert_property(entry.widget, GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
                                     "Replay the previous track from this listening session.");
  clear_fixture(&entry);
}

static void test_listening_stylesheet(void) {
  char *css = NULL, *parse_error = NULL;
  GError *error = NULL;
  const char *path = g_getenv("ERM_CONTROLS_TEST_CSS");
  g_assert_nonnull(path);
  g_assert_true(g_file_get_contents(path, &css, NULL, &error));
  g_assert_no_error(error);
  Gn4State state = {.stylesheets = g_hash_table_new_full(
      g_str_hash, g_str_equal, g_free, g_object_unref)};
  g_assert_true(gn4_set_stylesheet(&state, "erm-controls-test", css, &parse_error));
  g_assert_null(parse_error);
  gn4_remove_stylesheet(&state, "erm-controls-test");
  g_hash_table_destroy(state.stylesheets);
  g_free(css);
}

int main(int argc, char **argv) {
  g_test_init(&argc, &argv, NULL);
  g_log_set_always_fatal(G_LOG_LEVEL_ERROR | G_LOG_LEVEL_CRITICAL);
  if (!gtk_init_check()) {
    g_printerr("A GTK display is required; run with xvfb-run -a.\n");
    return 77;
  }
  g_test_add_func("/controls/icon-accessibility-and-updates", test_icon_accessibility_and_state_updates);
  g_test_add_func("/controls/invalid-options", test_invalid_icon_options_do_not_mutate);
  g_test_add_func("/controls/previous-disabled-hint", test_previous_hint_survives_disabled_state);
  g_test_add_func("/controls/listening-stylesheet", test_listening_stylesheet);
  int result = g_test_run();
  g_free(last_reply);
  return result;
}
