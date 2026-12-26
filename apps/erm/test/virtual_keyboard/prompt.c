/* Exercise the native sign-in surface without a seat, credentials or greetd. */
#define _GNU_SOURCE
#include "../../c_src/erm_dm_keyboard.h"
/* Redirect only the sysfs directory in this translation unit. */
static const char *input_dir = "";
#define erm_dm_keyboard_policy(setting, path) erm_dm_keyboard_policy((setting), input_dir)
#define main erm_greetd_auth_main
#include "../../c_src/erm_greetd_auth.c"
#undef main
#undef erm_dm_keyboard_policy

static GtkWidget *button_named(GtkWidget *parent, const char *text) {
  if (GTK_IS_BUTTON(parent)) {
    /* Only form controls can match by tooltip. The keyboard's own down
     * arrow must remain independently testable by its key label. */
    if (!g_strcmp0(gtk_button_get_label(GTK_BUTTON(parent)), text) ||
        (gtk_widget_get_focusable(parent) &&
         !g_strcmp0(gtk_widget_get_tooltip_text(parent), text))) return parent;
  }
  for (GtkWidget *w = gtk_widget_get_first_child(parent); w; w = gtk_widget_get_next_sibling(w)) {
    GtkWidget *found = button_named(w, text);
    if (found) return found;
  }
  return NULL;
}

struct challenge {
  enum prompt_kind kind;
  gboolean cancel;
  unsigned step;
  gint64 mapped_at;
};

static void click(const char *label) {
  GtkWidget *button = button_named(prompt_window, label);
  g_assert_nonnull(button);
  g_assert_true(gtk_widget_get_mapped(button));
  g_signal_emit_by_name(button, "clicked");
}

static graphene_rect_t widget_bounds(GtkWidget *widget) {
  graphene_rect_t rect;
  g_assert_true(gtk_widget_get_mapped(widget));
  g_assert_true(gtk_widget_compute_bounds(widget, prompt_window, &rect));
  return rect;
}

static void check_fullscreen(void) {
  GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(prompt_window));
  GdkMonitor *monitor = gdk_display_get_monitor_at_surface(
      gtk_widget_get_display(prompt_window), surface);
  GdkRectangle screen;
  g_assert_nonnull(monitor);
  gdk_monitor_get_geometry(monitor, &screen);
  g_assert_false(gtk_window_get_modal(GTK_WINDOW(prompt_window)));
  /* Logical dimensions also work on scaled PinePhone displays. */
  g_assert_cmpint(gtk_widget_get_width(prompt_window), ==, screen.width);
  g_assert_cmpint(gtk_widget_get_height(prompt_window), ==, screen.height);
}

static void check_layout(ErmKeyboard *kb) {
  check_fullscreen();
  int width = gtk_widget_get_width(prompt_window);
  int height = gtk_widget_get_height(prompt_window);
  graphene_rect_t panel = widget_bounds(kb->panel);
  graphene_rect_t grid = widget_bounds(kb->grid);
  g_assert_cmpfloat(panel.origin.x, <=, 4);
  g_assert_cmpfloat(panel.origin.x + panel.size.width, >=, width - 4);
  g_assert_cmpfloat(panel.origin.y + panel.size.height, >=, height - 4);
  g_assert_cmpfloat(panel.origin.y + panel.size.height, <=, height + 1);
  g_assert_cmpfloat(panel.size.height, >=, 0.45 * height);
  g_assert_cmpfloat(grid.size.width, >=, 0.94 * width);
  g_assert_cmpfloat(grid.size.height, >=, 0.90 * panel.size.height);
  GtkWidget *controls[] = {prompt_entry, button_named(prompt_window, "Cancel"),
      button_named(prompt_window, "Hide keyboard"), button_named(prompt_window, "Continue")};
  for (guint i = 0; i < G_N_ELEMENTS(controls); ++i) {
    g_assert_nonnull(controls[i]);
    graphene_rect_t rect = widget_bounds(controls[i]);
    g_assert_cmpfloat(rect.origin.x, >=, 0);
    g_assert_cmpfloat(rect.origin.y, >=, 0);
    g_assert_cmpfloat(rect.origin.x + rect.size.width, <=, width + 1);
    g_assert_cmpfloat(rect.origin.y + rect.size.height, <=, panel.origin.y + 1);
  }
  for (GtkWidget *key = gtk_widget_get_first_child(kb->grid); key;
       key = gtk_widget_get_next_sibling(key)) {
    graphene_rect_t rect = widget_bounds(key);
    g_assert_cmpfloat(rect.origin.x, >=, 0);
    g_assert_cmpfloat(rect.origin.y, >=, panel.origin.y);
    g_assert_cmpfloat(rect.origin.x + rect.size.width, <=, width + 1);
    g_assert_cmpfloat(rect.origin.y + rect.size.height, <=, height + 1);
    /* A large background with the old fixed-size grid is still a failure. */
    g_assert_cmpfloat(rect.size.width, >=, 0.07 * grid.size.width);
    g_assert_cmpfloat(rect.size.height, >=, 0.15 * grid.size.height);
    g_assert_false(gtk_widget_get_focusable(key));
  }
}

