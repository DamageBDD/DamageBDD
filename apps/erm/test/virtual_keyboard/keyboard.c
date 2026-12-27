/* Real renderer tree, with its outbound distribution messages captured locally. */
#include <ei.h>
#ifdef __linux__
#include "../../c_src/erm_dm_keyboard.h"
/* Leave the production policy intact, redirect only its sysfs input. */
static const char *test_inputs = "";
#define erm_dm_keyboard_policy(setting, path) erm_dm_keyboard_policy((setting), test_inputs)
#endif
static int send_event(ei_cnode *, int, char *, char *, int);
#define ei_reg_send send_event
#define main gtknode4_main
#include "../../c_src/gtknode4/gtknode4.c"
#undef main
#undef ei_reg_send
#undef erm_dm_keyboard_policy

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

/* gtk_widget_compute_bounds cannot translate between two GtkRoots. */
static graphene_rect_t panel_bounds(ErmKeyboard *kb) {
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  graphene_rect_t area;
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    g_assert_true(gtk_widget_get_root(kb->panel) == GTK_ROOT(kb->dock));
    g_assert_true(gtk_window_is_active(GTK_WINDOW(root)));
    GdkDisplay *display = gtk_widget_get_display(kb->shell);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(root));
    GdkMonitor *monitor = gdk_display_get_monitor_at_surface(display, surface);
    GdkRectangle screen;
    gdk_monitor_get_geometry(monitor, &screen);
    int scale = gdk_surface_get_scale_factor(surface);
    Display *dpy = gdk_x11_display_get_xdisplay(display);
    Window owner = gdk_x11_surface_get_xid(surface);
    Window keys = gdk_x11_surface_get_xid(gtk_native_get_surface(GTK_NATIVE(kb->dock)));
    XWindowAttributes attrs;
    g_assert_true(XGetWindowAttributes(dpy, keys, &attrs));
    g_assert_true(attrs.override_redirect);
    g_assert_cmpint(attrs.map_state, ==, IsViewable);
    g_assert_cmpint(attrs.width, ==, screen.width * scale);
    g_assert_cmpint(attrs.height, ==, kb->placement.height);
    g_assert_cmpint(attrs.x, ==, screen.x * scale);
    g_assert_true(attrs.y == screen.y * scale ||
                  attrs.y + attrs.height == (screen.y + screen.height) * scale);
    Window child, focus;
    int x, y, revert;
    XGetInputFocus(dpy, &focus, &revert);
    g_assert_cmpuint(focus, ==, owner);
    g_assert_true(XTranslateCoordinates(dpy, keys, owner, 0, 0, &x, &y, &child));
    graphene_rect_init(&area, x / scale, y / scale, screen.width, attrs.height / scale);
    return area;
  }
#endif
  g_assert_true(gtk_widget_compute_bounds(kb->panel, GTK_WIDGET(root), &area));
  return area;
}

static void fits(ErmKeyboard *kb) {
  settle();
  g_assert_true(gtk_widget_get_mapped(kb->panel));
  graphene_rect_t area = panel_bounds(kb);
  int width = gtk_widget_get_width(kb->grid);
  int height = gtk_widget_get_height(kb->grid);
  g_assert_cmpfloat(width, >=, area.size.width * 0.94);
  g_assert_cmpfloat(height, >=, area.size.height * 0.79);
  for (GtkWidget *key = gtk_widget_get_first_child(kb->grid); key;
       key = gtk_widget_get_next_sibling(key)) {
    g_assert_cmpint(gtk_widget_get_width(key), >=, width / 10 - 8);
    g_assert_cmpint(gtk_widget_get_height(key), >=, height / 5 - 7);
    g_assert_cmpint(gtk_widget_get_height(key), >=, kb->compact ? 25 : 34);
  }
}

static void dismissed(ErmKeyboard *kb) {
  g_assert_false(gtk_widget_get_visible(kb->panel));
  g_assert_cmpuint(kb->hardware_watch, ==, 0);
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    g_assert_false(gtk_widget_get_visible(kb->dock));
    /* Keep listening while a field is focused but manually dismissed. */
    g_assert_true((kb->track != 0) == (kb->editing != NULL));
    g_assert_cmpint(gtk_widget_get_margin_top(kb->scroll), ==, 0);
    g_assert_cmpint(gtk_widget_get_margin_bottom(kb->scroll), ==, 0);
  }
