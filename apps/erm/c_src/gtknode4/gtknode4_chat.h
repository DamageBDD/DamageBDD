/* Native chat affordances. Included after the protocol event helpers.
 * Everything is opt-in; other ERM widgets retain their existing behavior.
 * Gn4Widget owns these callbacks and disconnects them before destruction. */
#ifndef GTKNODE4_CHAT_H
#define GTKNODE4_CHAT_H

static void gn4_chat_emit_key(Gn4Widget *entry, const char *key,
                              const char *text) {
  ei_x_buff event;
  gn4_event_begin(entry, &event, "keypress", 2);
  ei_x_encode_atom(&event, "key");
  ei_x_encode_atom(&event, key);
  ei_x_encode_atom(&event, "text");
  ei_x_encode_binary(&event, text ? text : "",
                     text ? (long)strlen(text) : 0);
  gn4_event_send(entry, &event);
}

static void gn4_chat_preedit_changed(GtkTextView *view, const char *preedit,
                                      gpointer data) {
  Gn4Widget *entry = data;
  entry->chat_preedit = preedit && *preedit;
  g_object_set_data(G_OBJECT(view), "gn4-chat-preedit",
                    entry->chat_preedit ? GINT_TO_POINTER(1) : NULL);
}

static gboolean gn4_chat_focus_composing(GtkWindow *window) {
  GtkWidget *focus = gtk_window_get_focus(window);
  for (; focus; focus = gtk_widget_get_parent(focus))
    if (g_object_get_data(G_OBJECT(focus), "gn4-chat-preedit"))
      return TRUE;
  return FALSE;
}

static gboolean gn4_chat_key_pressed(GtkEventControllerKey *controller,
                                      guint key, guint code,
                                      GdkModifierType modifiers,
                                      gpointer data) {
  Gn4Widget *entry = data;
  GtkWidget *target = entry->signal_widget;
  GdkModifierType shortcut_modifiers = modifiers &
      (GDK_SHIFT_MASK | GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_SUPER_MASK |
       GDK_META_MASK | GDK_HYPER_MASK);
  const char *action = NULL;
  (void)controller;
  (void)code;

  if (entry->destroying || entry->suppress_events ||
      !gtk_widget_is_sensitive(entry->widget))
    return FALSE;

  if (GTK_IS_TEXT_VIEW(target) && entry->submit_on_enter) {
    if ((key != GDK_KEY_Return && key != GDK_KEY_KP_Enter) ||
        shortcut_modifiers != 0 || entry->chat_preedit ||
        !gtk_text_view_get_editable(GTK_TEXT_VIEW(target)))
      return FALSE;
    /* Ignore a held Return until release; a queued second send must not
     * become a new request after a fast response empties the composer. */
    if (entry->chat_pressed_key == key)
      return TRUE;
    entry->chat_pressed_key = key;
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(target));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
    gn4_chat_emit_key(entry, "return", text);
    g_free(text);
    return TRUE;
  }

  if (GTK_IS_WINDOW(entry->widget) && entry->lens_shortcuts && shortcut_modifiers == 0) {
    /* Keep native editing, sliders, selection, and button activation intact. */
    GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(entry->widget));
    for (GtkWidget *w = focus; w; w = gtk_widget_get_parent(w)) {
      if (GTK_IS_EDITABLE(w) || GTK_IS_TEXT_VIEW(w) || GTK_IS_RANGE(w) ||
          GTK_IS_LIST_BOX(w) || (key == GDK_KEY_space && GTK_IS_BUTTON(w)))
        return FALSE;
    }
    if (key == GDK_KEY_Down || key == GDK_KEY_Right) action = "next";
    else if (key == GDK_KEY_Up || key == GDK_KEY_Left) action = "previous";
    else if (key == GDK_KEY_space) action = "toggle_play";
    else if (gdk_keyval_to_lower(key) == GDK_KEY_m) action = "toggle_mute";
    if (action) {
      if (entry->chat_pressed_key == key) return TRUE;
      entry->chat_pressed_key = key;
      gn4_chat_emit_key(entry, action, "");
      return TRUE;
    }
  }

  if (!GTK_IS_WINDOW(entry->widget) || !entry->chat_shortcuts ||
      gn4_chat_focus_composing(GTK_WINDOW(entry->widget)))
    return FALSE;
  if (shortcut_modifiers == GDK_CONTROL_MASK) {
    guint lower = gdk_keyval_to_lower(key);
    if (lower == GDK_KEY_n)
      action = "new_chat";
    else if (lower == GDK_KEY_l)
      action = "focus_composer";
  } else if (shortcut_modifiers == 0 && key == GDK_KEY_Escape) {
    action = "escape";
  }
  if (!action)
    return FALSE;
  if (entry->chat_pressed_key == key)
    return TRUE;
  entry->chat_pressed_key = key;
  gn4_chat_emit_key(entry, action, "");
  return TRUE;
}

static void gn4_chat_key_released(GtkEventControllerKey *controller,
                                   guint key, guint code,
                                   GdkModifierType modifiers, gpointer data) {
  Gn4Widget *entry = data;
  (void)controller;
  (void)code;
  (void)modifiers;
  if (entry->chat_pressed_key == key)
    entry->chat_pressed_key = 0;
}

static void gn4_chat_focus_changed(GObject *object, GParamSpec *property,
                                    gpointer data) {
  Gn4Widget *entry = data;
  (void)property;
  /* A release can happen outside the application after focus changes. */
  if (!gtk_widget_has_focus(GTK_WIDGET(object)))
    entry->chat_pressed_key = 0;
}

