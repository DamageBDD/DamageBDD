/* Exercise the real PAM dialog without a seat, user credentials or greetd. */
#define main erm_greetd_auth_main
#include "../../c_src/erm_greetd_auth.c"
#undef main

static GtkWidget *button_named(GtkWidget *parent, const char *text) {
  if (GTK_IS_BUTTON(parent) && !g_strcmp0(gtk_button_get_label(GTK_BUTTON(parent)), text))
    return parent;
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
};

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
  g_assert_cmpint(gtk_widget_get_width(prompt_window), <=, 360);
  g_assert_cmpint(gtk_widget_get_height(prompt_window), <=, 640);
  for (GtkWidget *key = gtk_widget_get_first_child(kb->grid); key;
       key = gtk_widget_get_next_sibling(key)) {
    graphene_rect_t rect;
    g_assert_true(gtk_widget_compute_bounds(key, prompt_window, &rect));
    g_assert_cmpfloat(rect.origin.x, >=, 0);
    g_assert_cmpfloat(rect.origin.y, >=, 0);
    g_assert_cmpfloat(rect.origin.x + rect.size.width, <=, 360);
    g_assert_cmpfloat(rect.origin.y + rect.size.height, <=, 640);
    g_assert_false(gtk_widget_get_focusable(key));
  }
  gboolean finish = test->step == G_N_ELEMENTS(keys);
  const char *label = finish ? (test->cancel ? "Cancel" : "↵") : keys[test->step++];
  GtkWidget *button = button_named(prompt_window, label);
  g_assert_nonnull(button);
  g_assert_true(gtk_widget_get_mapped(button));
  g_signal_emit_by_name(button, "clicked");
  return finish ? G_SOURCE_REMOVE : G_SOURCE_CONTINUE;
}

static void challenge(enum prompt_kind kind, gboolean cancel) {
  struct challenge test = {kind, cancel, 0};
  g_timeout_add(35, exercise_prompt, &test);
  char *answer = prompt(kind == PROMPT_SECRET ? "Password" : "Verification code", kind);
  g_assert_cmpint(prompt_cancelled, ==, cancel);
  g_assert_cmpstr(answer, ==, cancel ? NULL : "heA !9");
  g_free(answer);
  g_assert_null(prompt_entry);
  g_assert_null(prompt_window);
}

int main(void) {
  alarm(10);
  /* Keep the parent channel open even in noninteractive CI. */
  int channel[2];
  g_assert_cmpint(pipe(channel), ==, 0);
  g_assert_cmpint(dup2(channel[0], STDIN_FILENO), ==, STDIN_FILENO);
  if (channel[0] != STDIN_FILENO) close(channel[0]);
  gtk_init();
  install_prompt_style();
  challenge(PROMPT_SECRET, FALSE);
  challenge(PROMPT_VISIBLE, FALSE);
  challenge(PROMPT_SECRET, TRUE);
  close(channel[1]);
  return 0;
}
