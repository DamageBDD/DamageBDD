/* Shared by gtknode4 and the separate greetd prompt. Keep key presses inside
 * the GTK process. In particular, PAM never needs a BEAM, clipboard or IME
 * round trip. Resolve the current input on each press. Only GTKGS uses
 * the monitor dock. The private greeter keeps its full-screen layout. */
#ifndef ERM_VIRTUAL_KEYBOARD_H
#define ERM_VIRTUAL_KEYBOARD_H

#include <gtk/gtk.h>
#include <string.h>
#if defined(ERM_VK_GTKGS) && defined(__linux__)
#include "../erm_dm_keyboard.h"
#endif
#if defined(ERM_VK_GTKGS) && defined(GDK_WINDOWING_X11)
#define ERM_VK_DOCK 1
#endif

typedef enum { VK_ALPHA, VK_SYMBOLS, VK_NUMERIC } ErmVkMode;
typedef enum {
  VK_TYPE, VK_SHIFT, VK_ERASE, VK_SPACE, VK_ENTER, VK_HIDE, VK_LEFT, VK_RIGHT,
  VK_ABC, VK_SYM, VK_123, VK_COMPLETE, VK_NEWLINE
} ErmVkAction;

typedef struct {
  GtkWidget *shell, *body, *panel, *grid, *strip, *words[3];
  void (*submit)(gpointer);
  gboolean (*auto_show)(void);
  ErmVkMode mode;
  gboolean private_prompt, shift;
  guint reveal_tick, frames;
  gboolean compact;
#ifdef ERM_VK_GTKGS
  guint hardware_watch;
#endif
#ifdef ERM_VK_DOCK
  GtkWidget *scroll, *dock;
  GdkRectangle placement;
  GtkWidget *editing; /* weak, cleared when the field is destroyed */
  guint track, settle;
  gint64 auto_recheck_at; /* monotonic microseconds, zero while manually controlled */
  int policy, published, edge_top, edge_bottom;
  gboolean detached, wanted;
#endif
} ErmKeyboard;

static gboolean erm_vk_enabled(void) {
  const char *flag = g_getenv("ERM_VIRTUAL_KEYBOARD");
#ifdef ERM_VK_GTKGS
#ifdef ERM_VK_DOCK
  /* A running panel may enable the keyboard after this window was built. */
  if (gtk_is_initialized() && GDK_IS_X11_DISPLAY(gdk_display_get_default())) return TRUE;
#endif
  /* Capability is available on every profile. Decide whether to open
   * at focus time, so a docked device can lose its physical keyboard. */
  return !flag || (strcmp(flag, "0") && g_ascii_strcasecmp(flag, "false"));
#else
  if (flag && *flag)
    return !strcmp(flag, "1") || !g_ascii_strcasecmp(flag, "true");
  return !g_strcmp0(g_getenv("ERM_LAYOUT_PROFILE"), "pinephone") ||
         !g_strcmp0(g_getenv("PLATFORM"), "pinephone");
#endif
}

/* GtkEntry and GtkPasswordEntry delegate focus to an internal GtkText. */
static GtkWidget *erm_vk_field(GtkWidget *shell) {
  GtkRoot *root = gtk_widget_get_root(shell);
  if (!root) return NULL;
  for (GtkWidget *w = gtk_root_get_focus(root); w; w = gtk_widget_get_parent(w)) {
    if (!gtk_widget_is_sensitive(w) || !gtk_widget_get_mapped(w)) return NULL;
    if (GTK_IS_ENTRY(w) || GTK_IS_PASSWORD_ENTRY(w))
      return gtk_editable_get_editable(GTK_EDITABLE(w)) ? w : NULL;
    if (GTK_IS_TEXT_VIEW(w))
      return gtk_text_view_get_editable(GTK_TEXT_VIEW(w)) ? w : NULL;
  }
  return NULL;
}

static ErmKeyboard *erm_vk_for(GtkWidget *w) {
  GtkRoot *root = gtk_widget_get_root(w);
  if (!GTK_IS_WINDOW(root)) return NULL;
  GtkWidget *child = gtk_window_get_child(GTK_WINDOW(root));
  return child ? g_object_get_data(G_OBJECT(child), "erm-keyboard") : NULL;
}

static GtkInputPurpose erm_vk_purpose(GtkWidget *w) {
  if (GTK_IS_PASSWORD_ENTRY(w)) return GTK_INPUT_PURPOSE_PASSWORD;
  if (GTK_IS_ENTRY(w)) return gtk_entry_get_input_purpose(GTK_ENTRY(w));
  return gtk_text_view_get_input_purpose(GTK_TEXT_VIEW(w));
}

