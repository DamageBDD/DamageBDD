/* The X11 panel, warm picker and GTKGS apps run in separate processes.
 * Only mode, the panel reservation and one-shot visibility requests cross
 * this boundary. The field and its contents remain local to its renderer. */
#ifndef ERM_KEYBOARD_CONTROL_H
#define ERM_KEYBOARD_CONTROL_H

typedef enum { KB_FOCUS, KB_TAP, KB_HIDE, KB_POLL, KB_REFRESH } ErmKbEvent;

static void erm_vk_control(ErmKeyboard *, ErmKbEvent);
static gboolean erm_vk_app_allowed(ErmKeyboard *, GtkWidget *);

static gboolean erm_vk_session_tick(gpointer data) {
  ErmKeyboard *kb = data;
  erm_vk_control(kb, KB_POLL);
  return kb->track ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

/* GTK can delegate GtkEntry focus to an internal GtkText. A weak pointer
 * distinguishes changing fields from duplicate focus notifications. */
static void erm_vk_editing(ErmKeyboard *kb, GtkWidget *field) {
  if (kb->editing == field) return;
  if (kb->editing)
    g_object_remove_weak_pointer(G_OBJECT(kb->editing), (gpointer *)&kb->editing);
  kb->editing = field;
  if (field) g_object_add_weak_pointer(G_OBJECT(field), (gpointer *)&kb->editing);
}

static Atom erm_vk_atom(GdkDisplay *display, const char *name) {
  return gdk_x11_get_xatom_by_name_for_display(display, name);
}

/* Xlib returns format-32 values in native longs, including on LP64. Only
 * consume complete, fixed-size CARDINAL properties. */
static gboolean erm_vk_read(Display *dpy, Window xid, Atom atom, gboolean take,
                            unsigned long *out, unsigned long count) {
  Atom type;
  int format;
  unsigned long n, rest;
  unsigned char *raw = NULL;
  int rc = XGetWindowProperty(dpy, xid, atom, 0, count, take, XA_CARDINAL,
                              &type, &format, &n, &rest, &raw);
  gboolean valid = rc == Success && type == XA_CARDINAL && format == 32 &&
                   n == count && rest == 0 && raw;
  if (valid) memcpy(out, raw, sizeof(*out) * count);
  if (raw) XFree(raw);
  return valid;
}

static void erm_vk_publish(ErmKeyboard *kb, int status) {
  if (status == kb->published) return;
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  GdkSurface *s = root ? gtk_native_get_surface(GTK_NATIVE(root)) : NULL;
  if (s && !gdk_surface_is_destroyed(s)) {
    GdkDisplay *display = gdk_surface_get_display(s);
    Display *dpy = gdk_x11_display_get_xdisplay(display);
    Window owner = gdk_x11_surface_get_xid(s);
    Atom key = erm_vk_atom(display, "_ERM_KEYBOARD_STATUS");
    if (status) {
      unsigned long value = status;
      XChangeProperty(dpy, owner, key, XA_CARDINAL, 32, PropModeReplace,
                      (unsigned char *)&value, 1);
    } else {
      XDeleteProperty(dpy, owner, key);
      XDeleteProperty(dpy, owner, erm_vk_atom(display, "_ERM_KEYBOARD_REQUEST"));
    }
    XFlush(dpy);
  }
  kb->published = status;
}

static void erm_vk_end_session(ErmKeyboard *kb) {
  g_clear_handle_id(&kb->track, g_source_remove);
  g_clear_handle_id(&kb->hardware_watch, g_source_remove);
  erm_vk_publish(kb, 0);
  erm_vk_editing(kb, NULL);
  kb->auto_recheck_at = 0;
  kb->wanted = FALSE;
  if (gtk_widget_get_visible(kb->panel)) erm_vk_show(kb, NULL);
}

/* The live panel's Auto setting means hardware detection, even if the
 * launcher used to force the keyboard on. Reuse the existing focus poll
 * for hotplug without rebuilding the layout or resetting Shift. */
static void erm_vk_auto_visibility(ErmKeyboard *kb) {
#ifdef __linux__
  kb->wanted = erm_dm_keyboard_policy(NULL, "/sys/class/input") == DM_KB_SHOW;
  kb->auto_recheck_at = g_get_monotonic_time() + 2 * G_TIME_SPAN_SECOND;
#else
  kb->wanted = TRUE;
#endif
}

/* Follow focus while the dock is hidden too. A global "next" request
 * belongs only to the next active editable field, never a hover preview. */
static void erm_vk_control(ErmKeyboard *kb, ErmKbEvent event) {
  GtkWidget *field = erm_vk_field(kb->shell);
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  if (!field || !GTK_IS_WINDOW(root) || !gtk_widget_get_mapped(kb->shell) ||
      !erm_vk_active(kb)) {
    erm_vk_end_session(kb);
    return;
  }
  GdkSurface *s = gtk_native_get_surface(GTK_NATIVE(root));
  if (!s || gdk_surface_is_destroyed(s)) {
    erm_vk_end_session(kb);
    return;
  }
  GdkDisplay *display = gdk_surface_get_display(s);
  Display *dpy = gdk_x11_display_get_xdisplay(display);
  Window screen = DefaultRootWindow(dpy), owner = gdk_x11_surface_get_xid(s);
  unsigned long policy[3], next = 0, request = 0;
  gboolean managed =
      erm_vk_read(dpy, screen, erm_vk_atom(display, "_ERM_KEYBOARD_POLICY"), FALSE, policy, 3)
      && policy[0] <= 1 && policy[1] <= 128 && policy[2] <= 128 && !(policy[1] && policy[2]);
  int mode = managed ? (int)policy[0] : -1;
  kb->edge_top = managed ? (int)policy[1] : 0;
  kb->edge_bottom = managed ? (int)policy[2] : 0;
  gboolean changed = kb->editing != field || kb->policy != mode;
  erm_vk_editing(kb, field);
  kb->policy = mode;
  if (changed) kb->auto_recheck_at = 0;

  if (managed) {
    g_clear_handle_id(&kb->hardware_watch, g_source_remove);
    g_object_set_data(G_OBJECT(field), "erm-keyboard-touch", NULL);
    erm_vk_read(dpy, screen, erm_vk_atom(display, "_ERM_KEYBOARD_NEXT"), TRUE, &next, 1);
    erm_vk_read(dpy, owner, erm_vk_atom(display, "_ERM_KEYBOARD_REQUEST"), TRUE, &request, 1);
    if (next == 1 || request == 1 || request == 2) {
      /* Manual Show and Hide last for this field, including across hotplug. */
      kb->auto_recheck_at = 0;
      kb->wanted = request != 2;
    } else if (mode == 0) {
      if (changed) kb->wanted = FALSE;
    } else if (changed || event == KB_TAP ||
               (kb->auto_recheck_at && g_get_monotonic_time() >= kb->auto_recheck_at)) {
      erm_vk_auto_visibility(kb);
    }
  } else if (changed || event == KB_TAP || event == KB_REFRESH) {
    /* Standalone sessions retain the hardware and launcher defaults. */
    kb->wanted = erm_vk_app_allowed(kb, field);
  }
  if (event == KB_HIDE) {
    kb->auto_recheck_at = 0;
    kb->wanted = FALSE;
  }
  gboolean visible = gtk_widget_get_visible(kb->panel);
  if (kb->wanted) {
    if (!visible || changed || event == KB_REFRESH) erm_vk_show(kb, field);
    else if (!erm_vk_place(kb)) erm_vk_show(kb, NULL);
  } else if (visible) erm_vk_show(kb, NULL);
  erm_vk_publish(kb, gtk_widget_get_visible(kb->panel) ? 2 : 1);
  if (!kb->track) kb->track = g_timeout_add(150, erm_vk_session_tick, kb);
}

/* A first focus notification can arrive before the owner is mapped or
 * before the internal GtkText becomes the root's focus widget. */
static gboolean erm_vk_settled(gpointer data) {
  ErmKeyboard *kb = data;
  kb->settle = 0;
  erm_vk_control(kb, KB_FOCUS);
  return G_SOURCE_REMOVE;
}

static void erm_vk_defer(GtkWidget *widget, gpointer unused) {
  (void)unused;
  ErmKeyboard *kb = erm_vk_for(widget);
  if (kb && kb->detached && !kb->settle)
    kb->settle = g_idle_add(erm_vk_settled, kb);
}

static void erm_vk_focus_change(GtkEventControllerFocus *controller, gpointer widget) {
  (void)controller;
  erm_vk_defer(widget, NULL);
}
#endif