static gboolean exercise_prompt(gpointer data) {
  static const char *const keys[] = {"h", "e", "⇧", "A", "Space", "#+=", "!", "123", "9"};
  struct challenge *test = data;
  ErmKeyboard *kb = erm_vk_for(prompt_entry);
  g_assert_nonnull(kb);
  g_assert_true(kb->private_prompt);
  g_assert_true(GTK_IS_PASSWORD_ENTRY(prompt_entry) == (test->kind == PROMPT_SECRET));
  GtkText *text = GTK_TEXT(gtk_editable_get_delegate(GTK_EDITABLE(prompt_entry)));
  g_assert_true(gtk_text_get_input_hints(text) & GTK_INPUT_HINT_PRIVATE);
  g_assert_true(gtk_text_get_visibility(text) == (test->kind == PROMPT_VISIBLE));
  g_assert_false(gtk_widget_get_visible(kb->strip));
  for (guint i = 0; i < G_N_ELEMENTS(kb->words); i++)
    g_assert_cmpstr(gtk_button_get_label(GTK_BUTTON(kb->words[i])), ==, "");

  /* A layer switch creates a new grid. Wait for its first allocation. */
  if (!gtk_widget_get_mapped(kb->panel) || !gtk_widget_get_width(kb->grid))
    return G_SOURCE_CONTINUE;
  g_assert_true(erm_vk_field(kb->shell) == prompt_entry);
  /* The entry has focus during the slide. Check its final geometry afterwards. */
  if (!test->mapped_at) test->mapped_at = g_get_monotonic_time();
  if (g_get_monotonic_time() - test->mapped_at < 300000) return G_SOURCE_CONTINUE;
  check_layout(kb);
  gboolean finish = test->step == G_N_ELEMENTS(keys);
  const char *label = finish ? (test->cancel ? "Cancel" : "↵") : keys[test->step++];
  click(label);
  return finish ? G_SOURCE_REMOVE : G_SOURCE_CONTINUE;
}

static void challenge(enum prompt_kind kind, gboolean cancel) {
  struct challenge test = {.kind = kind, .cancel = cancel};
  g_timeout_add(35, exercise_prompt, &test);
  char *answer = prompt(kind == PROMPT_SECRET ? "Password" : "Verification code", kind);
  g_assert_cmpint(prompt_cancelled, ==, cancel);
  g_assert_cmpstr(answer, ==, cancel ? NULL : "heA !9");
  g_free(answer);
  g_assert_null(prompt_entry);
  g_assert_null(prompt_window);
  g_assert_cmpuint(keyboard_watch, ==, 0);
}