static gboolean erm_vk_predict(ErmKeyboard *kb, GtkWidget *w) {
  if (kb->private_prompt || kb->compact || !w || kb->mode != VK_ALPHA ||
      GTK_IS_PASSWORD_ENTRY(w) ||
      (GTK_IS_ENTRY(w) && !gtk_entry_get_visibility(GTK_ENTRY(w)))) return FALSE;
  GtkInputPurpose p = erm_vk_purpose(w);
  GtkInputHints hints = GTK_IS_ENTRY(w) ? gtk_entry_get_input_hints(GTK_ENTRY(w)) :
                                          gtk_text_view_get_input_hints(GTK_TEXT_VIEW(w));
  return (p == GTK_INPUT_PURPOSE_FREE_FORM || p == GTK_INPUT_PURPOSE_ALPHA ||
          p == GTK_INPUT_PURPOSE_NAME) &&
         !(hints & (GTK_INPUT_HINT_PRIVATE | GTK_INPUT_HINT_NO_SPELLCHECK));
}

/* Read only a bounded prefix at the caret, never the full document. Do not
 * complete selections, overlong tokens, or the middle of an existing word. */
static size_t erm_vk_prefix(ErmKeyboard *kb, GtkWidget *w, char prefix[32]) {
  if (!erm_vk_predict(kb, w)) return 0;
  char *near;
  if (GTK_IS_TEXT_VIEW(w)) {
    GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(w));
    GtkTextIter start, end;
    if (gtk_text_buffer_get_has_selection(b)) return 0;
    gtk_text_buffer_get_iter_at_mark(b, &end, gtk_text_buffer_get_insert(b));
    if (g_unichar_isalnum(gtk_text_iter_get_char(&end))) return 0;
    start = end;
    gtk_text_iter_backward_chars(&start, 32);
    near = gtk_text_buffer_get_text(b, &start, &end, FALSE);
  } else {
    GtkEditable *e = GTK_EDITABLE(w);
    int pos = gtk_editable_get_position(e);
    if (gtk_editable_get_selection_bounds(e, NULL, NULL)) return 0;
    char *after = gtk_editable_get_chars(e, pos, pos + 1);
    gboolean inside = after && g_unichar_isalnum(g_utf8_get_char(after));
    g_free(after);
    if (inside) return 0;
    near = gtk_editable_get_chars(e, MAX(0, pos - 32), pos);
  }
  const char *end = near + strlen(near), *start = end;
  while (start > near && g_ascii_isalpha(start[-1])) --start;
  size_t n = (size_t)(end - start);
  if (n >= 32 || (start > near && g_unichar_isalnum(g_utf8_get_char(g_utf8_prev_char(start)))))
    n = 0;
  memcpy(prefix, start, n);
  prefix[n] = 0;
  g_free(near);
  return n;
}

/* Local, immutable completions. No history or learning from other fields. */
static const char *const erm_vk_dictionary[] = {
  "about","account","address","after","again","also","always","and","another","any",
  "application","are","back","balance","before","build","button","call","cancel",
  "change","chat","check","choose","close","command","complete","configuration",
  "connect","connection","continue","copy","could","create","current","damage",
  "damagebdd","dashboard","default","delete","desktop","device","directory","display",
  "document","download","ecai","edit","email","enable","enter","erlang","erm","error",
  "example","feature","file","find","first","folder","follow","for","from","good",
  "graphical","have","hello","help","here","home","how","image","information","input",
  "install","invoice","keyboard","language","last","latest","lightning","linux","list",
  "local","login","make","manager","message","mobile","more","name","network","new",
  "next","node","number","open","other","package","payment","phone","pinephone",
  "please","profile","project","read","ready","reboot","release","remove","report",
  "restart","return","run","save","screen","search","select","send","server","service",
  "session","settings","should","show","sign","start","status","system","test",
  "thank","thanks","that","the","their","then","there","this","time","today",
  "tomorrow","touch","unlock","update","user","verify","version","view","virtual",
  "wallet","want","welcome","what","when","where","which","will","window","with",
  "work","world","would","your",NULL
};

/* GtkViewport scrolls on focus, but the new keyboard allocation can shrink
 * the viewport a frame later. Recheck that allocation, from the innermost
 * scroller outwards. Follow the caret rather than a tall editor's edges. */
static gboolean erm_vk_reveal(GtkWidget *source, GdkFrameClock *clock, gpointer data) {
  ErmKeyboard *kb = data;
  (void)source; (void)clock;
  GtkWidget *field = erm_vk_field(kb->shell);
  if (field && gtk_widget_get_visible(kb->panel)) {
    float y = 0, height = gtk_widget_get_height(field);
    if (GTK_IS_TEXT_VIEW(field)) {
      GtkTextView *view = GTK_TEXT_VIEW(field);
      GdkRectangle caret;
      int offset;
      gtk_text_view_get_cursor_locations(view, NULL, &caret, NULL);
      gtk_text_view_buffer_to_window_coords(view, GTK_TEXT_WINDOW_WIDGET,
                                           caret.x, caret.y, NULL, &offset);
      y = offset;
      height = caret.height;
    }
    for (GtkWidget *p = gtk_widget_get_parent(field); p && p != kb->shell;
         p = gtk_widget_get_parent(p)) {
      graphene_rect_t bounds;
      if (!GTK_IS_SCROLLED_WINDOW(p) || !gtk_widget_compute_bounds(field, p, &bounds))
        continue;
      GtkAdjustment *adj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(p));
      if (!GTK_IS_TEXT_VIEW(field)) height = bounds.size.height;
      /* Cancel GTK's pending scroll to the pre-dock position. Otherwise
       * it can undo the reveal after the last frame of the focus animation. */
      double page = gtk_adjustment_get_page_size(adj);
      double current = gtk_adjustment_get_value(adj);
      double top = bounds.origin.y + y;
      if (page > 0 && top + height + 4 > page)
        gtk_adjustment_set_value(adj, current + top + height + 4 - page);
      else if (page > 0 && top < 4)
        gtk_adjustment_set_value(adj, current + top - 4);
    }
    if (--kb->frames > 0) return G_SOURCE_CONTINUE;
  }
  kb->reveal_tick = 0;
  return G_SOURCE_REMOVE;
}