#endif
}

#ifdef ERM_VK_DOCK
/* Exercise the same cross-client X11 protocol as the panel on an isolated
 * display. Never set global properties in a developer's normal session. */
static void set_control(Display *display, Window window, const char *name,
                        unsigned long *data, int count) {
  XChangeProperty(display, window, XInternAtom(display, name, False), XA_CARDINAL,
                  32, PropModeReplace, (unsigned char *)data, count);
  XSync(display, False);
}

static void expect_control(Display *d, Window owner, ErmKeyboard *kb, int status) {
  unsigned long value = 0;
  for (int i = 0; i < 48; ++i) {
    settle();
    value = 0;
    erm_vk_read(d, owner, XInternAtom(d, "_ERM_KEYBOARD_STATUS", False), FALSE, &value, 1);
    if (value == (unsigned long)status &&
        !!gtk_widget_get_mapped(kb->panel) == (status == 2)) break;
  }
  g_assert_cmpint(value, ==, status);
  g_assert_true(!!gtk_widget_get_mapped(kb->panel) == (status == 2));
}

#ifdef __linux__
/* An older phone launcher forces the keyboard on. The live panel still
 * owns Auto, including when a USB keyboard is docked after first focus. */
static void exercise_hardware(ErmKeyboard *kb, GtkWidget *entry, GtkWidget *secret) {
  Display *d = XOpenDisplay(NULL);
  g_assert_nonnull(d);
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  Window owner = gdk_x11_surface_get_xid(gtk_native_get_surface(GTK_NATIVE(root)));
  Window screen = DefaultRootWindow(d);
  unsigned long automatic[] = {1,38,0}, manual[] = {0,38,0}, show = 1;
  const char *attached = g_getenv("ERM_TEST_INPUT");
  g_assert_nonnull(attached);
  g_assert_true(erm_dm_has_keyboard(attached));
  test_inputs = attached;
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",automatic,3);
  expect_control(d,owner,kb,1);
  g_assert_cmpint(kb->policy, ==, 1);
  gtk_widget_grab_focus(secret);
  erm_vk_tapped(NULL,1,0,0,secret);
  expect_control(d,owner,kb,1);
  gtk_widget_grab_focus(entry);
  expect_control(d,owner,kb,1);

  /* Hotplug without changing focus. A routine check must preserve Shift. */
  test_inputs = "";
  expect_control(d,owner,kb,2);
  press(kb,"⇧");
  for (int i = 0; i < 28; ++i) settle();
  g_assert_true(kb->shift);
  test_inputs = attached;
  expect_control(d,owner,kb,1);

  /* Manual display with hardware, and dismissal without hardware, must
   * both survive a full recheck interval. */
  set_control(d,owner,"_ERM_KEYBOARD_REQUEST",&show,1);
  expect_control(d,owner,kb,2);
  for (int i = 0; i < 28; ++i) settle();
  expect_control(d,owner,kb,2);
  gtk_widget_grab_focus(secret);
  expect_control(d,owner,kb,1);
  test_inputs = "";
  gtk_widget_grab_focus(entry);
  expect_control(d,owner,kb,2);
  press(kb,"⌄");
  for (int i = 0; i < 28; ++i) settle();
  expect_control(d,owner,kb,1);
  erm_vk_tapped(NULL,1,0,0,entry);
  expect_control(d,owner,kb,2);
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",manual,3);
  expect_control(d,owner,kb,1);
  test_inputs = attached;
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",automatic,3);
  for (int i = 0; i < 8 && kb->policy != 1; ++i) settle();
  g_assert_cmpint(kb->policy, ==, 1);
  expect_control(d,owner,kb,1);
  XDeleteProperty(d,screen,XInternAtom(d,"_ERM_KEYBOARD_POLICY",False));
  XCloseDisplay(d);
  puts("Panel Auto: physical keyboard, hotplug, Shift and manual overrides passed");
}
#endif

