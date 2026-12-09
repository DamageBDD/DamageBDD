/* Exercises the actual native chat code with real GTK widgets, while capturing
 * outbound Erlang events locally. Requires a display (xvfb-run works).
 * This tests handler routing/state, not physical input-method integration. */
#include <ei.h>
static int capture_reg_send(ei_cnode *, int, char *, char *, int);
#define ei_reg_send capture_reg_send
#define main gtknode4_application_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send

static char *last_event;
static unsigned sent_events;

static int capture_reg_send(ei_cnode *ec, int fd, char *server,
                             char *buffer, int length) {
  (void)ec; (void)fd; (void)server;
  g_free(last_event);
  last_event = g_memdup2(buffer, (gsize)length);
  sent_events++;
  return 0;
}

static Gn4Widget fixture(GtkWidget *widget, Gn4State *state) {
  g_object_ref_sink(widget);
  return (Gn4Widget){.id = 12, .widget = widget, .signal_widget = widget,
                     .state = state};
}

static void clear_fixture(Gn4Widget *entry) {
  gn4_disconnect_widget_signals(entry);
  if (GTK_IS_WINDOW(entry->widget))
    gtk_window_destroy(GTK_WINDOW(entry->widget));
  g_object_unref(entry->widget);
}

static void assert_event(const char *event_type, const char *key, const char *text) {
  int index = 0, version, arity;
  long id;
  unsigned long long sequence;
  char atom[128];
  g_assert_cmpint(ei_decode_version(last_event, &index, &version), ==, 0);
  g_assert_cmpint(ei_decode_tuple_header(last_event, &index, &arity), ==, 0);
  g_assert_cmpint(arity, ==, 6);
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, "gtknode4");
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, "event");
  ei_decode_ulonglong(last_event, &index, &sequence);
  ei_decode_long(last_event, &index, &id);
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, event_type);
  ei_decode_map_header(last_event, &index, &arity); g_assert_cmpint(arity, ==, 2);
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, "key");
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, key);
  ei_decode_atom(last_event, &index, atom); g_assert_cmpstr(atom, ==, "text");
  char *actual = gn4_decode_string(last_event, &index);
  g_assert_cmpstr(actual, ==, text);
  g_free(actual);
}

static void test_submit_and_ime(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_text_view_new(), &state);
  Gn4Options opts = {.has_submit_on_enter = TRUE, .submit_on_enter = TRUE,
                    .text = "First line\nSecond line — UTF-8"};
  g_assert_true(gn4_apply_options(&entry, &opts));
  unsigned before = sent_events;
  g_assert_false(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0,
                                     GDK_SHIFT_MASK, &entry));
  g_assert_false(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0,
                                     GDK_CONTROL_MASK, &entry));
  gn4_chat_preedit_changed(GTK_TEXT_VIEW(entry.widget), "候補", &entry);
  g_assert_false(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0, 0, &entry));
  g_assert_cmpuint(sent_events, ==, before);
  gn4_chat_preedit_changed(GTK_TEXT_VIEW(entry.widget), "", &entry);
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0, 0, &entry));
  assert_event("keypress", "return", opts.text);
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0, 0, &entry));
  g_assert_cmpuint(sent_events, ==, before + 1);
  gn4_chat_key_released(NULL, GDK_KEY_Return, 0, 0, &entry);
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_KP_Enter, 0, 0, &entry));
  g_assert_cmpuint(sent_events, ==, before + 2);
  gn4_chat_key_released(NULL, GDK_KEY_KP_Enter, 0, 0, &entry);
  gtk_text_view_set_editable(GTK_TEXT_VIEW(entry.widget), FALSE);
  g_assert_false(gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0, 0, &entry));
  clear_fixture(&entry);
}

static void test_window_shortcuts(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_window_new(), &state);
  Gn4Options opts = {.has_chat_shortcuts = TRUE, .chat_shortcuts = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_n, 0, GDK_CONTROL_MASK, &entry));
  assert_event("keypress", "new_chat", "");
  gn4_chat_key_released(NULL, GDK_KEY_n, 0, 0, &entry);
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_l, 0, GDK_CONTROL_MASK, &entry));
  assert_event("keypress", "focus_composer", "");
  gn4_chat_key_released(NULL, GDK_KEY_l, 0, 0, &entry);
  g_assert_false(gn4_chat_key_pressed(NULL, GDK_KEY_n, 0,
      GDK_CONTROL_MASK | GDK_SHIFT_MASK, &entry));
  g_assert_true(gn4_chat_key_pressed(NULL, GDK_KEY_Escape, 0, 0, &entry));
  assert_event("keypress", "escape", "");
  clear_fixture(&entry);
}

static void test_markup_selection_and_clipboard(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_label_new("original"), &state);
  Gn4Options opts = {.markup = "<b>Safe &amp; sound</b>",
                    .has_selectable = TRUE, .selectable = TRUE,
                    .has_wrap = TRUE, .wrap = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(entry.widget)), ==, "Safe & sound");
  g_assert_nonnull(gtk_label_get_attributes(GTK_LABEL(entry.widget)));
  g_assert_true(gtk_label_get_selectable(GTK_LABEL(entry.widget)));
  g_assert_cmpint(gtk_label_get_wrap_mode(GTK_LABEL(entry.widget)), ==,
                  PANGO_WRAP_WORD_CHAR);
  opts.markup = "<script>invalid</script>";
  g_assert_false(gn4_apply_options(&entry, &opts));
  g_assert_cmpstr(gtk_label_get_text(GTK_LABEL(entry.widget)), ==, "Safe & sound");
  opts = (Gn4Options){.text = "plain", .clipboard_text = "copy exactly\n<a>"};
  g_assert_true(gn4_apply_options(&entry, &opts));
  g_assert_null(gtk_label_get_attributes(GTK_LABEL(entry.widget)));
  GdkContentProvider *provider = gdk_clipboard_get_content(
      gtk_widget_get_clipboard(entry.widget));
  GValue value = G_VALUE_INIT;
  GError *error = NULL;
  g_value_init(&value, G_TYPE_STRING);
  g_assert_true(gdk_content_provider_get_value(provider, &value, &error));
  g_assert_no_error(error);
  g_assert_cmpstr(g_value_get_string(&value), ==, opts.clipboard_text);
  g_value_unset(&value);
  clear_fixture(&entry);
}