static void erm_vk_queue_reveal(ErmKeyboard *kb) {
  /* The detached keyboard has its own frame clock. Wait for the
   * content window to reallocate before clamping its scroll position. */
  kb->frames = 4;
  if (!kb->reveal_tick)
    kb->reveal_tick = gtk_widget_add_tick_callback(kb->shell, erm_vk_reveal, kb, NULL);
}

static void erm_vk_suggest(ErmKeyboard *kb, GtkWidget *w) {
  if (w) erm_vk_queue_reveal(kb);
  char prefix[32];
  size_t n = erm_vk_prefix(kb, w, prefix);
  guint count = 0;
  if (n) {
    for (int i = 0; erm_vk_dictionary[i] && count < G_N_ELEMENTS(kb->words); ++i) {
      const char *word = erm_vk_dictionary[i];
      if (g_ascii_strncasecmp(prefix, word, n) || !word[n]) continue;
      GtkWidget *button = kb->words[count++];
      char *label = g_strconcat(prefix, word + n, NULL);
      gtk_button_set_label(GTK_BUTTON(button), label);
      g_free(label);
      gtk_widget_set_sensitive(button, TRUE);
    }
  }
  for (guint i = count; i < G_N_ELEMENTS(kb->words); ++i) {
    gtk_button_set_label(GTK_BUTTON(kb->words[i]), "");
    gtk_widget_set_sensitive(kb->words[i], FALSE);
  }
  /* Keep the rows stationary as matches appear and disappear. */
  gtk_widget_set_visible(kb->strip, erm_vk_predict(kb, w));
}

static void erm_vk_insert(GtkWidget *w, const char *text) {
  if (GTK_IS_TEXT_VIEW(w)) {
    GtkTextBuffer *b = gtk_text_view_get_buffer(GTK_TEXT_VIEW(w));
    gtk_text_buffer_begin_user_action(b);
    gtk_text_buffer_delete_selection(b, TRUE, TRUE);
    gtk_text_buffer_insert_interactive_at_cursor(b, text, -1, TRUE);
    gtk_text_buffer_end_user_action(b);
    gtk_text_view_scroll_mark_onscreen(GTK_TEXT_VIEW(w), gtk_text_buffer_get_insert(b));
  } else {
    GtkEditable *e = GTK_EDITABLE(w);
    gtk_editable_delete_selection(e);
    int pos = gtk_editable_get_position(e);
    gtk_editable_insert_text(e, text, -1, &pos);
    gtk_editable_set_position(e, pos);
  }
}

static void erm_vk_layout(ErmKeyboard *, GtkWidget *, ErmVkMode);

static void erm_vk_show(ErmKeyboard *, GtkWidget *);
#ifdef ERM_VK_DOCK
#include "erm_keyboard_dock.h"
#include "erm_keyboard_control.h"
#endif

