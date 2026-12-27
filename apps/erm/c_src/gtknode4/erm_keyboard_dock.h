/* Only compiled into GTKGS on X11. Secret entry and key handling stay in
 * the same process as the field. This surface never injects X key events. */
#ifndef ERM_KEYBOARD_DOCK_H
#define ERM_KEYBOARD_DOCK_H
#include "erm_keyboard_area.h"

static void erm_vk_insets(ErmKeyboard *kb, int top, int bottom) {
  if (top == gtk_widget_get_margin_top(kb->scroll) &&
      bottom == gtk_widget_get_margin_bottom(kb->scroll)) return;
  /* A popup must not grow by the space we just reserved. */
  GtkPolicyType policy = top || bottom ? GTK_POLICY_AUTOMATIC : GTK_POLICY_EXTERNAL;
  gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(kb->scroll), policy, policy);
  gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(kb->scroll),
                                                  !top && !bottom);
  GtkWidget *viewport = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(kb->scroll));
  if (GTK_IS_VIEWPORT(viewport))
    gtk_viewport_set_scroll_to_focus(GTK_VIEWPORT(viewport), !top && !bottom);
  gtk_widget_set_margin_top(kb->scroll, top);
  gtk_widget_set_margin_bottom(kb->scroll, bottom);
  erm_vk_queue_reveal(kb);
}

static gboolean erm_vk_close_dock(GtkWindow *dock, gpointer shell) {
  (void)dock;
  ErmKeyboard *kb = g_object_get_data(G_OBJECT(shell), "erm-keyboard");
  if (kb) {
    kb->auto_recheck_at = 0;
    kb->wanted = FALSE;
    erm_vk_show(kb, NULL);
  }
  return TRUE;
}

static void erm_vk_create_dock(ErmKeyboard *kb, GtkWindow *owner) {
  kb->dock = gtk_window_new();
  GtkWindow *dock = GTK_WINDOW(kb->dock);
  gtk_window_set_title(dock, "ERM Keyboard");
  gtk_window_set_decorated(dock, FALSE);
  gtk_widget_set_focusable(kb->dock, FALSE);
  gtk_widget_add_css_class(kb->dock, "erm-keyboard-surface");
  gtk_window_set_transient_for(dock, owner);
  /* The keyboard must remain clickable inside modal application flows,
   * including askpass. It has no focusable controls of its own. */
  GtkWindowGroup *group = gtk_window_group_new();
  gtk_window_group_add_window(group, dock);
  g_object_unref(group);
  gtk_window_set_child(dock, kb->panel);
  g_signal_connect_object(dock, "close-request", G_CALLBACK(erm_vk_close_dock), kb->shell, 0);
}

/* X11 overlay focus may precede GTK's is-active notification. In the
 * common case GTK already knows the focused child and no X round trip is
 * needed. A GTK focus proxy can also be a child of the input window. */
static gboolean erm_vk_active(ErmKeyboard *kb) {
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  if (!GTK_IS_WINDOW(root)) return FALSE;
  if (gtk_window_is_active(GTK_WINDOW(root))) return TRUE;
  if (!kb->detached) return FALSE;
  GdkSurface *s = gtk_native_get_surface(GTK_NATIVE(root));
  if (!s || gdk_surface_is_destroyed(s)) return FALSE;
  GdkDisplay *display = gdk_surface_get_display(s);
  Display *dpy = gdk_x11_display_get_xdisplay(display);
  Window owner = gdk_x11_surface_get_xid(s), focus;
  int revert;
  XGetInputFocus(dpy, &focus, &revert);
  if (focus == owner) return TRUE;
  if (focus == None || focus == PointerRoot || focus == DefaultRootWindow(dpy)) return FALSE;
  Window parent, screen, *children = NULL;
  unsigned int count;
  gdk_x11_display_error_trap_push(display);
  Status ok = XQueryTree(dpy, focus, &screen, &parent, &children, &count);
  gdk_x11_display_error_trap_pop_ignored(display);
  if (children) XFree(children);
  return ok && parent == owner;
}