static void test_secret_activation(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_entry_new(), &state);
  Gn4Options opts = {.has_secret = TRUE, .secret = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  gtk_editable_set_text(GTK_EDITABLE(entry.widget), "test-credential-not-for-events");
  g_assert_false(gtk_entry_get_visibility(GTK_ENTRY(entry.widget)));
  gn4_on_entry_activate(GTK_ENTRY(entry.widget), &entry);
  assert_event("activate", "return", "");
  clear_fixture(&entry);
}

static void test_chat_stylesheet(void) {
  const char *path = g_getenv("ERM_CHAT_TEST_CSS");
  g_assert_nonnull(path);
  char *css = NULL;
  GError *error = NULL;
  g_assert_true(g_file_get_contents(path, &css, NULL, &error));
  g_assert_no_error(error);
  Gn4State state = {.stylesheets = g_hash_table_new_full(
      g_str_hash, g_str_equal, g_free, g_object_unref)};
  char *parse_error = NULL;
  gboolean loaded = gn4_set_stylesheet(&state, "erm-chat-test", css, &parse_error);
  if (parse_error)
    g_test_message("Stylesheet failed: %s", parse_error);
  g_assert_true(loaded);
  gn4_remove_stylesheet(&state, "erm-chat-test");
  g_hash_table_destroy(state.stylesheets);
  g_free(parse_error);
  g_free(css);
}

static void finish_pending_scroll(Gn4Widget *entry) {
  /* Invoke the real callback after removing its registered source. Tests
   * adjustment behavior without depending on compositor frame timing. */
  if (entry->chat_scroll_tick)
    gtk_widget_remove_tick_callback(entry->widget, entry->chat_scroll_tick);
  entry->chat_scroll_tick = 0;
  entry->chat_scroll_frames = 1;
  g_assert_false(gn4_chat_scroll_tick(entry->widget, NULL, entry));
}

static void test_scroll_follow_and_destroy(void) {
  Gn4State state = {0};
  Gn4Widget entry = fixture(gtk_scrolled_window_new(), &state);
  Gn4Options opts = {.has_follow_bottom = TRUE, .follow_bottom = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  gtk_adjustment_configure(entry.chat_adjustment, 900, 0, 1000, 1, 10, 100);
  g_assert_true(entry.chat_bottom_pinned);
  gtk_adjustment_set_value(entry.chat_adjustment, 300);
  g_assert_false(entry.chat_bottom_pinned);
  gtk_adjustment_set_upper(entry.chat_adjustment, 1200);
  finish_pending_scroll(&entry);
  g_assert_cmpfloat(gtk_adjustment_get_value(entry.chat_adjustment), ==, 300);
  opts = (Gn4Options){.has_scroll_end = TRUE, .scroll_end = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  finish_pending_scroll(&entry);
  g_assert_cmpfloat(gtk_adjustment_get_value(entry.chat_adjustment), ==, 1100);
  gtk_adjustment_set_upper(entry.chat_adjustment, 1400);
  finish_pending_scroll(&entry);
  g_assert_cmpfloat(gtk_adjustment_get_value(entry.chat_adjustment), ==, 1300);
  opts = (Gn4Options){.has_scroll_value = TRUE, .scroll_value = 240,
                     .has_scroll_end = TRUE, .scroll_end = TRUE};
  g_assert_true(gn4_apply_options(&entry, &opts));
  finish_pending_scroll(&entry);
  g_assert_cmpfloat(gtk_adjustment_get_value(entry.chat_adjustment), ==, 240);
  g_assert_false(entry.chat_bottom_pinned);
  opts.scroll_value = -100;
  g_assert_true(gn4_apply_options(&entry, &opts));
  finish_pending_scroll(&entry);
  g_assert_cmpfloat(gtk_adjustment_get_value(entry.chat_adjustment), ==, 0);
  g_assert_true(gn4_apply_options(&entry, &opts));
  g_assert_cmpuint(entry.chat_scroll_tick, !=, 0);
  clear_fixture(&entry);
  while (g_main_context_iteration(NULL, FALSE)) {}
}

int main(int argc, char **argv) {
  g_test_init(&argc, &argv, NULL);
  g_log_set_always_fatal(G_LOG_LEVEL_ERROR | G_LOG_LEVEL_CRITICAL);
  if (!gtk_init_check()) {
    g_printerr("A GTK display is required; run with xvfb-run -a.\n");
    return 77;
  }
  g_test_add_func("/chat/submit-ime-repeat", test_submit_and_ime);
  g_test_add_func("/chat/window-shortcuts", test_window_shortcuts);
  g_test_add_func("/chat/markup-selection-clipboard", test_markup_selection_and_clipboard);
  g_test_add_func("/chat/secret-activation", test_secret_activation);
  g_test_add_func("/chat/stylesheet", test_chat_stylesheet);
  g_test_add_func("/chat/follow-scroll-cleanup", test_scroll_follow_and_destroy);
  int result = g_test_run();
  g_free(last_event);
  return result;
}