static void erm_vk_press(GtkButton *key, gpointer data) {
  ErmKeyboard *kb = g_object_get_data(G_OBJECT(data), "erm-keyboard");
  GtkWidget *w = erm_vk_field(kb->shell);
  if (!w || !gtk_widget_get_visible(kb->panel)) return;
#ifdef ERM_VK_DOCK
  if (!erm_vk_active(kb)) return;
#elif defined(ERM_VK_GTKGS)
  if (!gtk_window_is_active(GTK_WINDOW(gtk_widget_get_root(kb->shell)))) return;
#endif
  ErmVkAction action = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(key), "action"));
  GtkWidget *delegate = GTK_IS_TEXT_VIEW(w) ? w :
      GTK_WIDGET(gtk_editable_get_delegate(GTK_EDITABLE(w)));
  switch (action) {
    case VK_ABC: erm_vk_layout(kb, w, VK_ALPHA); return;
    case VK_SYM: erm_vk_layout(kb, w, VK_SYMBOLS); return;
    case VK_123: erm_vk_layout(kb, w, VK_NUMERIC); return;
    case VK_HIDE:
#ifdef ERM_VK_DOCK
      if (kb->detached) { erm_vk_control(kb, KB_HIDE); return; }
#endif
      erm_vk_show(kb, NULL);
      return;
    case VK_SHIFT:
      kb->shift = !kb->shift;
      erm_vk_layout(kb, w, VK_ALPHA);
      return;
    case VK_ERASE:
      if (delegate) g_signal_emit_by_name(delegate, "backspace");
      break;
    case VK_LEFT: case VK_RIGHT:
      if (delegate) g_signal_emit_by_name(delegate, "move-cursor",
           GTK_MOVEMENT_LOGICAL_POSITIONS, action == VK_LEFT ? -1 : 1, FALSE);
      break;
    case VK_ENTER:
      if (!GTK_IS_TEXT_VIEW(w)) {
        g_signal_emit_by_name(w, "activate");
        return;
      }
      if (kb->submit && g_object_get_data(G_OBJECT(w), "erm-submit")) {
        kb->submit(g_object_get_data(G_OBJECT(w), "erm-submit"));
        return;
      }
      G_GNUC_FALLTHROUGH;
    case VK_NEWLINE: erm_vk_insert(w, "\n"); break;
    case VK_SPACE: erm_vk_insert(w, " "); break;
    case VK_COMPLETE: {
      char prefix[32];
      size_t n = erm_vk_prefix(kb, w, prefix);
      const char *label = gtk_button_get_label(key);
      if (n && label && !strncmp(label, prefix, n) && label[n]) {
        /* A change notification may refresh the button during insertion. */
        char *suffix = g_strdup(label + n);
        erm_vk_insert(w, suffix);
        g_free(suffix);
      }
      break;
    }
    case VK_TYPE:
      erm_vk_insert(w, gtk_button_get_label(key));
      if (kb->shift) {
        kb->shift = FALSE;
        erm_vk_layout(kb, w, VK_ALPHA);
      }
      break;
  }
}

static GtkWidget *erm_vk_button(ErmKeyboard *kb, const char *label,
                                ErmVkAction action, const char *description) {
  GtkWidget *b = gtk_button_new_with_label(label);
  gtk_widget_set_focusable(b, FALSE);
  gtk_widget_set_focus_on_click(b, FALSE);
  gtk_widget_set_hexpand(b, TRUE);
  if (description)
    gtk_accessible_update_property(GTK_ACCESSIBLE(b),
        GTK_ACCESSIBLE_PROPERTY_LABEL, description, -1);
  if (action == VK_ENTER || (action == VK_SHIFT && kb->shift))
    gtk_widget_add_css_class(b, "primary");
  else if (action != VK_TYPE && action != VK_SPACE)
    gtk_widget_add_css_class(b, "control");
  g_object_set_data(G_OBJECT(b), "action", GINT_TO_POINTER(action));
  g_signal_connect_object(b, "clicked", G_CALLBACK(erm_vk_press), kb->shell, 0);
  return b;
}

static void erm_vk_key(ErmKeyboard *kb, int row, int x, int width,
                       const char *label, ErmVkAction action, const char *name) {
  GtkWidget *b = erm_vk_button(kb, label, action, name);
  gtk_grid_attach(GTK_GRID(kb->grid), b, x, row, width, 1);
}

static void erm_vk_row(ErmKeyboard *kb, int y, int x, int width, const char *keys) {
  for (; *keys; keys++, x += width) {
    char label[2] = {kb->shift ? g_ascii_toupper(*keys) : *keys, 0};
    erm_vk_key(kb, y, x, width, label, VK_TYPE, NULL);
  }
}

