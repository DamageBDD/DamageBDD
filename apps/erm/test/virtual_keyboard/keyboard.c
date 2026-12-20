/* Real renderer tree, with its outbound distribution messages captured locally. */
#include <ei.h>
static int send_event(ei_cnode *, int, char *, char *, int);
#define ei_reg_send send_event
#define main gtknode4_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send

static int events, submits;
static gboolean private_events;

static int send_event(ei_cnode *node, int fd, char *server, char *data, int size) {
  (void)node; (void)fd; (void)server; (void)size;
  int i = 0, version, n;
  char atom[128];
  g_assert_cmpint(ei_decode_version(data, &i, &version), ==, 0);
  ei_decode_tuple_header(data, &i, &n);
  for (int j = 0; j < 4; ++j) ei_skip_term(data, &i);
  ei_decode_atom(data, &i, atom);
  if (strcmp(atom, "keypress") == 0) ++submits;
  ei_decode_map_header(data, &i, &n);
  while (n--) {
    ei_decode_atom(data, &i, atom);
    if (!strcmp(atom, "text") && private_events) {
      char *text = gn4_decode_string(data, &i);
      g_assert_cmpstr(text, ==, "");
      g_free(text);
    } else ei_skip_term(data, &i);
  }
  ++events;
  return 0;
}

static void settle(void) {
  for (int i = 0; i < 80; ++i) {
    g_main_context_iteration(NULL, FALSE);
    g_usleep(1000);
  }
}

static void press(ErmKeyboard *kb, const char *name) {
  g_assert_true(gtk_widget_get_visible(kb->panel));
  for (GtkWidget *key = gtk_widget_get_first_child(kb->grid); key;
       key = gtk_widget_get_next_sibling(key)) {
    if (!strcmp(name, gtk_button_get_label(GTK_BUTTON(key)))) {
      g_assert_false(gtk_widget_get_focusable(key));
      g_signal_emit_by_name(key, "clicked");
      return;
    }
  }
  g_error("Missing keyboard key %s", name);
}

static void fits(ErmKeyboard *kb) {
  settle();
  g_assert_true(gtk_widget_get_mapped(kb->panel));
  g_assert_cmpint(gtk_widget_get_width(kb->shell), <=, 360);
  g_assert_cmpint(gtk_widget_get_height(kb->shell), <=, 640);
  g_assert_cmpint(gtk_widget_get_height(kb->panel), <, 320);
  for (GtkWidget *key = gtk_widget_get_first_child(kb->grid); key;
       key = gtk_widget_get_next_sibling(key)) {
    g_assert_cmpint(gtk_widget_get_width(key), >=, 29);
    g_assert_cmpint(gtk_widget_get_height(key), >=, 40);
  }
}