static gboolean erm_vk_place(ErmKeyboard *kb) {
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  if (!GTK_IS_WINDOW(root) || !gtk_widget_get_mapped(kb->shell) ||
      !erm_vk_active(kb)) return FALSE;
  GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(root));
  GdkDisplay *display = gtk_widget_get_display(kb->shell);
  if (!surface || gdk_display_is_closed(display)) return FALSE;
  GdkMonitor *monitor = gdk_display_get_monitor_at_surface(display, surface);
  if (!monitor) return FALSE;
  GdkRectangle screen;
  gdk_monitor_get_geometry(monitor, &screen);
  Display *dpy = gdk_x11_display_get_xdisplay(display);
  Window owner = gdk_x11_surface_get_xid(surface), child;
  int scale = gdk_surface_get_scale_factor(surface);
  /* Keep the panel controls reachable on both top and bottom docks.
   * The panel reports root pixels even for a scale-2 application. */
  int above = (kb->edge_top + scale - 1) / scale;
  int below = (kb->edge_bottom + scale - 1) / scale;
  screen.y += above;
  screen.height -= above + below;
  int x, y;
  if (!XTranslateCoordinates(dpy, owner, DefaultRootWindow(dpy), 0, 0, &x, &y, &child))
    return FALSE;

  /* Decorations are outside the scrollable client. An initial map may
   * precede the first widget allocation. The next layout corrects it. */
  int top = y / scale - screen.y, height = gdk_surface_get_height(surface);
  graphene_rect_t bounds;
  if (gtk_widget_compute_bounds(kb->shell, GTK_WIDGET(root), &bounds) && bounds.size.height > 1) {
    top += (int)bounds.origin.y;
    height = (int)bounds.size.height;
  }
  ErmKeyboardArea a = erm_keyboard_area(screen.width, screen.height, top, height);
  if (a.height < 1 || screen.width < 1) return FALSE;
  if (!kb->dock) erm_vk_create_dock(kb, GTK_WINDOW(root));
  gboolean opening = !gtk_widget_get_visible(kb->dock);
  gboolean compact = a.height < 256;
  if (compact != kb->compact) {
    kb->compact = compact;
    erm_vk_suggest(kb, erm_vk_field(kb->shell));
  }
  if (compact) gtk_widget_add_css_class(kb->panel, "compact");
  else gtk_widget_remove_css_class(kb->panel, "compact");
  if (screen.width >= 700 && a.height >= 300) gtk_widget_add_css_class(kb->panel, "roomy");
  else gtk_widget_remove_css_class(kb->panel, "roomy");
  gtk_widget_add_css_class(GTK_WIDGET(root), "erm-keyboard-open");
  erm_vk_insets(kb, a.inset_top, a.inset_bottom);

  GdkRectangle rect = {screen.x * scale, (screen.y + a.y) * scale,
                       screen.width * scale, a.height * scale};
  if (!opening && gdk_rectangle_equal(&kb->placement, &rect)) return TRUE;
  gtk_window_set_default_size(GTK_WINDOW(kb->dock), screen.width, a.height);
  if (!gtk_widget_get_realized(kb->dock)) gtk_widget_realize(kb->dock);
  GdkSurface *keys = gtk_native_get_surface(GTK_NATIVE(kb->dock));
  Window xid = gdk_x11_surface_get_xid(keys);
  if (opening) {
    /* Bypass floating placement and focus-on-map. Identify the owner so
     * pointer dismissal in the panel can distinguish a key from outside. */
    XSetWindowAttributes attrs = {.override_redirect = True};
    XChangeWindowAttributes(dpy, xid, CWOverrideRedirect, &attrs);
    XWMHints hints = {.flags = InputHint, .input = False};
    XSetWMHints(dpy, xid, &hints);
    XChangeProperty(dpy, xid, XInternAtom(dpy, "_ERM_VIRTUAL_KEYBOARD", False),
                    XA_WINDOW, 32, PropModeReplace, (unsigned char *)&owner, 1);
    XMoveWindow(dpy, xid, rect.x, rect.y);
    gtk_widget_set_visible(kb->dock, TRUE);
  }
  XMoveResizeWindow(dpy, xid, rect.x, rect.y, rect.width, rect.height);
  XRaiseWindow(dpy, xid);
  XFlush(dpy);
  kb->placement = rect;
  erm_vk_queue_reveal(kb);
  return TRUE;
}

static void erm_vk_hide_dock(ErmKeyboard *kb) {
  if (kb->dock) gtk_widget_set_visible(kb->dock, FALSE);
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  if (root) gtk_widget_remove_css_class(GTK_WIDGET(root), "erm-keyboard-open");
  erm_vk_insets(kb, 0, 0);
}
#endif