static void erm_vk_layout(ErmKeyboard *kb, GtkWidget *w, ErmVkMode mode) {
  if (kb->grid) gtk_box_remove(GTK_BOX(kb->panel), kb->grid);
  kb->grid = gtk_grid_new();
  /* Fill the allocated dock on every layer, including Shift and symbols. */
  gboolean fill = kb->private_prompt;
#ifdef ERM_VK_DOCK
  fill = fill || kb->detached;
#endif
  gtk_widget_set_vexpand(kb->grid, fill);
  kb->mode = mode;
  if (mode != VK_ALPHA) kb->shift = FALSE;
  gtk_grid_set_column_homogeneous(GTK_GRID(kb->grid), TRUE);
  gtk_grid_set_row_homogeneous(GTK_GRID(kb->grid), TRUE);
  gtk_box_append(GTK_BOX(kb->panel), kb->grid);
  gboolean submit = g_object_get_data(G_OBJECT(w), "erm-submit") != NULL;
  if (mode == VK_ALPHA) {
    erm_vk_row(kb, 0, 0, 2, "1234567890");
    erm_vk_row(kb, 1, 0, 2, "qwertyuiop");
    erm_vk_row(kb, 2, 1, 2, "asdfghjkl");
    erm_vk_key(kb, 3, 0, 3, "⇧", VK_SHIFT, "Shift");
    erm_vk_row(kb, 3, 3, 2, "zxcvbnm");
    erm_vk_key(kb, 3, 17, 3, "⌫", VK_ERASE, "Backspace");
  } else if (mode == VK_SYMBOLS) {
    erm_vk_row(kb, 0, 0, 2, "!@#$%^&*()");
    erm_vk_row(kb, 1, 0, 2, "-_=+[]{}\\|");
    erm_vk_row(kb, 2, 0, 2, ";:'\",.<>/?");
    erm_vk_row(kb, 3, 0, 4, "~`");
    erm_vk_key(kb, 3, 8, 4, "←", VK_LEFT, "Move left");
    erm_vk_key(kb, 3, 12, 4, "→", VK_RIGHT, "Move right");
    erm_vk_key(kb, 3, 16, 4, "⌫", VK_ERASE, "Backspace");
  } else {
    erm_vk_row(kb, 0, 0, 5, "123");
    erm_vk_row(kb, 1, 0, 5, "456-");
    erm_vk_row(kb, 2, 0, 5, "789+");
    erm_vk_row(kb, 3, 0, 5, ",0.");
    erm_vk_key(kb, 0, 15, 5, "⌫", VK_ERASE, "Backspace");
    erm_vk_key(kb, 3, 15, 5, "←", VK_LEFT, "Move left");
  }
  erm_vk_key(kb, 4, 0, 4, mode == VK_ALPHA ? "123" : "ABC",
             mode == VK_ALPHA ? VK_123 : VK_ABC, NULL);
  erm_vk_key(kb, 4, 4, 3, mode == VK_SYMBOLS ? "123" : "#+=",
             mode == VK_SYMBOLS ? VK_123 : VK_SYM, NULL);
  erm_vk_key(kb, 4, 7, submit ? 4 : 6, "Space", VK_SPACE, NULL);
  if (submit) erm_vk_key(kb, 4, 11, 2, "↵", VK_NEWLINE, "New line");
  erm_vk_key(kb, 4, 13, 4, submit ? "Send" : "↵", VK_ENTER, submit ? "Send" : "Enter");
  erm_vk_key(kb, 4, 17, 3, "⌄", VK_HIDE, "Hide keyboard");
  erm_vk_suggest(kb, w);
}

static void erm_vk_show(ErmKeyboard *kb, GtkWidget *w) {
  if (!w) {
#ifdef ERM_VK_DOCK
    if (kb->detached) erm_vk_hide_dock(kb);
#endif
    gtk_widget_set_visible(kb->panel, FALSE);
    erm_vk_suggest(kb, NULL);
    return;
  }
  GtkInputPurpose p = erm_vk_purpose(w);
  gboolean digits = p == GTK_INPUT_PURPOSE_DIGITS || p == GTK_INPUT_PURPOSE_NUMBER ||
                    p == GTK_INPUT_PURPOSE_PIN || p == GTK_INPUT_PURPOSE_PHONE;
  kb->shift = FALSE;
  erm_vk_layout(kb, w, digits ? VK_NUMERIC :
      g_object_get_data(G_OBJECT(w), "erm-symbols") ? VK_SYMBOLS : VK_ALPHA);
  gtk_widget_set_visible(kb->panel, TRUE);
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    if (!erm_vk_place(kb)) {
      erm_vk_show(kb, NULL);
      return;
    }
  }
#endif
}

#ifdef ERM_VK_GTKGS
static void erm_vk_follow_focus(ErmKeyboard *kb);

#ifdef __linux__
static gboolean erm_vk_check_hardware(gpointer data) {
  ErmKeyboard *kb = data;
  kb->hardware_watch = 0;
#ifdef ERM_VK_DOCK
  if (kb->detached) erm_vk_control(kb, KB_REFRESH);
  else
#endif
    erm_vk_follow_focus(kb);
  return G_SOURCE_REMOVE;
}
#endif

static gboolean erm_vk_app_allowed(ErmKeyboard *kb, GtkWidget *field) {
  g_clear_handle_id(&kb->hardware_watch, g_source_remove);
  GtkRoot *root = gtk_widget_get_root(kb->shell);
  if (!field || !GTK_IS_WINDOW(root)) return FALSE;
#ifdef ERM_VK_DOCK
  if (!erm_vk_active(kb)) return FALSE;
#else
  if (!gtk_window_is_active(GTK_WINDOW(root))) return FALSE;
#endif
  const char *flag = g_getenv("ERM_VIRTUAL_KEYBOARD");
  if (flag && (!strcmp(flag, "0") || !g_ascii_strcasecmp(flag, "false"))) return FALSE;
  /* A touch tap is an explicit request, even on a convertible whose
   * folded keyboard is still reported as attached by Linux. */
  if (g_object_steal_data(G_OBJECT(field), "erm-keyboard-touch") ||
      gtk_widget_get_visible(kb->panel)) return TRUE;
#ifdef __linux__
  if (erm_dm_keyboard_policy(flag, "/sys/class/input") == DM_KB_ATTACHED) {
    kb->hardware_watch = g_timeout_add_seconds(2, erm_vk_check_hardware, kb);
    return FALSE;
  }
#endif
  return TRUE;
}