static void exercise_controls(ErmKeyboard *kb, GtkWidget *entry, GtkWidget *secret) {
  Display *d = XOpenDisplay(NULL);
  g_assert_nonnull(d);
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  Window owner = gdk_x11_surface_get_xid(gtk_native_get_surface(GTK_NATIVE(root)));
  Window screen = DefaultRootWindow(d);
  unsigned long automatic[] = {1,0,38}, manual[] = {0,0,38}, show = 1, hide = 2;
  expect_control(d,owner,kb,1);
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",automatic,3);
  expect_control(d,owner,kb,2);
  g_assert_true(kb->placement.y + kb->placement.height <= DisplayHeight(d,DefaultScreen(d)) - 38);
  set_control(d,owner,"_ERM_KEYBOARD_REQUEST",&hide,1);
  expect_control(d,owner,kb,1);
  for (int i=0; i<4; ++i) settle();
  dismissed(kb);
  gtk_widget_grab_focus(secret);
  expect_control(d,owner,kb,2);
  g_assert_false(gtk_widget_get_visible(kb->strip));
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",manual,3);
  expect_control(d,owner,kb,1);
  gtk_widget_grab_focus(entry);
  erm_vk_tapped(NULL,1,0,0,entry);
  expect_control(d,owner,kb,1);
  set_control(d,owner,"_ERM_KEYBOARD_REQUEST",&show,1);
  expect_control(d,owner,kb,2);
  press(kb,"q");
  g_assert_cmpstr(gtk_editable_get_text(GTK_EDITABLE(entry)), ==, "q");
  press(kb,"⌄");
  expect_control(d,owner,kb,1);
  gtk_window_set_focus(GTK_WINDOW(root),NULL);
  expect_control(d,owner,kb,0);
  g_assert_cmpuint(kb->track, ==, 0);
  set_control(d,screen,"_ERM_KEYBOARD_NEXT",&show,1);
  gtk_widget_grab_focus(secret);
  expect_control(d,owner,kb,2);
  gtk_widget_grab_focus(entry);
  expect_control(d,owner,kb,1);
  automatic[1]=38; automatic[2]=0;
  set_control(d,screen,"_ERM_KEYBOARD_POLICY",automatic,3);
  expect_control(d,owner,kb,2);
  g_assert_cmpint(kb->placement.y, >=, 38);
  Window other = XCreateSimpleWindow(d,screen,0,0,10,10,0,0,0);
  XMapWindow(d,other);
  XSetInputFocus(d,other,RevertToParent,CurrentTime);
  XSync(d,False);
  expect_control(d,owner,kb,0);
  dismissed(kb);
  XDeleteProperty(d,screen,XInternAtom(d,"_ERM_KEYBOARD_POLICY",False));
  XCloseDisplay(d);
  puts("Live panel policy, manual actions, focus and one-shot request passed");
}
#endif

