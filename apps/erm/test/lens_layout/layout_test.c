/* Real GTK widgets and allocation; capture protocol events without a C-node. */
#include <ei.h>
static int capture_send(ei_cnode *, int, char *, char *, int);
#define ei_reg_send capture_send
#define main gtknode4_application_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send

static char *last_event;
static unsigned event_count;
static int capture_send(ei_cnode *ec, int fd, char *server, char *buf, int len) {
  (void)ec; (void)fd; (void)server;
  g_free(last_event);
  last_event = g_memdup2(buf, len);
  event_count++;
  return 0;
}
static void settle(void) {
  gint64 end = g_get_monotonic_time() + 150000;
  do {
    for (unsigned i = 0; i < 64 && g_main_context_pending(NULL); i++)
      g_main_context_iteration(NULL, FALSE);
    g_usleep(1000);
  } while (g_get_monotonic_time() < end);
}
static Gn4State fixture(void) {
  Gn4State st = {0};
  st.app = gtk_application_new("org.erm.LensLayoutTest", G_APPLICATION_NON_UNIQUE);
  g_assert_true(g_application_register(G_APPLICATION(st.app), NULL, NULL));
  st.widgets = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, gn4_widget_free);
  return st;
}
static void clear_fixture(Gn4State *st) {
  gn4_destroy_widget(st, 1);
  g_assert_cmpuint(g_hash_table_size(st->widgets), ==, 0);
  g_hash_table_destroy(st->widgets);
  g_object_unref(st->app);
}
static void test_icon_button(void) {
  Gn4State st = fixture();
  Gn4Widget *win = gn4_create_widget(&st, 1, "window", 0, &(Gn4Options){0});
  Gn4Options opts = {.icon_name = "media-playback-pause-symbolic",
      .tooltip = "Pause video", .accessible_label = "Pause video",
      .has_hexpand = TRUE, .hexpand = FALSE, .has_vexpand = TRUE, .vexpand = FALSE};
  Gn4Widget *button = gn4_create_widget(&st, 2, "button", win->id, &opts);
  g_assert_nonnull(button);
  g_assert_cmpstr(gtk_button_get_icon_name(GTK_BUTTON(button->widget)), ==, opts.icon_name);
  g_assert_true(GTK_IS_IMAGE(gtk_button_get_child(GTK_BUTTON(button->widget))));
  g_assert_cmpstr(gtk_widget_get_tooltip_text(button->widget), ==, "Pause video");
  gtk_test_accessible_assert_property(button->widget, GTK_ACCESSIBLE_PROPERTY_LABEL, "Pause video");
  g_assert_false(gtk_widget_get_hexpand(button->widget));
  g_assert_false(gtk_widget_get_vexpand(button->widget));
  Gn4Options update = {.icon_name = "media-playback-start-symbolic",
                      .tooltip = "Play video", .accessible_label = "Play video"};
  g_assert_true(gn4_apply_options(button, &update));
  g_assert_cmpstr(gtk_button_get_icon_name(GTK_BUTTON(button->widget)), ==, update.icon_name);
  gtk_test_accessible_assert_property(button->widget, GTK_ACCESSIBLE_PROPERTY_LABEL, "Play video");
  unsigned before = event_count;
  g_signal_emit_by_name(button->widget, "clicked");
  g_assert_cmpuint(event_count, ==, before + 1);
  g_assert_false(gn4_apply_options(win, &opts));
  clear_fixture(&st);
}
static void check_column(int window_width) {
  Gn4State st = fixture();
  Gn4Options window = {.has_width=TRUE, .width=window_width, .has_height=TRUE, .height=600};
  Gn4Widget *win = gn4_create_widget(&st, 1, "window", 0, &window);
  Gn4Options column = {.has_max_width=TRUE, .max_width=680,
                      .has_hexpand=TRUE, .hexpand=TRUE};
  Gn4Widget *box = gn4_create_widget(&st, 2, "box", 1, &column);
  g_assert_nonnull(box);
  Gn4Options text = {.text="A readable video caption wrapping at the available width.",
                    .has_wrap=TRUE, .wrap=TRUE};
  Gn4Widget *label = gn4_create_widget(&st, 3, "label", 2, &text);
  g_assert_nonnull(label);
  gtk_window_present(GTK_WINDOW(win->widget));
  settle();
  int available = gtk_widget_get_width(box->widget);
  int actual = gtk_widget_get_width(box->signal_widget);
  g_assert_cmpint(available, ==, window_width);
  g_assert_cmpint(actual, ==, MIN(window_width, 680));
  graphene_rect_t bounds;
  g_assert_true(gtk_widget_compute_bounds(box->signal_widget, box->widget, &bounds));
  g_assert_cmpfloat_with_epsilon(bounds.origin.x, (available-actual)/2., 1.);
  /* Reconfiguration keeps the same logical children and changes only limit. */
  g_assert_true(gn4_apply_options(box, &(Gn4Options){.has_max_width=TRUE,.max_width=520}));
  settle();
  g_assert_cmpint(gtk_widget_get_width(box->signal_widget), ==, MIN(window_width,520));
  g_assert_false(gn4_apply_options(label, &column));
  g_assert_false(gn4_apply_options(box, &(Gn4Options){.has_max_width=TRUE,.max_width=0}));
  clear_fixture(&st);
}
static void test_columns(void) { check_column(360); check_column(1280); check_column(1880); }
static void test_keyboard(void) {
  Gn4State st = fixture();
  Gn4Widget *win=gn4_create_widget(&st,1,"window",0,&(Gn4Options){.has_lens_shortcuts=TRUE,.lens_shortcuts=TRUE});
  Gn4Widget *box=gn4_create_widget(&st,2,"box",1,&(Gn4Options){0});
  Gn4Widget *entry=gn4_create_widget(&st,3,"entry",box->id,&(Gn4Options){0});
  Gn4Widget *button=gn4_create_widget(&st,4,"button",box->id,&(Gn4Options){.label="Action"});
  gtk_window_set_focus(GTK_WINDOW(win->widget),NULL);
  unsigned before=event_count;
  g_assert_true(gn4_chat_key_pressed(NULL,GDK_KEY_Down,0,0,win));
  g_assert_cmpuint(event_count,==,before+1);
  g_assert_true(gn4_chat_key_pressed(NULL,GDK_KEY_Down,0,0,win));
  g_assert_cmpuint(event_count,==,before+1);
  gn4_chat_key_released(NULL,GDK_KEY_Down,0,0,win);
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_Down,0,GDK_CONTROL_MASK,win));
  gtk_window_set_focus(GTK_WINDOW(win->widget),entry->widget);
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_m,0,0,win));
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_space,0,0,win));
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_Right,0,0,win));
  gtk_window_set_focus(GTK_WINDOW(win->widget),button->widget);
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_space,0,0,win));
  g_assert_true(gn4_apply_options(win,&(Gn4Options){.has_lens_shortcuts=TRUE,.lens_shortcuts=FALSE}));
  g_assert_false(gn4_chat_key_pressed(NULL,GDK_KEY_Down,0,0,win));
  clear_fixture(&st);
}
int main(int argc,char **argv) {
  g_test_init(&argc,&argv,NULL); gtk_init();
  g_test_add_func("/lens/layout/icon-button",test_icon_button);
  g_test_add_func("/lens/layout/responsive-column",test_columns);
  g_test_add_func("/lens/layout/keyboard-focus",test_keyboard);
  int result=g_test_run(); g_free(last_event); return result;
}