static void erm_vk_unmap(GtkWidget *shell, gpointer unused) {
  (void)unused;
  ErmKeyboard *kb = g_object_get_data(G_OBJECT(shell), "erm-keyboard");
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    g_clear_handle_id(&kb->settle, g_source_remove);
    erm_vk_end_session(kb);
    return;
  }
#endif
  g_clear_handle_id(&kb->hardware_watch, g_source_remove);
  erm_vk_show(kb, NULL);
}
#endif

/* A private prompt may defer opening until requested. Always dismiss on
 * focus loss, and leave explicit requests independent of this policy. */
static void erm_vk_follow_focus(ErmKeyboard *kb) {
#ifdef ERM_VK_DOCK
  if (kb->detached) { erm_vk_control(kb, KB_REFRESH); return; }
#endif
  GtkWidget *field = erm_vk_field(kb->shell);
#ifdef ERM_VK_GTKGS
  if (!erm_vk_app_allowed(kb, field)) field = NULL;
#endif
  if (field && kb->auto_show &&
      (gtk_widget_get_visible(kb->panel) || !kb->auto_show())) return;
  erm_vk_show(kb, field);
}

static void erm_vk_focus(GObject *window, GParamSpec *spec, gpointer shell) {
  (void)window; (void)spec;
  ErmKeyboard *kb = g_object_get_data(G_OBJECT(shell), "erm-keyboard");
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    erm_vk_control(kb, KB_FOCUS);
    erm_vk_defer(shell, NULL);
    return;
  }
#endif
  erm_vk_follow_focus(kb);
}

static void erm_vk_reset(GtkWidget *w) {
  ErmKeyboard *kb = erm_vk_for(w);
  if (!kb) return;
  GtkWidget *focus = gtk_root_get_focus(gtk_widget_get_root(w));
  if (focus && (focus == w || gtk_widget_is_ancestor(focus, w)))
    erm_vk_follow_focus(kb);
}

static void erm_vk_notify(GObject *widget, GParamSpec *spec, gpointer data) {
  (void)spec; (void)data;
  erm_vk_reset(GTK_WIDGET(widget));
}

static void erm_vk_changed(GObject *object, GParamSpec *spec, gpointer widget) {
  (void)object; (void)spec;
  ErmKeyboard *kb = erm_vk_for(widget);
  if (kb && gtk_widget_get_visible(kb->panel) && erm_vk_field(kb->shell) == widget)
    erm_vk_suggest(kb, widget);
}

static void erm_vk_tapped(GtkGestureClick *click, int n, double x, double y,
                          gpointer widget) {
  (void)click; (void)n; (void)x; (void)y;
  ErmKeyboard *kb = erm_vk_for(widget);
  if (!kb || gtk_widget_get_visible(kb->panel)) return;
#ifdef ERM_VK_GTKGS
  GdkDevice *dev = click ? gtk_event_controller_get_current_event_device(GTK_EVENT_CONTROLLER(click)) : NULL;
  if ((click && gtk_gesture_single_get_current_sequence(GTK_GESTURE_SINGLE(click))) ||
      (dev && (gdk_device_get_source(dev) == GDK_SOURCE_TOUCHSCREEN ||
               gdk_device_get_source(dev) == GDK_SOURCE_PEN)))
    g_object_set_data(G_OBJECT(widget), "erm-keyboard-touch", GINT_TO_POINTER(1));
#endif
#ifdef ERM_VK_DOCK
  if (kb->detached) {
    if (erm_vk_field(kb->shell) == widget) erm_vk_control(kb, KB_TAP);
    erm_vk_defer(widget, NULL);
    return;
  }
#endif
  erm_vk_reset(widget);
}

/* Install this only on real inputs. Descendants created dynamically by GTKGS
 * use the same path as fields in the initial tree. */