int main(int argc, char **argv) {
  gboolean controls = argc == 2 && !strcmp(argv[1], "--controls");
  gboolean hardware = argc == 2 && !strcmp(argv[1], "--hardware");
  gboolean small = argc == 2 && !strcmp(argv[1], "--dock-only");
  g_unsetenv("ERM_LAYOUT_PROFILE");
  g_unsetenv("PLATFORM");
  g_setenv("ERM_VIRTUAL_KEYBOARD", "0", TRUE);
  g_assert_false(erm_vk_enabled());
  g_unsetenv("ERM_VIRTUAL_KEYBOARD");
  g_assert_true(erm_vk_enabled());
#ifdef __linux__
  if (!small && !controls && !hardware && g_getenv("ERM_TEST_INPUT")) {
    test_inputs = g_getenv("ERM_TEST_INPUT");
    g_setenv("ERM_LAYOUT_PROFILE", "pinephone", TRUE);
  }
#endif
  if (small) g_setenv("ERM_VIRTUAL_KEYBOARD", "1", TRUE);
  if (controls || hardware) {
    g_assert_nonnull(g_getenv("ERM_TEST_BARE_X"));
    g_setenv("ERM_VIRTUAL_KEYBOARD", hardware ? "1" : "0", TRUE);
  }
  gtk_init();
  Gn4State st = {0};
  st.app = gtk_application_new("org.erm.KeyboardTest", G_APPLICATION_NON_UNIQUE);
  g_assert_true(g_application_register(G_APPLICATION(st.app), NULL, NULL));
  st.widgets = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, gn4_widget_free);
  Gn4Widget *win = gn4_create_widget(&st, 1, "window", 0, &(Gn4Options){0});
  GtkWindow *window = GTK_WINDOW(win->widget);
  gtk_window_set_decorated(window, FALSE);
  gtk_window_set_default_size(window, small ? 290 : 360, small ? 210 : 640);
  Gn4Options col = {.orientation = "vertical"};
  gn4_create_widget(&st, 2, "box", 1, &col);
  Gn4Widget *entry = gn4_create_widget(&st, 3, "entry", 2, &(Gn4Options){0});
  GtkEditable *edit = GTK_EDITABLE(entry->widget);
  Gn4Widget *secret = gn4_create_widget(&st, 4, "entry", 2,
      &(Gn4Options){.has_secret=TRUE, .secret=TRUE, .has_change_events=TRUE, .change_events=TRUE});
  Gn4Widget *editor = gn4_create_widget(&st, 5, "text_view", 2, &(Gn4Options){0});
  GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(editor->widget));
  gtk_window_present(window);
#ifdef ERM_VK_DOCK
  if (g_getenv("ERM_TEST_BARE_X")) {
    /* xvfb-run has no window manager to grant the picker focus. */
    settle();
    Display *dpy = gdk_x11_display_get_xdisplay(gtk_widget_get_display(win->widget));
    Window owner = gdk_x11_surface_get_xid(gtk_native_get_surface(GTK_NATIVE(window)));
    XSetInputFocus(dpy, owner, RevertToParent, CurrentTime);
    XSync(dpy, False);
  }
#endif
  gtk_widget_grab_focus(entry->widget);
  ErmKeyboard *kb = erm_vk_for(entry->widget);
  g_assert_nonnull(kb);
  settle();
#ifdef __linux__
  if (*test_inputs) {
    g_assert_false(gtk_widget_get_visible(kb->panel));
    g_assert_cmpuint(kb->hardware_watch, !=, 0);
    test_inputs = "";
    for (int i = 0; i < 45 && !gtk_widget_get_visible(kb->panel); ++i) settle();
    g_assert_cmpuint(kb->hardware_watch, ==, 0);
  }
#endif
#ifdef ERM_VK_DOCK
  if (controls || hardware) {
#ifdef __linux__
    if (hardware) exercise_hardware(kb,entry->widget,secret->widget);
    else
#endif
      exercise_controls(kb,entry->widget,secret->widget);
    gn4_destroy_widget(&st, 1);
    g_hash_table_destroy(st.widgets);
    g_object_unref(st.app);
    return 0;
  }
#endif
  fits(kb);
  if (small) {
    graphene_rect_t area = panel_bounds(kb);
    g_assert_cmpfloat(area.size.width, >, gtk_widget_get_width(win->widget));
    press(kb, "q");
    g_assert_cmpstr(gtk_editable_get_text(edit), ==, "q");
    gtk_widget_set_visible(win->widget, FALSE);
    settle();
    dismissed(kb);
    gn4_destroy_widget(&st, 1);
    g_hash_table_destroy(st.widgets);
    g_object_unref(st.app);
    puts("Independent GTKGS keyboard passed");
    return 0;
  }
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
  dismissed(kb);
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
    panel = panel_bounds(kb);
    if (field.origin.y + field.size.height <= panel.origin.y ||
        field.origin.y >= panel.origin.y + panel.size.height) break;
  }
  g_assert_cmpfloat(field.origin.y, >=, 0);
  g_assert_cmpfloat(field.origin.y + field.size.height, <=, gtk_widget_get_height(win->widget));
  g_assert_true(field.origin.y + field.size.height <= panel.origin.y ||
                field.origin.y >= panel.origin.y + panel.size.height);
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