static gboolean exercise_dock(gpointer data) {
  unsigned *step = data;
  ErmKeyboard *kb = erm_vk_for(prompt_entry);
  g_assert_nonnull(kb);
  g_assert_false(gtk_widget_get_visible(kb->strip));
  switch (*step) {
    case 0: /* Hardware attached. Suppress automatic opening, including re-taps. */
      if (!gtk_widget_get_mapped(prompt_entry)) return G_SOURCE_CONTINUE;
      check_fullscreen();
      g_assert_true(erm_vk_field(kb->shell) == prompt_entry);
      erm_vk_tapped(NULL, 1, 0, 0, prompt_entry);
      g_assert_false(gtk_widget_get_visible(kb->panel));
      g_assert_cmpuint(keyboard_watch, !=, 0);
      click("Show keyboard");
      g_assert_cmpuint(keyboard_watch, ==, 0);
      break;
    case 1:
      if (!gtk_widget_get_mapped(kb->panel) || !gtk_widget_get_width(kb->grid))
        return G_SOURCE_CONTINUE;
      click("a");
      click("Hide keyboard");
      g_assert_false(gtk_widget_get_visible(kb->panel));
      g_assert_true(gtk_widget_grab_focus(button_named(prompt_window, "Show keyboard")));
      click("Show keyboard");
      g_assert_true(erm_vk_field(kb->shell) == prompt_entry);
      break;
    case 2:
      click("b");
      click("⌄");
      g_assert_nonnull(button_named(prompt_window, "Show keyboard"));
      click("Show keyboard");
      break;
    case 3:
      g_assert_true(gtk_widget_grab_focus(button_named(prompt_window, "Cancel")));
      g_assert_false(gtk_widget_get_visible(kb->panel));
      g_assert_true(gtk_text_grab_focus_without_selecting(
          GTK_TEXT(gtk_editable_get_delegate(GTK_EDITABLE(prompt_entry)))));
      g_assert_false(gtk_widget_get_visible(kb->panel));
      g_assert_cmpuint(keyboard_watch, !=, 0);
      input_dir = ""; /* Disconnect without another focus event. */
      break;
    default:
      if (!gtk_widget_get_mapped(kb->panel) || !gtk_widget_get_width(kb->grid))
        return G_SOURCE_CONTINUE;
      check_layout(kb);
      g_assert_cmpuint(keyboard_watch, ==, 0);
      click("⌄");
      erm_vk_tapped(NULL, 1, 0, 0, prompt_entry);
      g_assert_true(gtk_widget_get_visible(kb->panel));
      click("Continue");
      return G_SOURCE_REMOVE;
  }
  ++*step;
  return G_SOURCE_CONTINUE;
}

static gboolean exercise_notice(gpointer data) {
  (void)data;
  g_assert_null(prompt_entry);
  g_assert_null(erm_vk_for(prompt_window));
  g_assert_null(button_named(prompt_window, "Show keyboard"));
  g_assert_null(button_named(prompt_window, "Hide keyboard"));
  click("Continue");
  return G_SOURCE_REMOVE;
}

int main(int argc, char **argv) {
  alarm(20);
  /* Keep the parent channel open even in noninteractive CI. */
  int channel[2];
  g_assert_cmpint(pipe(channel), ==, 0);
  g_assert_cmpint(dup2(channel[0], STDIN_FILENO), ==, STDIN_FILENO);
  if (channel[0] != STDIN_FILENO) close(channel[0]);
  g_unsetenv("ERM_VIRTUAL_KEYBOARD");
  g_unsetenv("ERM_LAYOUT_PROFILE");
  g_unsetenv("PLATFORM");
  g_assert_false(erm_vk_enabled());
  gtk_init();
  install_prompt_style();
  challenge(PROMPT_SECRET, FALSE);
  /* Extra monitor sizes only need one pass through all three key layers. */
  if (argc == 2 && !strcmp(argv[1], "--layout-only")) {
    close(channel[1]);
    return 0;
  }
  challenge(PROMPT_VISIBLE, FALSE);
  challenge(PROMPT_SECRET, TRUE);
  input_dir = g_getenv("ERM_TEST_INPUT");
  g_assert_nonnull(input_dir);
  unsigned step = 0;
  g_timeout_add(80, exercise_dock, &step);
  char *answer = prompt("Password", PROMPT_SECRET);
  g_assert_cmpstr(answer, ==, "ab");
  g_free(answer);
  g_assert_cmpuint(keyboard_watch, ==, 0);
  for (int i = PROMPT_INFO; i <= PROMPT_ERROR; i++) {
    g_timeout_add(40, exercise_notice, NULL);
    g_assert_null(prompt("Notice", i));
  }
  close(channel[1]);
  return 0;
}