static void erm_vk_watch(GtkWidget *w) {
  if (!erm_vk_enabled()) {
    ErmKeyboard *kb = erm_vk_for(w);
    if (!kb || !kb->private_prompt) return;
  }
#ifdef ERM_VK_DOCK
  GtkEventController *focus = gtk_event_controller_focus_new();
  g_signal_connect(focus, "enter", G_CALLBACK(erm_vk_focus_change), w);
  g_signal_connect(focus, "leave", G_CALLBACK(erm_vk_focus_change), w);
  gtk_widget_add_controller(w, focus);
  g_signal_connect(w, "map", G_CALLBACK(erm_vk_defer), NULL);
#endif
  GtkGesture *tap = gtk_gesture_click_new();
  gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(tap), GTK_PHASE_CAPTURE);
  g_signal_connect(tap, "pressed", G_CALLBACK(erm_vk_tapped), w);
  gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(tap));
  g_signal_connect(w, "map", G_CALLBACK(erm_vk_reset), NULL);
  g_signal_connect(w, "unmap", G_CALLBACK(erm_vk_reset), NULL);
  g_signal_connect(w, "notify::editable", G_CALLBACK(erm_vk_notify), NULL);
  g_signal_connect(w, "notify::sensitive", G_CALLBACK(erm_vk_notify), NULL);
  if (GTK_IS_TEXT_VIEW(w)) {
    GtkTextView *view = GTK_TEXT_VIEW(w);
    gtk_text_view_set_input_hints(view, gtk_text_view_get_input_hints(view) |
                                  GTK_INPUT_HINT_INHIBIT_OSK);
    GtkTextBuffer *b = gtk_text_view_get_buffer(view);
    g_signal_connect_object(b, "notify::cursor-position", G_CALLBACK(erm_vk_changed), w, 0);
    g_signal_connect_object(b, "notify::has-selection", G_CALLBACK(erm_vk_changed), w, 0);
  } else {
    GtkEditable *e = gtk_editable_get_delegate(GTK_EDITABLE(w));
    if (GTK_IS_TEXT(e))
      gtk_text_set_input_hints(GTK_TEXT(e), gtk_text_get_input_hints(GTK_TEXT(e)) |
                               GTK_INPUT_HINT_INHIBIT_OSK);
    g_signal_connect(w, "notify::cursor-position", G_CALLBACK(erm_vk_changed), w);
    g_signal_connect(w, "notify::selection-bound", G_CALLBACK(erm_vk_changed), w);
    g_signal_connect(w, "notify::text", G_CALLBACK(erm_vk_changed), w);
    if (GTK_IS_ENTRY(w))
      g_signal_connect(w, "notify::visibility", G_CALLBACK(erm_vk_notify), NULL);
  }
  if (!GTK_IS_PASSWORD_ENTRY(w))
    g_signal_connect(w, "notify::input-purpose", G_CALLBACK(erm_vk_notify), NULL);
  erm_vk_reset(w);
}

static void erm_vk_style(GtkWidget *shell) {
  GdkDisplay *display = gtk_widget_get_display(shell);
  if (g_object_get_data(G_OBJECT(display), "erm-keyboard-css")) return;
  static const char css[] =
    ".erm-keyboard { background: #d9e5df; padding: 3px 2px 5px; }"
    ".erm-keyboard button { color: #133932; background: #ffffff; min-width: 0;"
    " min-height: 44px; margin: 2px 1px; border: none; border-radius: 7px;"
    " box-shadow: 0 1px #92afa6; text-shadow: none; padding: 0; font-size: 17px; }"
    ".erm-keyboard button label { padding: 0; margin: 0; color: inherit; }"
    ".erm-keyboard button.control { background: #bed4ca; font-size: 15px; }"
    ".erm-keyboard button.primary { background: #126951; color: white; font-size: 15px; }"
    ".erm-keyboard .predictions button { background: transparent; font-size: 14px;"
    " min-height: 38px; box-shadow: none; }"
    ".erm-keyboard button:active, .erm-keyboard .predictions button:active"
    " { background: #075043; color: white; }"
    ".erm-keyboard.compact button, .erm-keyboard.compact .predictions button"
    " { min-height: 30px; margin: 1px; }"
    "window.erm-keyboard-surface { background: #d9e5df; }"
    ".erm-keyboard-surface .erm-keyboard button { min-height: 0; margin: 2px; }"
    ".erm-keyboard-surface .erm-keyboard.compact { padding: 2px; }"
    ".erm-keyboard-surface .erm-keyboard.compact button { margin: 1px; font-size: 15px; }"
    ".erm-keyboard-surface .erm-keyboard.roomy button { margin: 3px; font-size: 23px; }"
    ".erm-keyboard-surface .erm-keyboard .predictions button { min-height: 32px; font-size: 15px; }";
  GtkCssProvider *provider = gtk_css_provider_new();
#if GTK_CHECK_VERSION(4, 12, 0)
  gtk_css_provider_load_from_string(provider, css);
#else
  gtk_css_provider_load_from_data(provider, css, -1);
#endif
  gtk_style_context_add_provider_for_display(display, GTK_STYLE_PROVIDER(provider),
                                            GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
  g_object_set_data(G_OBJECT(display), "erm-keyboard-css", GINT_TO_POINTER(1));
  g_object_unref(provider);
}

static void erm_vk_size(GdkSurface *surface, int width, int height, gpointer panel) {
  (void)surface;
  if (height < 480) gtk_widget_add_css_class(panel, "compact");
  else gtk_widget_remove_css_class(panel, "compact");
  ErmKeyboard *kb = erm_vk_for(panel);
  if (kb && kb->private_prompt) {
    if (width >= 700 && height >= 560) {
      gtk_widget_add_css_class(kb->shell, "roomy");
      gtk_widget_add_css_class(panel, "roomy");
    } else {
      gtk_widget_remove_css_class(kb->shell, "roomy");
      gtk_widget_remove_css_class(panel, "roomy");
    }
  }
  if (kb && gtk_widget_get_visible(panel)) erm_vk_queue_reveal(kb);
}

static void erm_vk_realized(GtkWidget *shell, gpointer panel) {
  GdkSurface *s = gtk_native_get_surface(gtk_widget_get_native(shell));
  erm_vk_size(s, gdk_surface_get_width(s), gdk_surface_get_height(s), panel);
  g_signal_connect_object(s, "layout", G_CALLBACK(erm_vk_size), panel, 0);
}

static void erm_vk_free(gpointer data) {
  ErmKeyboard *kb = data;
#ifdef ERM_VK_GTKGS
  g_clear_handle_id(&kb->hardware_watch, g_source_remove);
#endif
#ifdef ERM_VK_DOCK
  g_clear_handle_id(&kb->track, g_source_remove);
  g_clear_handle_id(&kb->settle, g_source_remove);
  erm_vk_editing(kb, NULL);
  if (kb->detached) {
    if (kb->dock) gtk_window_destroy(GTK_WINDOW(kb->dock));
    g_object_unref(kb->panel);
  }
#endif
  g_free(kb);
}

/* Reserve space below the content, instead of obscuring the field being
 * edited. The outer viewport also covers forms without a scroller of their
 * own, including long or translated authentication prompts. */
static GtkWidget *erm_vk_wrap(GtkWindow *window, GtkWidget *body, gboolean private_prompt,
                              void (*submit)(gpointer)) {
  /* The login helper always offers a manual keyboard, even on desktops. */
  if (!private_prompt && !erm_vk_enabled()) return body;
  ErmKeyboard *kb = g_new0(ErmKeyboard, 1);
  kb->body = body;
  kb->submit = submit;
  kb->private_prompt = private_prompt;
  /* The authentication helper positions its two regions directly in the
   * output. Keep application windows on their usual natural-size layout. */
  kb->shell = private_prompt ? gtk_overlay_new() : gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  g_object_set_data_full(G_OBJECT(kb->shell), "erm-keyboard", kb, erm_vk_free);
  erm_vk_style(kb->shell);
  GtkWidget *scroll = gtk_scrolled_window_new();
  gtk_widget_set_vexpand(scroll, TRUE);
  gtk_scrolled_window_set_propagate_natural_width(GTK_SCROLLED_WINDOW(scroll), TRUE);
  gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll), TRUE);
  gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), body);
  GtkWidget *viewport = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(scroll));
  if (GTK_IS_VIEWPORT(viewport)) gtk_viewport_set_scroll_to_focus(GTK_VIEWPORT(viewport), TRUE);
  if (private_prompt) {
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_overlay_add_overlay(GTK_OVERLAY(kb->shell), scroll);
  } else gtk_box_append(GTK_BOX(kb->shell), scroll);
  kb->panel = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
  gtk_widget_add_css_class(kb->panel, "erm-keyboard");
  gtk_widget_set_visible(kb->panel, FALSE);