int main(void) {
  g_setenv("ERM_LAYOUT_PROFILE", "pinephone", TRUE);
  g_setenv("ERM_VIRTUAL_KEYBOARD", "0", TRUE);
  g_assert_false(erm_vk_enabled());
  g_unsetenv("ERM_VIRTUAL_KEYBOARD");
  g_assert_true(erm_vk_enabled());
  gtk_init();
  Gn4State st = {0};
  st.app = gtk_application_new("org.erm.KeyboardTest", G_APPLICATION_NON_UNIQUE);
  g_assert_true(g_application_register(G_APPLICATION(st.app), NULL, NULL));
  st.widgets = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, gn4_widget_free);
  Gn4Widget *win = gn4_create_widget(&st, 1, "window", 0, &(Gn4Options){0});
  GtkWindow *window = GTK_WINDOW(win->widget);
  gtk_window_set_decorated(window, FALSE);
  gtk_window_set_default_size(window, 360, 640);
  Gn4Options col = {.orientation = "vertical"};
  gn4_create_widget(&st, 2, "box", 1, &col);
  Gn4Widget *entry = gn4_create_widget(&st, 3, "entry", 2, &(Gn4Options){0});
  GtkEditable *edit = GTK_EDITABLE(entry->widget);
  Gn4Widget *secret = gn4_create_widget(&st, 4, "entry", 2,
      &(Gn4Options){.has_secret=TRUE, .secret=TRUE, .has_change_events=TRUE, .change_events=TRUE});
  Gn4Widget *editor = gn4_create_widget(&st, 5, "text_view", 2, &(Gn4Options){0});
  GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor->widget));
  gtk_window_present(window);
  gtk_widget_grab_focus(entry->widget);
  ErmKeyboard *kb = erm_vk_for(entry->widget);
  g_assert_nonnull(kb);
  fits(kb);
  press(kb, "h"); press(kb, "e"); press(kb, "l");
  g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(kb->words[0])), ==, "hello");
  g_signal_emit_by_name(kb->words[0], "clicked");
  g_assert_cmpstr(gtk_editable_get_text(edit), ==, "hello");
  gtk_editable_set_text(edit, "é世界");
  gtk_editable_select_region(edit, 1, 2);
  press(kb, "⇧"); press(kb, "Q"); press(kb, "z"); press(kb, "⌫");
  g_assert_cmpstr(gtk_editable_get_text(edit), ==, "éQ界");
  press(kb, "#+="); fits(kb);
  press(kb, "→"); press(kb, "@"); press(kb, "\\"); press(kb, "_");
  g_assert_cmpstr(gtk_editable_get_text(edit), ==, "éQ界@\\_");
  press(kb, "123"); fits(kb); press(kb, "7");
  press(kb, "⌄");
  g_assert_false(gtk_widget_get_visible(kb->panel));
  erm_vk_tapped(NULL, 1, 0, 0, entry->widget);
  g_assert_true(gtk_widget_get_visible(kb->panel));
  gtk_widget_grab_focus(secret->widget);
  private_events = TRUE;
  press(kb, "h"); press(kb, "e"); press(kb, "l"); press(kb, "↵");
  g_assert_cmpint(events, >=, 4);
  g_assert_false(gtk_widget_get_visible(kb->strip));
  for (guint i=0; i<3; i++) g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(kb->words[i])), ==, "");
  g_assert_true(gn4_apply_options(secret, &(Gn4Options){.input_purpose="digits"}));
  g_assert_cmpint(kb->mode, ==, VK_NUMERIC);
  g_assert_false(gtk_entry_get_visibility(GTK_ENTRY(secret->widget)));
  press(kb, "5");
  private_events = FALSE;
  g_assert_false(gn4_apply_options(editor, &(Gn4Options){.input_purpose="password"}));
  gtk_widget_grab_focus(editor->widget);
  press(kb, "h"); press(kb, "e");
  g_assert_true(gtk_widget_is_sensitive(kb->words[0]));
  press(kb, "↵"); press(kb, "9"); press(kb, "⌫");
  g_assert_cmpint(gtk_text_buffer_get_char_count(buffer), ==, 3);
  g_assert_true(gn4_apply_options(editor, &(Gn4Options){.has_submit_on_enter=TRUE, .submit_on_enter=TRUE}));
  press(kb, "Send"); g_assert_cmpint(submits, ==, 1);
  press(kb, "↵"); g_assert_cmpint(gtk_text_buffer_get_char_count(buffer), ==, 4);
  gtk_text_view_set_editable(GTK_TEXT_VIEW(editor->widget), FALSE);
  g_assert_false(gtk_widget_get_visible(kb->panel));
  gtk_widget_grab_focus(entry->widget);
  gtk_widget_set_sensitive(entry->widget, FALSE);
  g_assert_false(gtk_widget_get_visible(kb->panel));
  gn4_destroy_widget(&st, 2);
  g_assert_null(gtk_window_get_child(window));
  /* The initial focus scroll happens before GTK reserves keyboard space.
   * Check an input near the bottom after the second allocation. */
  gn4_create_widget(&st, 7, "box", 1, &col);
  Gn4Widget *first = gn4_create_widget(&st, 8, "button", 7, &(Gn4Options){.label="Other"});
  Gn4Widget *spacer = gn4_create_widget(&st, 9, "label", 7, &(Gn4Options){.text="Profile"});
  gtk_widget_set_size_request(spacer->widget, 100, 460);
  Gn4Widget *bottom = gn4_create_widget(&st, 10, "entry", 7, &(Gn4Options){0});
  gtk_widget_grab_focus(first->widget);
  settle();
  gtk_widget_grab_focus(bottom->widget);
  kb = erm_vk_for(bottom->widget);
  fits(kb);
  graphene_rect_t field, panel;
  /* GTK may still be animating its focus scroll on this display. */
  for (int i=0; i<10; ++i) {
    settle();
    g_assert_true(gtk_widget_compute_bounds(bottom->widget, win->widget, &field));
    g_assert_true(gtk_widget_compute_bounds(kb->panel, win->widget, &panel));
    if (field.origin.y + field.size.height <= panel.origin.y) break;
  }
  g_assert_cmpfloat(field.origin.y, >=, 0);
  g_assert_cmpfloat(field.origin.y + field.size.height, <=, panel.origin.y);
  gn4_destroy_widget(&st, 7);
  Gn4Widget *late = gn4_create_widget(&st, 6, "entry", 1, &(Gn4Options){.input_purpose="pin"});
  gtk_widget_grab_focus(late->widget);
  settle();
  g_assert_false(gtk_entry_get_visibility(GTK_ENTRY(late->widget)));
  g_assert_cmpint(erm_vk_for(late->widget)->mode, ==, VK_NUMERIC);
  gn4_destroy_widget(&st, 1);
  g_assert_cmpuint(g_hash_table_size(st.widgets), ==, 0);
  g_hash_table_destroy(st.widgets);
  g_object_unref(st.app);
  puts("GTKGS virtual keyboard passed");
  return 0;
}