static void gn4_chat_window_active_changed(GObject *object, GParamSpec *property,
                                           gpointer data) {
  Gn4Widget *entry = data;
  (void)property;
  if (!gtk_window_is_active(GTK_WINDOW(object)))
    entry->chat_pressed_key = 0;
}

static void gn4_chat_install_keys(Gn4Widget *entry) {
  if (entry->chat_keys)
    return;
  entry->chat_keys = gtk_event_controller_key_new();
  gtk_event_controller_set_propagation_phase(entry->chat_keys, GTK_PHASE_CAPTURE);
  g_signal_connect(entry->chat_keys, "key-pressed",
                   G_CALLBACK(gn4_chat_key_pressed), entry);
  g_signal_connect(entry->chat_keys, "key-released",
                   G_CALLBACK(gn4_chat_key_released), entry);
  gtk_widget_add_controller(entry->widget, entry->chat_keys);
  if (GTK_IS_TEXT_VIEW(entry->signal_widget)) {
    g_signal_connect(entry->signal_widget, "preedit-changed",
                     G_CALLBACK(gn4_chat_preedit_changed), entry);
    g_signal_connect(entry->signal_widget, "notify::has-focus",
                     G_CALLBACK(gn4_chat_focus_changed), entry);
  } else if (GTK_IS_WINDOW(entry->widget)) {
    g_signal_connect(entry->widget, "notify::is-active",
                     G_CALLBACK(gn4_chat_window_active_changed), entry);
  }
}

static gboolean gn4_chat_near_bottom(GtkAdjustment *adjustment) {
  double bottom = MAX(gtk_adjustment_get_lower(adjustment),
      gtk_adjustment_get_upper(adjustment) -
      gtk_adjustment_get_page_size(adjustment));
  return bottom - gtk_adjustment_get_value(adjustment) <= 24.0;
}

static gboolean gn4_chat_scroll_tick(GtkWidget *widget, GdkFrameClock *clock,
                                      gpointer data) {
  Gn4Widget *entry = data;
  (void)widget;
  (void)clock;
  /* Tick callbacks precede layout. Wait one frame so children appended by
   * the same command batch have updated the scroll adjustment. */
  if (entry->chat_scroll_frames > 1) {
    entry->chat_scroll_frames--;
    return G_SOURCE_CONTINUE;
  }
  entry->chat_scroll_tick = 0;
  if (!entry->destroying && entry->chat_adjustment &&
      (entry->chat_scroll_restore || entry->chat_scroll_force ||
       (entry->follow_bottom && entry->chat_bottom_pinned))) {
    GtkAdjustment *adjustment = entry->chat_adjustment;
    double lower = gtk_adjustment_get_lower(adjustment);
    double bottom = MAX(lower,
        gtk_adjustment_get_upper(adjustment) -
        gtk_adjustment_get_page_size(adjustment));
    double value = entry->chat_scroll_restore
        ? CLAMP(entry->chat_scroll_value, lower, bottom) : bottom;
    entry->chat_scroll_applying = TRUE;
    gtk_adjustment_set_value(adjustment, value);
    entry->chat_scroll_applying = FALSE;
    entry->chat_bottom_pinned = gn4_chat_near_bottom(adjustment);
  }
  entry->chat_scroll_force = FALSE;
  entry->chat_scroll_restore = FALSE;
  return G_SOURCE_REMOVE;
}

static void gn4_chat_queue_scroll(Gn4Widget *entry) {
  if (!entry->chat_scroll_tick && !entry->destroying) {
    entry->chat_scroll_frames = 2;
    entry->chat_scroll_tick = gtk_widget_add_tick_callback(
        entry->widget, gn4_chat_scroll_tick, entry, NULL);
  }
}

static void gn4_chat_adjustment_changed(GtkAdjustment *adjustment,
                                        gpointer data) {
  Gn4Widget *entry = data;
  (void)adjustment;
  if (entry->follow_bottom && entry->chat_bottom_pinned)
    gn4_chat_queue_scroll(entry);
}

static void gn4_chat_scroll_value_changed(GtkAdjustment *adjustment,
                                          gpointer data) {
  Gn4Widget *entry = data;
  if (!entry->chat_scroll_applying && !entry->chat_scroll_force &&
      !entry->chat_scroll_restore)
    entry->chat_bottom_pinned = gn4_chat_near_bottom(adjustment);
}

static void gn4_chat_install_scroll(Gn4Widget *entry) {
  if (entry->chat_adjustment)
    return;
  entry->chat_adjustment = g_object_ref(
      gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(entry->widget)));
  entry->chat_bottom_pinned = gn4_chat_near_bottom(entry->chat_adjustment);
  g_signal_connect(entry->chat_adjustment, "changed",
                   G_CALLBACK(gn4_chat_adjustment_changed), entry);
  g_signal_connect(entry->chat_adjustment, "value-changed",
                   G_CALLBACK(gn4_chat_scroll_value_changed), entry);
}

static void gn4_chat_disconnect(Gn4Widget *entry) {
  if (entry->chat_scroll_tick) {
    gtk_widget_remove_tick_callback(entry->widget, entry->chat_scroll_tick);
    entry->chat_scroll_tick = 0;
  }
  if (entry->chat_adjustment) {
    g_signal_handlers_disconnect_by_data(entry->chat_adjustment, entry);
    g_clear_object(&entry->chat_adjustment);
  }
  if (entry->chat_keys) {
    g_signal_handlers_disconnect_by_data(entry->chat_keys, entry);
    gtk_widget_remove_controller(entry->widget, entry->chat_keys);
    entry->chat_keys = NULL;
  }
}

#endif