#ifdef ERM_VK_DOCK
  kb->scroll = scroll;
  kb->detached = !private_prompt && GDK_IS_X11_DISPLAY(gtk_widget_get_display(GTK_WIDGET(window)));
  if (kb->detached) {
    /* The inactive wrapper must not impose a scrollbar's minimum size
     * on small desktop windows like the 38 px panel. */
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_EXTERNAL,
                                   GTK_POLICY_EXTERNAL);
    /* Keep the panel out of the application tree. Create its X window
     * only when an editable field in this top level actually needs it. */
    g_object_ref_sink(kb->panel);
  } else
#endif
  if (private_prompt) gtk_overlay_add_overlay(GTK_OVERLAY(kb->shell), kb->panel);
  else gtk_box_append(GTK_BOX(kb->shell), kb->panel);
  kb->strip = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
  if (private_prompt) gtk_widget_set_visible(kb->strip, FALSE);
  gtk_box_set_homogeneous(GTK_BOX(kb->strip), TRUE);
  gtk_widget_add_css_class(kb->strip, "predictions");
  gtk_box_append(GTK_BOX(kb->panel), kb->strip);
  for (guint i = 0; i < G_N_ELEMENTS(kb->words); ++i) {
    kb->words[i] = erm_vk_button(kb, "", VK_COMPLETE, NULL);
    GtkWidget *label = gtk_button_get_child(GTK_BUTTON(kb->words[i]));
    gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
    gtk_box_append(GTK_BOX(kb->strip), kb->words[i]);
  }
#ifdef ERM_VK_GTKGS
  g_signal_connect(kb->shell, "unmap", G_CALLBACK(erm_vk_unmap), NULL);
  g_signal_connect_object(window, "notify::is-active", G_CALLBACK(erm_vk_focus), kb->shell, 0);
#endif
#ifdef ERM_VK_DOCK
  if (kb->detached) g_signal_connect(kb->shell, "map", G_CALLBACK(erm_vk_defer), NULL);
  else
#endif
    g_signal_connect(kb->shell, "realize", G_CALLBACK(erm_vk_realized), kb->panel);
  g_signal_connect_object(window, "notify::focus-widget", G_CALLBACK(erm_vk_focus), kb->shell, 0);
  return kb->shell;
}
#endif
