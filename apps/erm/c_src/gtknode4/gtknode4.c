#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include "gtknode4.h"
#include "gtknode4_identity.h"
#include "gtknode4_motion.h"
#include "gtknode4_orbit.h"
#include "gtknode4_clamp.h"

#include <errno.h>
#include <math.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef HAVE_LIBSHUMATE
#include <shumate/shumate.h>
#endif

#ifdef GDK_WINDOWING_X11
#include <gdk/x11/gdkx.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#endif

#define ERM_VK_GTKGS 1
#include "erm_virtual_keyboard.h"

#define GN4_PROTOCOL_VERSION 1
#define GN4_GTK_DISPATCH_LIMIT 32
#define GN4_GTK_DISPATCH_US 2000
#define GN4_RECEIVE_TIMEOUT_MS 1000

/* A frame clock, map or idle source can remain ready indefinitely. Never
 * drain GTK to quiescence: distribution ticks and commands need a turn too.
 * sync uses the same bounded dispatch and is not an animation-complete wait. */
static void gn4_dispatch_gtk(Gn4State *st) {
  GMainContext *context = g_main_context_default();
  gint64 deadline = g_get_monotonic_time() + GN4_GTK_DISPATCH_US;
  for (unsigned i = 0; i < GN4_GTK_DISPATCH_LIMIT && st->running; i++) {
    if (!g_main_context_iteration(context, FALSE))
      break;
    if (g_get_monotonic_time() >= deadline)
      break;
  }
}

typedef struct {
  long id;
  long parent_id;
  char *type;
  GtkWidget *widget;
  GtkWidget *signal_widget;
  GObject *aux_signal_object;
  Gn4State *state;
  gboolean suppress_events;
  gboolean destroying;
  gboolean change_events;
  GtkEventController *pointer_drag;
  GtkEventController *pointer_click;
  GtkEventController *pointer_scroll;
  guint pointer_button;
  gboolean pointer_events;
  guint viewport_timer;
  gboolean viewport_events;
  gboolean viewport_reported;
  gboolean viewport_mapped;
  double viewport_fraction;
  GtkMediaStream *video_stream;
  gboolean video_playing;
  gboolean video_muted;
  double video_volume;
  gboolean video_loop;
  gboolean video_sync;
  gboolean video_error_reported;
  gboolean video_prepared_reported;
  long video_source;
  GtkEventController *chat_keys;
  GtkAdjustment *chat_adjustment;
  gboolean submit_on_enter;
  gboolean chat_shortcuts;
  gboolean lens_shortcuts;
  gboolean chat_preedit;
  guint chat_pressed_key;
  gboolean follow_bottom;
  gboolean chat_bottom_pinned;
  gboolean chat_scroll_force;
  gboolean chat_scroll_restore;
  double chat_scroll_value;
  gboolean chat_scroll_applying;
  guint chat_scroll_tick;
  guint chat_scroll_frames;
} Gn4Widget;

typedef struct {
  char *label;
  char *text;
  char *title;
  char *tooltip;
  char *accessible_label;
  char *accessible_description;
  char *icon_name;
  char *icon_position;
  char *placeholder;
  char *input_purpose;
  char *orientation;
  char *css_class;
  char *classes;
  char *remove_class;
  char *wm_class;
  char *wm_instance;
  char *window_role;
  char *transient_for_class;
  char *align;
  char *valign;
  char *selection;
  char *add;
  char *source_id;
  char *hscroll;
  char *vscroll;
  char *markup;
  char *clipboard_text;
  char **items;
  int item_count;
  gboolean has_items;
  gboolean has_selected_index;
  int selected_index;
  gboolean has_enabled;
  gboolean enabled;
  gboolean has_editable;
  gboolean editable;
  gboolean has_change_events;
  gboolean change_events;
  gboolean has_secret;
  gboolean secret;
  gboolean has_selectable;
  gboolean selectable;
  gboolean has_submit_on_enter;
  gboolean submit_on_enter;
  gboolean has_modal;
  gboolean modal;
  gboolean has_lens_shortcuts;
  gboolean lens_shortcuts;
  gboolean has_chat_shortcuts;
  gboolean chat_shortcuts;
  gboolean has_scroll_end;
  gboolean scroll_end;
  gboolean has_follow_bottom;
  gboolean follow_bottom;
  gboolean has_scroll_value;
  double scroll_value;
  gboolean has_shown;
  gboolean shown;
  gboolean has_focus;
  gboolean focus;
  gboolean has_orbit_scene;
  double orbit_scene;
  gboolean has_orbit_pulse;
  double orbit_pulse;
  gboolean has_orbit_bpm;
  double orbit_bpm;
  gboolean has_orbit_field;
  gboolean orbit_field;
  gboolean has_playing;
  gboolean playing;
  gboolean has_muted;
  gboolean muted;
  gboolean has_loop;
  gboolean loop;
  gboolean has_viewport;
  gboolean viewport;
  gboolean has_scroll_y;
  double scroll_y;
  gboolean has_reveal_start, has_reveal_end;
  double reveal_start, reveal_end;
  gboolean has_pointer_events;
  gboolean pointer_events;
  gboolean has_expand;
  gboolean expand;
  gboolean has_hexpand;
  gboolean hexpand;
  gboolean has_vexpand;
  gboolean vexpand;
  gboolean has_homogeneous;
  gboolean homogeneous;
  gboolean has_wrap;
  gboolean wrap;
  gboolean has_draw_value;
  gboolean draw_value;
  gboolean has_show_zoom_buttons;
  gboolean show_zoom_buttons;
  gboolean has_latitude;
  double latitude;
  gboolean has_longitude;
  double longitude;
  gboolean has_zoom_level;
  double zoom_level;
  gboolean has_value;
  double value;
  gboolean has_min;
  double min;
  gboolean has_max;
  double max;
  gboolean has_step;
  double step;
  gboolean has_icon_size;
  double icon_size;
  gboolean has_width;
  int width;
  gboolean has_height;
  int height;
  gboolean has_max_width;
  int max_width;
  gboolean has_min_width;
  int min_width;
  gboolean has_min_height;
  int min_height;
  gboolean has_spacing;
  int spacing;
  gboolean has_margin;
  int margin;
  gboolean has_width_chars;
  int width_chars;
  gboolean has_max_width_chars;
  int max_width_chars;
  gboolean has_min_children;
  int min_children;
  gboolean has_max_children;
  int max_children;
} Gn4Options;

typedef struct {
  char *message;
} Gn4CssParseError;

static char *gn4_strdup(const char *value) {
  return value ? g_strdup(value) : NULL;
}

static void gn4_chat_disconnect(Gn4Widget *entry);

static void gn4_disconnect_widget_signals(Gn4Widget *entry) {
  if (!entry)
    return;

  gn4_chat_disconnect(entry);
  if (entry->widget && GTK_IS_TEXT_VIEW(entry->widget))
    g_object_set_data(G_OBJECT(entry->widget), "erm-submit", NULL);

  if (entry->viewport_timer) {
    g_source_remove(entry->viewport_timer);
    entry->viewport_timer = 0;
  }
  if (entry->video_stream) {
    g_signal_handlers_disconnect_by_data(entry->video_stream, entry);
    gtk_media_stream_pause(entry->video_stream);
    g_clear_object(&entry->video_stream);
  }

  GtkEventController *controllers[] = {
      entry->pointer_drag, entry->pointer_click, entry->pointer_scroll};
  for (guint i = 0; i < G_N_ELEMENTS(controllers); i++) {
    if (controllers[i]) {
      g_signal_handlers_disconnect_by_data(controllers[i], entry);
      gtk_widget_remove_controller(entry->widget, controllers[i]);
    }
  }
  entry->pointer_drag = entry->pointer_click = entry->pointer_scroll = NULL;

  /* Signal callbacks use entry as user_data. Disconnect them before entry is
   * released, otherwise a queued GTK signal can dereference freed memory. */
  if (entry->aux_signal_object)
    g_signal_handlers_disconnect_by_data(entry->aux_signal_object, entry);
  entry->aux_signal_object = NULL;
  if (entry->signal_widget)
    g_signal_handlers_disconnect_by_data(entry->signal_widget, entry);
  if (entry->widget && entry->widget != entry->signal_widget)
    g_signal_handlers_disconnect_by_data(entry->widget, entry);
}

static void gn4_widget_free(gpointer data) {
  Gn4Widget *entry = data;
  if (!entry)
    return;

  gn4_disconnect_widget_signals(entry);

  /* Every registry entry owns one strong reference. Parent containers own a
   * separate reference while the widget is attached. */
  g_clear_object(&entry->widget);
  entry->signal_widget = NULL;
  g_clear_pointer(&entry->type, g_free);
  g_free(entry);
}

static void gn4_destroy_widget(Gn4State *st, long id);

static Gn4Widget *gn4_widget_lookup(Gn4State *st, long id) {
  return st && st->widgets
             ? g_hash_table_lookup(st->widgets, GINT_TO_POINTER((gint)id))
             : NULL;
}

static void gn4_options_init(Gn4Options *opts) {
  memset(opts, 0, sizeof(*opts));
  opts->min = 0.0;
  opts->max = 100.0;
  opts->step = 1.0;
}

static void gn4_options_clear(Gn4Options *opts) {
  int i;
  g_free(opts->label);
  g_free(opts->text);
  g_free(opts->title);
  g_free(opts->tooltip);
  g_free(opts->accessible_label);
  g_free(opts->accessible_description);
  g_free(opts->icon_name);
  g_free(opts->icon_position);
  g_free(opts->placeholder);
  g_free(opts->input_purpose);
  g_free(opts->orientation);
  g_free(opts->css_class);
  g_free(opts->classes);
  g_free(opts->remove_class);
  g_free(opts->wm_class);
  g_free(opts->wm_instance);
  g_free(opts->window_role);
  g_free(opts->transient_for_class);
  g_free(opts->align);
  g_free(opts->valign);
  g_free(opts->selection);
  g_free(opts->add);
  g_free(opts->source_id);
  g_free(opts->hscroll);
  g_free(opts->vscroll);
  g_free(opts->markup);
  g_free(opts->clipboard_text);
  for (i = 0; i < opts->item_count; i++)
    g_free(opts->items[i]);
  g_free(opts->items);
}

static char *gn4_decode_string(const char *buf, int *idx) {
  int type = 0;
  int size = 0;
  long length = 0;
  char *value;

  if (ei_get_type(buf, idx, &type, &size) < 0)
    return NULL;

  value = g_malloc0((gsize)size + 1);
  if (!value)
    return NULL;

  if (type == ERL_BINARY_EXT) {
    if (ei_decode_binary(buf, idx, value, &length) < 0) {
      g_free(value);
      return NULL;
    }
    value[length] = '\0';
  } else if (type == ERL_STRING_EXT || type == ERL_LIST_EXT ||
             type == ERL_NIL_EXT) {
    if (ei_decode_string(buf, idx, value) < 0) {
      g_free(value);
      return NULL;
    }
  } else if (type == ERL_ATOM_EXT || type == ERL_SMALL_ATOM_EXT ||
             type == ERL_ATOM_UTF8_EXT || type == ERL_SMALL_ATOM_UTF8_EXT) {
    if (ei_decode_atom(buf, idx, value) < 0) {
      g_free(value);
      return NULL;
    }
  } else {
    g_free(value);
    return NULL;
  }
  return value;
}

static gboolean gn4_decode_bool(const char *buf, int *idx, gboolean *value) {
  char atom[1024];
  if (ei_decode_atom(buf, idx, atom) < 0)
    return FALSE;
  if (strcmp(atom, "true") == 0) {
    *value = TRUE;
    return TRUE;
  }
  if (strcmp(atom, "false") == 0) {
    *value = FALSE;
    return TRUE;
  }
  return FALSE;
}

static gboolean gn4_decode_number(const char *buf, int *idx, double *value) {
  int type = 0;
  int size = 0;
  long integer = 0;
  double real = 0.0;
  if (ei_get_type(buf, idx, &type, &size) < 0)
    return FALSE;
  if (type == ERL_FLOAT_EXT || type == NEW_FLOAT_EXT) {
    if (ei_decode_double(buf, idx, &real) < 0)
      return FALSE;
    *value = real;
    return TRUE;
  }
  if (ei_decode_long(buf, idx, &integer) < 0)
    return FALSE;
  *value = (double)integer;
  return TRUE;
}

static gboolean gn4_decode_items(const char *buf, int *idx,
                                 Gn4Options *opts) {
  int arity = 0;
  int i;
  if (ei_decode_list_header(buf, idx, &arity) < 0)
    return FALSE;
  opts->has_items = TRUE;
  if (arity == 0)
    return TRUE;
  opts->items = g_new0(char *, arity);
  opts->item_count = arity;
  for (i = 0; i < arity; i++) {
    opts->items[i] = gn4_decode_string(buf, idx);
    if (!opts->items[i])
      return FALSE;
  }
  if (ei_decode_list_header(buf, idx, &arity) < 0 || arity != 0)
    return FALSE;
  return TRUE;
}

static gboolean gn4_decode_options(const char *buf, int *idx,
                                   Gn4Options *opts) {
  int arity = 0;
  int i;
  if (ei_decode_map_header(buf, idx, &arity) < 0)
    return FALSE;

  for (i = 0; i < arity; i++) {
    char *key = gn4_decode_string(buf, idx);
    if (!key)
      return FALSE;

#define GN4_STRING_OPTION(Name, Field)                                         \
    if (strcmp(key, Name) == 0) {                                             \
      opts->Field = gn4_decode_string(buf, idx);                              \
      g_free(key);                                                            \
      if (!opts->Field)                                                       \
        return FALSE;                                                         \
      continue;                                                               \
    }

    GN4_STRING_OPTION("label", label)
    GN4_STRING_OPTION("text", text)
    GN4_STRING_OPTION("title", title)
    GN4_STRING_OPTION("tooltip", tooltip)
    GN4_STRING_OPTION("accessible_label", accessible_label)
    GN4_STRING_OPTION("accessible_description", accessible_description)
    GN4_STRING_OPTION("icon_name", icon_name)
    GN4_STRING_OPTION("icon_position", icon_position)
    GN4_STRING_OPTION("placeholder", placeholder)
    GN4_STRING_OPTION("input_purpose", input_purpose)
    GN4_STRING_OPTION("orientation", orientation)
    GN4_STRING_OPTION("class", css_class)
    GN4_STRING_OPTION("classes", classes)
    GN4_STRING_OPTION("remove_class", remove_class)
    GN4_STRING_OPTION("wm_class", wm_class)
    GN4_STRING_OPTION("wm_instance", wm_instance)
    GN4_STRING_OPTION("window_role", window_role)
    GN4_STRING_OPTION("transient_for_class", transient_for_class)
    GN4_STRING_OPTION("align", align)
    GN4_STRING_OPTION("valign", valign)
    GN4_STRING_OPTION("selection", selection)
    GN4_STRING_OPTION("add", add)
    GN4_STRING_OPTION("source_id", source_id)
    GN4_STRING_OPTION("hscroll", hscroll)
    GN4_STRING_OPTION("vscroll", vscroll)
    GN4_STRING_OPTION("markup", markup)
    GN4_STRING_OPTION("clipboard_text", clipboard_text)

#undef GN4_STRING_OPTION

    if (strcmp(key, "items") == 0) {
      gboolean ok = gn4_decode_items(buf, idx, opts);
      g_free(key);
      if (!ok)
        return FALSE;
      continue;
    }

#define GN4_BOOL_OPTION(Name, HasField, Field)                                \
    if (strcmp(key, Name) == 0) {                                             \
      opts->HasField = TRUE;                                                  \
      if (!gn4_decode_bool(buf, idx, &opts->Field)) {                         \
        g_free(key);                                                          \
        return FALSE;                                                         \
      }                                                                       \
      g_free(key);                                                            \
      continue;                                                               \
    }

    GN4_BOOL_OPTION("enabled", has_enabled, enabled)
    GN4_BOOL_OPTION("editable", has_editable, editable)
    GN4_BOOL_OPTION("change_events", has_change_events, change_events)
    GN4_BOOL_OPTION("secret", has_secret, secret)
    GN4_BOOL_OPTION("selectable", has_selectable, selectable)
    GN4_BOOL_OPTION("submit_on_enter", has_submit_on_enter, submit_on_enter)
    GN4_BOOL_OPTION("chat_shortcuts", has_chat_shortcuts, chat_shortcuts)
    GN4_BOOL_OPTION("lens_shortcuts", has_lens_shortcuts, lens_shortcuts)
    GN4_BOOL_OPTION("modal", has_modal, modal)
    GN4_BOOL_OPTION("scroll_end", has_scroll_end, scroll_end)
    GN4_BOOL_OPTION("follow_bottom", has_follow_bottom, follow_bottom)
    GN4_BOOL_OPTION("shown", has_shown, shown)
    GN4_BOOL_OPTION("focus", has_focus, focus)
    GN4_BOOL_OPTION("pointer_events", has_pointer_events, pointer_events)
    GN4_BOOL_OPTION("orbit_field", has_orbit_field, orbit_field)
    GN4_BOOL_OPTION("playing", has_playing, playing)
    GN4_BOOL_OPTION("muted", has_muted, muted)
    GN4_BOOL_OPTION("loop", has_loop, loop)
    GN4_BOOL_OPTION("viewport", has_viewport, viewport)
    GN4_BOOL_OPTION("expand", has_expand, expand)
    GN4_BOOL_OPTION("hexpand", has_hexpand, hexpand)
    GN4_BOOL_OPTION("vexpand", has_vexpand, vexpand)
    GN4_BOOL_OPTION("homogeneous", has_homogeneous, homogeneous)
    GN4_BOOL_OPTION("wrap", has_wrap, wrap)
    GN4_BOOL_OPTION("draw_value", has_draw_value, draw_value)
    GN4_BOOL_OPTION("show_zoom_buttons", has_show_zoom_buttons, show_zoom_buttons)

#undef GN4_BOOL_OPTION

#define GN4_NUMBER_OPTION(Name, HasField, Field)                              \
    if (strcmp(key, Name) == 0) {                                             \
      double number = 0.0;                                                    \
      opts->HasField = TRUE;                                                  \
      if (!gn4_decode_number(buf, idx, &number)) {                            \
        g_free(key);                                                          \
        return FALSE;                                                         \
      }                                                                       \
      opts->Field = number;                                                   \
      g_free(key);                                                            \
      continue;                                                               \
    }

    GN4_NUMBER_OPTION("orbit_scene", has_orbit_scene, orbit_scene)
    GN4_NUMBER_OPTION("orbit_pulse", has_orbit_pulse, orbit_pulse)
    GN4_NUMBER_OPTION("orbit_bpm", has_orbit_bpm, orbit_bpm)
    GN4_NUMBER_OPTION("value", has_value, value)
    GN4_NUMBER_OPTION("scroll_value", has_scroll_value, scroll_value)
    GN4_NUMBER_OPTION("min", has_min, min)
    GN4_NUMBER_OPTION("max", has_max, max)
    GN4_NUMBER_OPTION("step", has_step, step)
    GN4_NUMBER_OPTION("icon_size", has_icon_size, icon_size)
    GN4_NUMBER_OPTION("width", has_width, width)
    GN4_NUMBER_OPTION("height", has_height, height)
    GN4_NUMBER_OPTION("min_width", has_min_width, min_width)
    GN4_NUMBER_OPTION("min_height", has_min_height, min_height)
    GN4_NUMBER_OPTION("spacing", has_spacing, spacing)
    GN4_NUMBER_OPTION("margin", has_margin, margin)
    GN4_NUMBER_OPTION("width_chars", has_width_chars, width_chars)
    GN4_NUMBER_OPTION("max_width_chars", has_max_width_chars, max_width_chars)
    GN4_NUMBER_OPTION("max_width", has_max_width, max_width)
    GN4_NUMBER_OPTION("min_children", has_min_children, min_children)
    GN4_NUMBER_OPTION("max_children", has_max_children, max_children)
    GN4_NUMBER_OPTION("selected_index", has_selected_index, selected_index)
    GN4_NUMBER_OPTION("latitude", has_latitude, latitude)
    GN4_NUMBER_OPTION("longitude", has_longitude, longitude)
    GN4_NUMBER_OPTION("zoom_level", has_zoom_level, zoom_level)
    GN4_NUMBER_OPTION("scroll_y", has_scroll_y, scroll_y)
    GN4_NUMBER_OPTION("reveal_start", has_reveal_start, reveal_start)
    GN4_NUMBER_OPTION("reveal_end", has_reveal_end, reveal_end)

#undef GN4_NUMBER_OPTION

    g_free(key);
    if (ei_skip_term(buf, idx) < 0)
      return FALSE;
  }
  if (opts->has_orbit_scene && (!isfinite(opts->orbit_scene) || opts->orbit_scene < 0 ||
      opts->orbit_scene > 2 || floor(opts->orbit_scene) != opts->orbit_scene))
    return FALSE;
  if (opts->has_orbit_pulse && (!isfinite(opts->orbit_pulse) ||
      opts->orbit_pulse < 0 || opts->orbit_pulse > 1))
    return FALSE;
  if (opts->has_scroll_y && (!isfinite(opts->scroll_y) || opts->scroll_y < 0))
    return FALSE;
  if (opts->has_reveal_start != opts->has_reveal_end ||
      (opts->has_reveal_start &&
       (!isfinite(opts->reveal_start) || !isfinite(opts->reveal_end) ||
        opts->reveal_start < 0 || opts->reveal_end < opts->reveal_start ||
        opts->reveal_end > G_MAXINT || floor(opts->reveal_start) != opts->reveal_start ||
        floor(opts->reveal_end) != opts->reveal_end)))
    return FALSE;
  if (opts->has_icon_size && (!isfinite(opts->icon_size) || opts->icon_size < 1 ||
      opts->icon_size > 256 || floor(opts->icon_size) != opts->icon_size))
    return FALSE;
  const char *policies[] = {opts->hscroll, opts->vscroll};
  for (guint p = 0; p < G_N_ELEMENTS(policies); p++) {
    const char *value = policies[p];
    if (value && strcmp(value, "automatic") != 0 &&
        strcmp(value, "never") != 0 && strcmp(value, "always") != 0)
      return FALSE;
  }
  return TRUE;
}

static void gn4_send_reply_ok(Gn4State *st, const erlang_ref *ref) {
  ei_x_buff reply;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_atom(&reply, "ok");
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_error(Gn4State *st, const erlang_ref *ref,
                                 const char *reason) {
  ei_x_buff reply;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "error");
  ei_x_encode_atom(&reply, reason ? reason : "unknown");
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_error_detail(Gn4State *st, const erlang_ref *ref,
                                        const char *reason,
                                        const char *detail) {
  ei_x_buff reply;
  const char *safe_reason = reason ? reason : "unknown";
  const char *safe_detail = detail ? detail : "";
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "error");
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, safe_reason);
  ei_x_encode_binary(&reply, safe_detail, (long)strlen(safe_detail));
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_ok_binary(Gn4State *st, const erlang_ref *ref,
                                     const char *value) {
  ei_x_buff reply;
  size_t length = value ? strlen(value) : 0;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "ok");
  ei_x_encode_binary(&reply, value ? value : "", (long)length);
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}


static void gn4_send_reply_ok_long(Gn4State *st, const erlang_ref *ref,
                                   long value) {
  ei_x_buff reply;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "ok");
  ei_x_encode_long(&reply, value);
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_ok_double(Gn4State *st, const erlang_ref *ref,
                                     double value) {
  ei_x_buff reply;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "ok");
  ei_x_encode_double(&reply, value);
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_ok_atom(Gn4State *st, const erlang_ref *ref,
                                  const char *value) {
  ei_x_buff reply;
  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "ok");
  ei_x_encode_atom(&reply, value);
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_send_reply_ok_bool(Gn4State *st, const erlang_ref *ref,
                                  gboolean value) {
  gn4_send_reply_ok_atom(st, ref, value ? "true" : "false");
}

static void gn4_event_begin(Gn4Widget *entry, ei_x_buff *event,
                            const char *event_name, int payload_size) {
  Gn4State *st = entry->state;
  ei_x_new_with_version(event);
  ei_x_encode_tuple_header(event, 6);
  ei_x_encode_atom(event, "gtknode4");
  ei_x_encode_atom(event, "event");
  ei_x_encode_ulonglong(event, ++st->event_seq);
  ei_x_encode_long(event, entry->id);
  ei_x_encode_atom(event, event_name);
  ei_x_encode_map_header(event, payload_size);
}

static void gn4_event_send(Gn4Widget *entry, ei_x_buff *event) {
  Gn4State *st = entry->state;
  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, event->buff,
              event->index);
  ei_x_free(event);
}

static void gn4_send_empty_event(Gn4Widget *entry, const char *name) {
  ei_x_buff event;
  gn4_event_begin(entry, &event, name, 0);
  gn4_event_send(entry, &event);
}

/* Viewport geometry is measured in root coordinates and clipped against every
 * scroll/overflow ancestor. Mapping alone remains true for off-screen children.
 * A 100 ms source also notices minimized windows without frame-clock callbacks. */
static double gn4_viewport_fraction(Gn4Widget *entry, gboolean *mapped) {
  GtkWidget *widget = entry->widget;
  GtkRoot *root = gtk_widget_get_root(widget);
  graphene_rect_t bounds, visible;
  *mapped = FALSE;
  if (!root || !gtk_widget_get_mapped(widget) || !gtk_widget_is_visible(widget))
    return 0;
  GtkNative *native = gtk_widget_get_native(widget);
  GdkSurface *surface = native ? gtk_native_get_surface(native) : NULL;
  if (!surface || !gdk_surface_get_mapped(surface) ||
      (GDK_IS_TOPLEVEL(surface) &&
       (gdk_toplevel_get_state(GDK_TOPLEVEL(surface)) & GDK_TOPLEVEL_STATE_MINIMIZED)))
    return 0;
  *mapped = TRUE;
  if (!gtk_widget_compute_bounds(widget, GTK_WIDGET(root), &bounds) ||
      bounds.size.width <= 0 || bounds.size.height <= 0)
    return 0;
  visible = bounds;
  for (GtkWidget *parent = gtk_widget_get_parent(widget); parent;
       parent = gtk_widget_get_parent(parent)) {
    if (GTK_IS_SCROLLED_WINDOW(parent) || GTK_IS_VIEWPORT(parent) ||
        GTK_IS_ROOT(parent) || gtk_widget_get_overflow(parent) == GTK_OVERFLOW_HIDDEN) {
      graphene_rect_t clip, intersection;
      if (!gtk_widget_compute_bounds(parent, GTK_WIDGET(root), &clip) ||
          !graphene_rect_intersection(&visible, &clip, &intersection))
        return 0;
      visible = intersection;
    }
  }
  return CLAMP((double)visible.size.width * visible.size.height /
                   ((double)bounds.size.width * bounds.size.height), 0.0, 1.0);
}

static void gn4_video_set_playing(Gn4Widget *entry, gboolean playing) {
  if (!entry->video_stream ||
      gtk_media_stream_get_playing(entry->video_stream) == playing)
    return;
  entry->video_sync = TRUE;
  gtk_media_stream_set_playing(entry->video_stream, playing);
  entry->video_sync = FALSE;
}

static void gn4_video_exclusive(Gn4Widget *entry) {
  GHashTableIter iter;
  gpointer value;
  g_hash_table_iter_init(&iter, entry->state->widgets);
  while (g_hash_table_iter_next(&iter, NULL, &value)) {
    Gn4Widget *other = value;
    if (other != entry && GTK_IS_VIDEO(other->widget)) {
      other->video_playing = FALSE;
      gn4_video_set_playing(other, FALSE);
    }
  }
}

static void gn4_video_emit_state(Gn4Widget *entry, const char *changed) {
  if (entry->suppress_events || entry->destroying || entry->video_sync)
    return;
  ei_x_buff event;
  gn4_event_begin(entry, &event, "video_state", 3);
  ei_x_encode_atom(&event, "changed");
  ei_x_encode_atom(&event, changed);
  ei_x_encode_atom(&event, "playing");
  ei_x_encode_atom(&event, entry->video_playing ? "true" : "false");
  ei_x_encode_atom(&event, "muted");
  ei_x_encode_atom(&event, entry->video_muted ? "true" : "false");
  gn4_event_send(entry, &event);
}

static void gn4_on_video_volume(GObject *object, GParamSpec *pspec, gpointer data) {
  Gn4Widget *entry = data;
  (void)pspec;
  if (entry->destroying) return;
  double volume = gtk_media_stream_get_volume(GTK_MEDIA_STREAM(object));
  /* GTK media controls can set volume=0 when muted. Keep the last positive
   * gain so that removing mute can restore sound instead of retaining zero. */
  if (volume > 0) entry->video_volume = volume;
}

static void gn4_video_restore_volume(Gn4Widget *entry) {
  if (entry->video_stream && gtk_media_stream_get_volume(entry->video_stream) == 0)
    gtk_media_stream_set_volume(entry->video_stream,
        entry->video_volume > 0 ? entry->video_volume : 1.0);
}

static void gn4_on_video_muted(GObject *object, GParamSpec *pspec, gpointer data) {
  Gn4Widget *entry = data;
  (void)pspec;
  if (entry->destroying) return;
  gboolean muted = gtk_media_stream_get_muted(GTK_MEDIA_STREAM(object));
  if (muted == entry->video_muted) return;
  entry->video_muted = muted;
  if (!muted) gn4_video_restore_volume(entry);
  gn4_video_emit_state(entry, "muted");
}

static void gn4_on_video_playing(GObject *object, GParamSpec *pspec, gpointer data) {
  Gn4Widget *entry = data;
  (void)pspec;
  /* Decoder preparation/failure can change playing without a user action.
   * Do not carry that pause into the next valid source in the feed. */
  if (entry->destroying || entry->video_sync ||
      object != G_OBJECT(entry->video_stream) ||
      !gtk_media_stream_is_prepared(GTK_MEDIA_STREAM(object)) ||
      gtk_media_stream_get_error(GTK_MEDIA_STREAM(object)))
    return;
  gboolean playing = gtk_media_stream_get_playing(GTK_MEDIA_STREAM(object));
  /* GObject can defer a nested notify until the current callback returns.
   * Ignore that echo after an offscreen request was rejected below. */
  if (playing == entry->video_playing) return;
  entry->video_playing = playing;
  if (entry->video_playing) {
    gboolean mapped;
    if (gn4_viewport_fraction(entry, &mapped) <= 0 || !mapped) {
      /* A rejected offscreen action must not pause the visible video or
       * leave an intent that restarts unexpectedly on a later scroll. */
      entry->video_playing = FALSE;
      gn4_video_set_playing(entry, FALSE);
    } else {
      gn4_video_exclusive(entry);
    }
  }
  gn4_video_emit_state(entry, "playing");
}

static void gn4_encode_viewport(ei_x_buff *buffer, double fraction, gboolean mapped) {
  ei_x_encode_atom(buffer, "fraction");
  ei_x_encode_double(buffer, fraction);
  ei_x_encode_atom(buffer, "mapped");
  ei_x_encode_atom(buffer, mapped ? "true" : "false");
}

/* Actual decoder state for diagnosis. has_audio is meaningful only once the
 * stream is prepared; these properties cannot prove an OS output is audible. */
static void gn4_encode_video_audio(ei_x_buff *buffer, Gn4Widget *entry) {
  GtkMediaStream *stream = entry->video_stream;
  const GError *error = stream ? gtk_media_stream_get_error(stream) : NULL;
  ei_x_encode_map_header(buffer, 8);
  ei_x_encode_atom(buffer, "available");
  ei_x_encode_atom(buffer, stream ? "true" : "false");
  ei_x_encode_atom(buffer, "prepared");
  ei_x_encode_atom(buffer, stream && gtk_media_stream_is_prepared(stream) ? "true" : "false");
  ei_x_encode_atom(buffer, "has_audio");
  ei_x_encode_atom(buffer, stream && gtk_media_stream_has_audio(stream) ? "true" : "false");
  ei_x_encode_atom(buffer, "muted");
  ei_x_encode_atom(buffer, (stream ? gtk_media_stream_get_muted(stream) : entry->video_muted)
                  ? "true" : "false");
  ei_x_encode_atom(buffer, "volume");
  if (stream) ei_x_encode_double(buffer, gtk_media_stream_get_volume(stream));
  else ei_x_encode_atom(buffer, "undefined");
  ei_x_encode_atom(buffer, "playing");
  ei_x_encode_atom(buffer, stream && gtk_media_stream_get_playing(stream) ? "true" : "false");
  ei_x_encode_atom(buffer, "backend");
  if (stream) {
    const char *backend = G_OBJECT_TYPE_NAME(stream);
    ei_x_encode_binary(buffer, backend, strlen(backend));
  } else ei_x_encode_atom(buffer, "undefined");
  ei_x_encode_atom(buffer, "error");
  if (error) {
    char *message = g_utf8_make_valid(error->message, MIN(strlen(error->message), 512));
    ei_x_encode_binary(buffer, message, strlen(message));
    g_free(message);
  } else ei_x_encode_atom(buffer, "undefined");
}

static void gn4_video_error(Gn4Widget *entry) {
  if (!entry->video_stream || entry->video_error_reported || entry->suppress_events ||
      entry->destroying)
    return;
  const GError *error = gtk_media_stream_get_error(entry->video_stream);
  if (!error)
    return;
  entry->video_error_reported = TRUE;
  entry->video_playing = FALSE;
  gn4_video_set_playing(entry, FALSE);
  char *message = g_utf8_make_valid(error->message, MIN(strlen(error->message), 512));
  ei_x_buff event;
  gn4_event_begin(entry, &event, "video_error", 3);
  ei_x_encode_atom(&event, "source");
  ei_x_encode_long(&event, entry->video_source);
  ei_x_encode_atom(&event, "reason");
  /* GTK's built-in 'none' implementation is also its missing-module fallback.
   * It cannot decode any file. Do not infer this from translated error text or
   * classify an individual unsupported codec as a missing media backend. */
  ei_x_encode_atom(&event,
      !strcmp(G_OBJECT_TYPE_NAME(entry->video_stream), "GtkNoMediaFile")
          ? "media_backend_unavailable" : "media_decode_failed");
  ei_x_encode_atom(&event, "message");
  ei_x_encode_binary(&event, message, strlen(message));
  gn4_event_send(entry, &event);
  g_free(message);
}

/* Decoder preparation is separate from a successful local file assignment.
 * Report once per source, including preloads, without playing or unmuting it.
 * The timer retries when preparation completed synchronously during config,
 * while suppress_events was set and the reply had not yet reached Erlang. */
static void gn4_video_prepared(Gn4Widget *entry) {
  GtkMediaStream *stream = entry->video_stream;
  if (!stream || entry->video_prepared_reported || entry->video_error_reported ||
      entry->suppress_events || entry->destroying ||
      !gtk_media_stream_is_prepared(stream) || gtk_media_stream_get_error(stream))
    return;
  entry->video_prepared_reported = TRUE;
  ei_x_buff event;
  gn4_event_begin(entry, &event, "video_prepared", 4);
  ei_x_encode_atom(&event, "source");
  ei_x_encode_long(&event, entry->video_source);
  ei_x_encode_atom(&event, "has_video");
  ei_x_encode_atom(&event, gtk_media_stream_has_video(stream) ? "true" : "false");
  ei_x_encode_atom(&event, "has_audio");
  ei_x_encode_atom(&event, gtk_media_stream_has_audio(stream) ? "true" : "false");
  ei_x_encode_atom(&event, "duration_us");
  ei_x_encode_longlong(&event, gtk_media_stream_get_duration(stream));
  gn4_event_send(entry, &event);
}

static void gn4_on_video_prepared(GObject *object, GParamSpec *pspec, gpointer data) {
  Gn4Widget *entry = data;
  (void)pspec;
  if (object == G_OBJECT(entry->video_stream))
    gn4_video_prepared(entry);
}

static gboolean gn4_viewport_tick(gpointer data) {
  Gn4Widget *entry = data;
  if (entry->destroying)
    return G_SOURCE_CONTINUE;
  gboolean mapped;
  double fraction = gn4_viewport_fraction(entry, &mapped);
  if (GTK_IS_VIDEO(entry->widget)) {
    gn4_video_error(entry);
    gn4_video_prepared(entry);
    gn4_video_set_playing(entry, entry->video_playing && mapped && fraction > 0);
  }
  if (entry->viewport_events && !entry->suppress_events &&
      (!entry->viewport_reported || mapped != entry->viewport_mapped ||
       fabs(fraction - entry->viewport_fraction) >= 0.005 ||
       (fraction == 0) != (entry->viewport_fraction == 0))) {
    ei_x_buff event;
    entry->viewport_reported = TRUE;
    entry->viewport_mapped = mapped;
    entry->viewport_fraction = fraction;
    gn4_event_begin(entry, &event, "viewport", 2);
    gn4_encode_viewport(&event, fraction, mapped);
    gn4_event_send(entry, &event);
  }
  return G_SOURCE_CONTINUE;
}

static void gn4_on_video_unmap(GtkWidget *widget, gpointer data) {
  (void)widget;
  gn4_video_set_playing(data, FALSE);
}

static void gn4_video_file(Gn4Widget *entry, const char *filename) {
  entry->video_error_reported = FALSE;
  entry->video_prepared_reported = FALSE;
  entry->video_source++;
  if (entry->video_stream) {
    g_signal_handlers_disconnect_by_data(entry->video_stream, entry);
    gn4_video_set_playing(entry, FALSE);
    g_clear_object(&entry->video_stream);
  }
  /* Explicitly release the old decoder. set_filename(NULL) may be a no-op
   * for a custom stream, and assigning the same filename may otherwise keep
   * the previous stream (including its terminal error) alive. */
  gtk_video_set_media_stream(GTK_VIDEO(entry->widget), NULL);
  if (filename[0]) gtk_video_set_filename(GTK_VIDEO(entry->widget), filename);
  GtkMediaStream *stream = gtk_video_get_media_stream(GTK_VIDEO(entry->widget));
  if (stream) {
    entry->video_stream = g_object_ref(stream);
    gtk_media_stream_set_volume(stream, entry->video_volume);
    gtk_media_stream_set_muted(stream, entry->video_muted);
    gtk_media_stream_set_loop(stream, entry->video_loop);
    g_signal_connect(stream, "notify::playing", G_CALLBACK(gn4_on_video_playing), entry);
    g_signal_connect(stream, "notify::muted", G_CALLBACK(gn4_on_video_muted), entry);
    g_signal_connect(stream, "notify::volume", G_CALLBACK(gn4_on_video_volume), entry);
    g_signal_connect(stream, "notify::prepared", G_CALLBACK(gn4_on_video_prepared), entry);
  }
}

static void gn4_motion_finished(GtkWidget *widget, long id, const char *status, gpointer data) {
  (void)widget;
  Gn4Widget *entry = data;
  if (entry->destroying) return;
  ei_x_buff event;
  gn4_event_begin(entry, &event, "motion_finished", 2);
  ei_x_encode_atom(&event, "animation_id"); ei_x_encode_long(&event, id);
  ei_x_encode_atom(&event, "status"); ei_x_encode_atom(&event, status);
  gn4_event_send(entry, &event);
}

/* Opt-in pointer events keep existing picture widgets passive. Drag offsets
 * are cumulative, so consumers can coalesce updates without losing motion. */
static void gn4_send_pointer(Gn4Widget *entry, const char *name,
                             const char *x_key, const char *y_key,
                             double x, double y) {
  ei_x_buff event;
  if (!entry->pointer_events || entry->suppress_events || entry->destroying)
    return;
  gn4_event_begin(entry, &event, name, 5);
  ei_x_encode_atom(&event, x_key);
  ei_x_encode_double(&event, x);
  ei_x_encode_atom(&event, y_key);
  ei_x_encode_double(&event, y);
  ei_x_encode_atom(&event, "width");
  ei_x_encode_long(&event, gtk_widget_get_width(entry->widget));
  ei_x_encode_atom(&event, "height");
  ei_x_encode_long(&event, gtk_widget_get_height(entry->widget));
  ei_x_encode_atom(&event, "button");
  ei_x_encode_long(&event, entry->pointer_button);
  gn4_event_send(entry, &event);
}
static void gn4_on_drag_begin(GtkGestureDrag *gesture, double x, double y,
                              gpointer data) {
  Gn4Widget *entry = data;
  entry->pointer_button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
  gn4_send_pointer(entry, "pointer_drag_begin", "x", "y", x, y);
}
static void gn4_on_drag_update(GtkGestureDrag *gesture, double dx, double dy,
                               gpointer data) {
  (void)gesture;
  gn4_send_pointer(data, "pointer_drag_update", "dx", "dy", dx, dy);
}
static void gn4_on_drag_end(GtkGestureDrag *gesture, double dx, double dy,
                            gpointer data) {
  (void)gesture;
  gn4_send_pointer(data, "pointer_drag_end", "dx", "dy", dx, dy);
}
static void gn4_on_drag_cancel(GtkGesture *gesture, GdkEventSequence *sequence,
                               gpointer data) {
  (void)gesture;
  (void)sequence;
  gn4_send_pointer(data, "pointer_cancel", "dx", "dy", 0, 0);
}
static void gn4_on_pointer_pressed(GtkGestureClick *gesture, int n_press,
                                   double x, double y, gpointer data) {
  Gn4Widget *entry = data;
  if (n_press != 2)
    return;
  entry->pointer_button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
  gn4_send_pointer(entry, "pointer_doubleclick", "x", "y", x, y);
}
static gboolean gn4_on_pointer_scroll(GtkEventControllerScroll *controller,
                                      double dx, double dy, gpointer data) {
  Gn4Widget *entry = data;
  (void)controller;
  if (!entry->pointer_events || entry->destroying)
    return FALSE;
  gn4_send_pointer(entry, "pointer_scroll", "dx", "dy", dx, dy);
  return TRUE;
}
static void gn4_pointer_events(Gn4Widget *entry, gboolean enabled) {
  if (!GTK_IS_PICTURE(entry->widget))
    return;
  if (enabled && !entry->pointer_drag) {
    GtkGesture *drag = gtk_gesture_drag_new();
    GtkGesture *click = gtk_gesture_click_new();
    GtkEventController *scroll = gtk_event_controller_scroll_new(
        GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES | GTK_EVENT_CONTROLLER_SCROLL_DISCRETE);
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(drag), 0);
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    g_signal_connect(drag, "drag-begin", G_CALLBACK(gn4_on_drag_begin), entry);
    g_signal_connect(drag, "drag-update", G_CALLBACK(gn4_on_drag_update), entry);
    g_signal_connect(drag, "drag-end", G_CALLBACK(gn4_on_drag_end), entry);
    g_signal_connect(drag, "cancel", G_CALLBACK(gn4_on_drag_cancel), entry);
    g_signal_connect(click, "pressed", G_CALLBACK(gn4_on_pointer_pressed), entry);
    g_signal_connect(scroll, "scroll", G_CALLBACK(gn4_on_pointer_scroll), entry);
    entry->pointer_drag = GTK_EVENT_CONTROLLER(drag);
    entry->pointer_click = GTK_EVENT_CONTROLLER(click);
    entry->pointer_scroll = scroll;
    gtk_widget_add_controller(entry->widget, entry->pointer_drag);
    gtk_widget_add_controller(entry->widget, entry->pointer_click);
    gtk_widget_add_controller(entry->widget, scroll);
    gtk_gesture_group(drag, click);
  }
  entry->pointer_events = enabled;
  if (entry->pointer_drag) {
    GtkPropagationPhase phase = enabled ? GTK_PHASE_BUBBLE : GTK_PHASE_NONE;
    gtk_event_controller_set_propagation_phase(entry->pointer_drag, phase);
    gtk_event_controller_set_propagation_phase(entry->pointer_click, phase);
    gtk_event_controller_set_propagation_phase(entry->pointer_scroll, phase);
  }
}

static void gn4_on_button_clicked(GtkButton *button, gpointer user_data) {
  Gn4Widget *entry = user_data;
  (void)button;
  if (!entry->suppress_events)
    gn4_send_empty_event(entry, "clicked");
}

#include "erm_voice_notes_keys.h"
#include "gtknode4_chat.h"

/* Reuse hardware Return's composition, sensitivity and held-key guards. */
static void gn4_keyboard_submit(gpointer data) {
  Gn4Widget *entry = data;
  if (entry->chat_pressed_key) return;
  gn4_chat_key_pressed(NULL, GDK_KEY_Return, 0, 0, entry);
  gn4_chat_key_released(NULL, GDK_KEY_Return, 0, 0, entry);
}

static void gn4_on_entry_activate(GtkEntry *widget, gpointer user_data) {
  Gn4Widget *entry = user_data;
  const char *text;
  ei_x_buff event;
  if (entry->suppress_events)
    return;
  /* Secret fields must not put credentials in gtkgs event history. The
   * owning UI reads them explicitly, then clears the native entry. */
  text = gtk_entry_get_visibility(widget)
             ? gtk_editable_get_text(GTK_EDITABLE(widget)) : "";
  gn4_event_begin(entry, &event, "activate", 2);
  ei_x_encode_atom(&event, "key");
  ei_x_encode_atom(&event, "return");
  ei_x_encode_atom(&event, "text");
  ei_x_encode_binary(&event, text, (long)strlen(text));
  gn4_event_send(entry, &event);
}

/* Live search is opt-in so existing entry users keep their event contract.
 * Secret entry contents must never enter the GTK event history. */
static void gn4_on_entry_changed(GtkEditable *editable, gpointer user_data) {
  Gn4Widget *entry = user_data;
  const char *text;
  ei_x_buff event;
  if (entry->destroying || entry->suppress_events || !entry->change_events)
    return;
  text = gtk_entry_get_visibility(GTK_ENTRY(editable))
             ? gtk_editable_get_text(editable) : "";
  gn4_event_begin(entry, &event, "changed", 1);
  ei_x_encode_atom(&event, "text");
  ei_x_encode_binary(&event, text, (long)strlen(text));
  gn4_event_send(entry, &event);
}

static void gn4_on_scale_changed(GtkRange *range, gpointer user_data) {
  Gn4Widget *entry = user_data;
  ei_x_buff event;
  if (entry->suppress_events)
    return;
  gn4_event_begin(entry, &event, "value_changed", 1);
  ei_x_encode_atom(&event, "value");
  ei_x_encode_double(&event, gtk_range_get_value(range));
  gn4_event_send(entry, &event);
}

#ifdef HAVE_LIBSHUMATE
static gboolean gn4_map_set_source(GtkWidget *widget, const char *source_id) {
  ShumateMapSourceRegistry *registry;
  ShumateMapSource *source;
  const char *wanted = (source_id && source_id[0] != '\0')
                           ? source_id
                           : SHUMATE_MAP_SOURCE_OSM_MAPNIK;

  if (!SHUMATE_IS_SIMPLE_MAP(widget))
    return FALSE;

  registry = shumate_map_source_registry_new_with_defaults();
  if (!registry)
    return FALSE;

  source = shumate_map_source_registry_get_by_id(registry, wanted);
  if (!source) {
    fprintf(stderr, "gtknode4: libshumate map source not found: %s\n", wanted);
    g_object_unref(registry);
    return FALSE;
  }

  shumate_simple_map_set_map_source(SHUMATE_SIMPLE_MAP(widget), source);
  g_object_unref(registry);
  return TRUE;
}

static void gn4_emit_map_changed(Gn4Widget *entry) {
  ShumateViewport *viewport;
  ShumateMapSource *source;
  const char *source_id = "";
  ei_x_buff event;

  if (!entry || entry->suppress_events || !SHUMATE_IS_SIMPLE_MAP(entry->widget))
    return;

  viewport = shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(entry->widget));
  if (!viewport)
    return;

  source = shumate_simple_map_get_map_source(SHUMATE_SIMPLE_MAP(entry->widget));
  if (source && shumate_map_source_get_id(source))
    source_id = shumate_map_source_get_id(source);

  gn4_event_begin(entry, &event, "map_changed", 4);
  ei_x_encode_atom(&event, "latitude");
  ei_x_encode_double(&event, shumate_location_get_latitude(SHUMATE_LOCATION(viewport)));
  ei_x_encode_atom(&event, "longitude");
  ei_x_encode_double(&event, shumate_location_get_longitude(SHUMATE_LOCATION(viewport)));
  ei_x_encode_atom(&event, "zoom_level");
  ei_x_encode_double(&event, shumate_viewport_get_zoom_level(viewport));
  ei_x_encode_atom(&event, "source_id");
  ei_x_encode_binary(&event, source_id, (long)strlen(source_id));
  gn4_event_send(entry, &event);
}

/* Use GObject property notifications instead of ShumateViewport::changed.
 * The latter was added in libshumate 1.6; latitude/longitude/zoom properties
 * are part of the older 1.0 API and keep the ERM map widget portable across
 * distributions shipping earlier libshumate releases. */
static void gn4_on_map_viewport_notify(GObject *object, GParamSpec *pspec,
                                       gpointer user_data) {
  (void)object;
  (void)pspec;
  gn4_emit_map_changed((Gn4Widget *)user_data);
}
#endif

static void gn4_on_list_selected(GtkListBox *box, GtkListBoxRow *row,
                                 gpointer user_data) {
  Gn4Widget *entry = user_data;
  GtkWidget *child;
  const char *text = "";
  ei_x_buff event;
  (void)box;
  if (entry->suppress_events || !row)
    return;
  child = gtk_list_box_row_get_child(row);
  if (GTK_IS_LABEL(child))
    text = gtk_label_get_text(GTK_LABEL(child));
  gn4_event_begin(entry, &event, "selection_changed", 3);
  ei_x_encode_atom(&event, "index");
  ei_x_encode_long(&event, gtk_list_box_row_get_index(row));
  ei_x_encode_atom(&event, "text");
  ei_x_encode_binary(&event, text, (long)strlen(text));
  ei_x_encode_atom(&event, "selected");
  ei_x_encode_atom(&event, "true");
  gn4_event_send(entry, &event);
}

static gboolean gn4_on_window_close(GtkWindow *window, gpointer user_data) {
  Gn4Widget *entry = user_data;
  gtk_widget_set_visible(GTK_WIDGET(window), FALSE);
  if (!entry->suppress_events)
    gn4_send_empty_event(entry, "hidden");
  return TRUE;
}

static GtkOrientation gn4_orientation(const char *value) {
  return value && strcmp(value, "horizontal") == 0 ? GTK_ORIENTATION_HORIZONTAL
                                                    : GTK_ORIENTATION_VERTICAL;
}

static GtkPolicyType gn4_scroll_policy(const char *value) {
  if (strcmp(value, "never") == 0)
    return GTK_POLICY_NEVER;
  if (strcmp(value, "always") == 0)
    return GTK_POLICY_ALWAYS;
  return GTK_POLICY_AUTOMATIC;
}

static const char *gn4_scroll_policy_name(GtkPolicyType policy) {
  if (policy == GTK_POLICY_NEVER)
    return "never";
  if (policy == GTK_POLICY_ALWAYS)
    return "always";
  return "automatic";
}

static GtkAlign gn4_align(const char *value) {
  if (!value || strcmp(value, "fill") == 0)
    return GTK_ALIGN_FILL;
  if (strcmp(value, "start") == 0)
    return GTK_ALIGN_START;
  if (strcmp(value, "end") == 0)
    return GTK_ALIGN_END;
  if (strcmp(value, "center") == 0)
    return GTK_ALIGN_CENTER;
  return GTK_ALIGN_FILL;
}

static void gn4_list_clear(GtkListBox *list) {
  GtkWidget *child = gtk_widget_get_first_child(GTK_WIDGET(list));
  while (child) {
    GtkWidget *next = gtk_widget_get_next_sibling(child);
    gtk_list_box_remove(list, child);
    child = next;
  }
}

static void gn4_list_append(GtkListBox *list, const char *text) {
  GtkWidget *label = gtk_label_new(text ? text : "");
  gtk_label_set_xalign(GTK_LABEL(label), 0.0f);
  gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_MIDDLE);
  gtk_widget_set_margin_start(label, 12);
  gtk_widget_set_margin_end(label, 12);
  gtk_widget_set_margin_top(label, 10);
  gtk_widget_set_margin_bottom(label, 10);
  gtk_list_box_append(list, label);
}


static int gn4_list_selected_index(GtkListBox *list) {
  GtkListBoxRow *row;

  if (!list)
    return -1;

  row = gtk_list_box_get_selected_row(list);
  return row ? gtk_list_box_row_get_index(row) : -1;
}

static void gn4_list_select_index(GtkListBox *list, int index) {
  GtkListBoxRow *row;

  if (!list)
    return;

  if (index < 0) {
    gtk_list_box_unselect_all(list);
    return;
  }

  row = gtk_list_box_get_row_at_index(list, index);
  if (row)
    gtk_list_box_select_row(list, row);
  else
    gtk_list_box_unselect_all(list);
}

static const char *gn4_list_row_text(GtkWidget *widget) {
  GtkWidget *child;

  if (!GTK_IS_LIST_BOX_ROW(widget))
    return "";

  child = gtk_list_box_row_get_child(GTK_LIST_BOX_ROW(widget));
  return GTK_IS_LABEL(child) ? gtk_label_get_text(GTK_LABEL(child)) : "";
}

static void gn4_send_reply_ok_list_items(Gn4State *st, const erlang_ref *ref,
                                         GtkListBox *list) {
  ei_x_buff reply;
  GtkWidget *child;
  int count = 0;

  for (child = gtk_widget_get_first_child(GTK_WIDGET(list)); child;
       child = gtk_widget_get_next_sibling(child))
    count++;

  ei_x_new_with_version(&reply);
  ei_x_encode_tuple_header(&reply, 4);
  ei_x_encode_atom(&reply, "gtknode4");
  ei_x_encode_atom(&reply, "reply");
  ei_x_encode_ref(&reply, (erlang_ref *)ref);
  ei_x_encode_tuple_header(&reply, 2);
  ei_x_encode_atom(&reply, "ok");
  if (count == 0) {
    ei_x_encode_empty_list(&reply);
  } else {
    ei_x_encode_list_header(&reply, count);
    for (child = gtk_widget_get_first_child(GTK_WIDGET(list)); child;
         child = gtk_widget_get_next_sibling(child)) {
      const char *row_text = gn4_list_row_text(child);
      ei_x_encode_binary(&reply, row_text, (long)strlen(row_text));
    }
    ei_x_encode_empty_list(&reply);
  }

  ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff,
              reply.index);
  ei_x_free(&reply);
}

static void gn4_css_parse_error(GtkCssProvider *provider,
                                GtkCssSection *section,
                                const GError *error,
                                gpointer user_data) {
  Gn4CssParseError *parse_error = user_data;
  (void)provider;
  (void)section;
  if (parse_error && parse_error->message == NULL && error && error->message)
    parse_error->message = g_strdup(error->message);
}

static void gn4_remove_provider_for_display(gpointer key, gpointer value,
                                            gpointer user_data) {
  GdkDisplay *display = user_data;
  (void)key;
  if (display && value)
    gtk_style_context_remove_provider_for_display(
        display, GTK_STYLE_PROVIDER(value));
}

static gboolean gn4_remove_stylesheet(Gn4State *st, const char *name) {
  GtkCssProvider *provider;
  GdkDisplay *display;

  if (!st || !st->stylesheets || !name || name[0] == '\0')
    return FALSE;

  provider = g_hash_table_lookup(st->stylesheets, name);
  if (!provider)
    return TRUE;

  display = gdk_display_get_default();
  if (display)
    gtk_style_context_remove_provider_for_display(
        display, GTK_STYLE_PROVIDER(provider));

  g_hash_table_remove(st->stylesheets, name);
  return TRUE;
}

static gboolean gn4_set_stylesheet(Gn4State *st, const char *name,
                                   const char *css, char **error_message) {
  GtkCssProvider *provider;
  GdkDisplay *display;
  Gn4CssParseError parse_error = {NULL};
  gulong parse_handler;

  if (error_message)
    *error_message = NULL;

  if (!st || !st->stylesheets || !name || name[0] == '\0' || !css) {
    if (error_message)
      *error_message = g_strdup("badarg");
    return FALSE;
  }

  display = gdk_display_get_default();
  if (!display) {
    if (error_message)
      *error_message = g_strdup("no_display");
    return FALSE;
  }

  provider = gtk_css_provider_new();
  if (!provider) {
    if (error_message)
      *error_message = g_strdup("css_provider_alloc_failed");
    return FALSE;
  }

  parse_handler = g_signal_connect(provider, "parsing-error",
                                   G_CALLBACK(gn4_css_parse_error),
                                   &parse_error);
  gtk_css_provider_load_from_data(provider, css, -1);
  g_signal_handler_disconnect(provider, parse_handler);

  if (parse_error.message != NULL) {
    if (error_message)
      *error_message = parse_error.message;
    else
      g_free(parse_error.message);
    g_object_unref(provider);
    return FALSE;
  }

  gn4_remove_stylesheet(st, name);
  gtk_style_context_add_provider_for_display(
      display, GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  g_hash_table_insert(st->stylesheets, g_strdup(name), provider);
  return TRUE;
}



#ifdef GDK_WINDOWING_X11
static Display *gn4_x11_display(GtkWidget *widget) {
  GdkDisplay *display = gtk_widget_get_display(widget);
  if (!display || !GDK_IS_X11_DISPLAY(display) || gdk_display_is_closed(display))
    return NULL;
  return gdk_x11_display_get_xdisplay(display);
}

/* Mapping precedes the first draw. Keep the cover until GTK has painted a
 * laid-out window. The clock connection follows the GtkWidget's lifetime,
 * without holding a pointer into the native node's widget registry. */
static void gn4_phone_painted(GdkFrameClock *clock, GtkWidget *widget) {
  const char *phase = g_object_get_data(G_OBJECT(widget), "erm-phone-phase");
  if (!phase || !gtk_widget_get_mapped(widget) ||
      gtk_widget_get_frame_clock(widget) != clock) {
    g_signal_handlers_disconnect_by_func(clock, gn4_phone_painted, widget);
    return;
  }
  GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(widget));
  GtkWidget *child = gtk_window_get_child(GTK_WINDOW(widget));
  if (!surface || !gdk_surface_get_mapped(surface) || !child ||
      !gtk_widget_get_mapped(child) || gtk_widget_get_width(child) <= 1 ||
      gtk_widget_get_height(child) <= 1)
    return;

  Display *dpy = gn4_x11_display(widget);
  if (!dpy)
    return;
  Atom property = XInternAtom(dpy, "_ERM_PHONE_FIRST_PAINT", False);
  XChangeProperty(dpy, DefaultRootWindow(dpy), property, XA_STRING, 8,
                  PropModeReplace, (const unsigned char *)phase, (int)strlen(phase));
  XFlush(dpy);
  g_object_set_data(G_OBJECT(widget), "erm-phone-painted", GINT_TO_POINTER(1));
  g_object_set_data(G_OBJECT(widget), "erm-phone-phase", NULL);
  g_signal_handlers_disconnect_by_func(clock, gn4_phone_painted, widget);
}

static void gn4_phone_map(GtkWidget *widget, gpointer unused) {
  (void)unused;
  GdkFrameClock *clock = gtk_widget_get_frame_clock(widget);
  if (clock && g_object_get_data(G_OBJECT(widget), "erm-phone-phase")) {
    g_signal_handlers_disconnect_by_func(clock, gn4_phone_painted, widget);
    g_signal_connect_object(clock, "after-paint", G_CALLBACK(gn4_phone_painted),
                            widget, G_CONNECT_AFTER);
    gtk_widget_queue_draw(widget);
  }
}

static void gn4_phone_role(GtkWidget *widget, const char *role) {
  if (g_object_get_data(G_OBJECT(widget), "erm-phone-painted"))
    return;
  const char *phase = !strcmp(role, "erm-phone-greeter") ? "greeter" :
                      !strcmp(role, "erm-phone-desktop") ? "desktop" : NULL;
  if (!phase && !g_object_get_data(G_OBJECT(widget), "erm-phone-phase"))
    return;
  g_object_set_data(G_OBJECT(widget), "erm-phone-phase", (gpointer)phase);
  g_signal_handlers_disconnect_by_func(widget, gn4_phone_map, NULL);
  if (phase) {
    g_signal_connect(widget, "map", G_CALLBACK(gn4_phone_map), NULL);
    if (gtk_widget_get_mapped(widget))
      gn4_phone_map(widget, NULL);
  }
}
#endif

/* Window-manager identity belongs to each top-level window, not to the shared
 * gtknode4 process.  This allows erm_mpv, erm_lens, erm_wallet, etc. to share
 * one C-node while herbstluftwm can still match class/instance/role per app.
 *
 * GTK4 has no backend-neutral WM_CLASS setter.  For X11 WMs we set the ICCCM
 * properties directly.  On Wayland these options are harmless no-ops. */
static void gn4_apply_window_identity(Gn4Widget *entry, Gn4Options *opts) {
  GtkWidget *widget;
  const char *wm_class;
  const char *wm_instance;
  const char *window_role;

  if (!entry || !opts || !GTK_IS_WINDOW(entry->widget))
    return;

  widget = entry->widget;
  wm_class = opts->wm_class;
  wm_instance = opts->wm_instance ? opts->wm_instance : opts->wm_class;
  window_role = opts->window_role;

  if (!wm_class && !wm_instance && !window_role)
    return;

#ifdef GDK_WINDOWING_X11
  if (!gtk_widget_get_realized(widget))
    gtk_widget_realize(widget);

  {
    Display *xdisplay = gn4_x11_display(widget);
    GdkSurface *surface = gtk_native_get_surface(GTK_NATIVE(widget));

    if (xdisplay && surface) {
      Window xwindow = gdk_x11_surface_get_xid(surface);

      if (window_role)
        gn4_phone_role(widget, window_role);
      if (xwindow && wm_class && wm_class[0] != '\0') {
        XClassHint hint;
        hint.res_name = (char *)((wm_instance && wm_instance[0] != '\0')
                                     ? wm_instance
                                     : wm_class);
        hint.res_class = (char *)wm_class;
        XSetClassHint(xdisplay, xwindow, &hint);
      }

      if (xwindow && window_role && window_role[0] != '\0') {
        Atom role_atom = XInternAtom(xdisplay, "WM_WINDOW_ROLE", False);
        XChangeProperty(xdisplay, xwindow, role_atom, XA_STRING, 8,
                        PropModeReplace, (const unsigned char *)window_role,
                        (int)strlen(window_role));
      }

      XFlush(xdisplay);
    }
  }
#else
  (void)widget;
  (void)wm_class;
  (void)wm_instance;
  (void)window_role;
#endif
}

static void gn4_apply_css_classes(GtkWidget *widget, const char *classes) {
  char **split;
  int i;

  if (!widget || !classes || classes[0] == '\0')
    return;

  split = g_strsplit_set(classes, " \t\r\n", -1);
  if (!split)
    return;

  for (i = 0; split[i] != NULL; i++) {
    if (split[i][0] != '\0')
      gtk_widget_add_css_class(widget, split[i]);
  }

  g_strfreev(split);
}

static gboolean gn4_input_purpose(const char *name, GtkInputPurpose *purpose) {
  static const struct { const char *name; GtkInputPurpose purpose; } names[] = {
    {"free_form", GTK_INPUT_PURPOSE_FREE_FORM}, {"alphanumeric", GTK_INPUT_PURPOSE_FREE_FORM},
    {"symbols", GTK_INPUT_PURPOSE_FREE_FORM}, {"alpha", GTK_INPUT_PURPOSE_ALPHA},
    {"digits", GTK_INPUT_PURPOSE_DIGITS}, {"number", GTK_INPUT_PURPOSE_NUMBER},
    {"numeric", GTK_INPUT_PURPOSE_NUMBER}, {"phone", GTK_INPUT_PURPOSE_PHONE},
    {"url", GTK_INPUT_PURPOSE_URL}, {"email", GTK_INPUT_PURPOSE_EMAIL},
    {"name", GTK_INPUT_PURPOSE_NAME}, {"password", GTK_INPUT_PURPOSE_PASSWORD},
    {"pin", GTK_INPUT_PURPOSE_PIN}
  };
  for (guint i = 0; i < G_N_ELEMENTS(names); ++i)
    if (!strcmp(name, names[i].name)) {
      *purpose = names[i].purpose;
      return TRUE;
    }
  return FALSE;
}

/* A caption and themed image share one focus stop and one click target.
 * Keep the caption intact for accessibility, including when it ellipsizes. */
static GtkWidget *gn4_button_image(GtkButton *button) {
  GtkWidget *child = gtk_button_get_child(button);
  if (GTK_IS_BOX(child)) child = gtk_widget_get_first_child(child);
  return GTK_IS_IMAGE(child) ? child : NULL;
}

static GtkLabel *gn4_button_caption(GtkButton *button) {
  GtkWidget *child = gtk_button_get_child(button);
  if (!GTK_IS_BOX(child)) return NULL;
  GtkWidget *caption = gtk_widget_get_last_child(child);
  return GTK_IS_LABEL(caption) ? GTK_LABEL(caption) : NULL;
}

static const char *gn4_button_text(GtkButton *button) {
  GtkLabel *caption = gn4_button_caption(button);
  return caption ? gtk_label_get_text(caption) : gtk_button_get_label(button);
}

static void gn4_button_set_text(GtkButton *button, const char *text) {
  GtkLabel *caption = gn4_button_caption(button);
  if (caption) gtk_label_set_text(caption, text);
  else gtk_button_set_label(button, text);
}

static void gn4_icon_button(GtkButton *button, Gn4Options *opts) {
  gboolean tile = !strcmp(opts->icon_position, "top");
  GtkWidget *box = gtk_box_new(tile ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL,
                               tile ? 6 : 12);
  GtkIconTheme *theme = gtk_icon_theme_get_for_display(gtk_widget_get_display(GTK_WIDGET(button)));
  const char *icon = gtk_icon_theme_has_icon(theme, opts->icon_name)
      ? opts->icon_name : "application-x-executable-symbolic";
  GtkWidget *image = gtk_image_new_from_icon_name(icon);
  GtkWidget *caption = gtk_label_new(opts->label);
  gtk_label_set_ellipsize(GTK_LABEL(caption), PANGO_ELLIPSIZE_END);
  gtk_label_set_xalign(GTK_LABEL(caption), tile ? 0.5f : 0.0f);
  if (tile) {
    gtk_label_set_justify(GTK_LABEL(caption), GTK_JUSTIFY_CENTER);
    gtk_label_set_max_width_chars(GTK_LABEL(caption), 9);
    gtk_label_set_wrap(GTK_LABEL(caption), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(caption), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_lines(GTK_LABEL(caption), 2);
  }
  gtk_widget_set_hexpand(caption, TRUE);
  gtk_widget_set_valign(box, GTK_ALIGN_CENTER);
  gtk_box_append(GTK_BOX(box), image);
  gtk_box_append(GTK_BOX(box), caption);
  gtk_button_set_child(button, box);
}

static gboolean gn4_apply_options(Gn4Widget *entry, Gn4Options *opts) {
  GtkWidget *widget = entry->widget;
  GtkWidget *target = entry->signal_widget ? entry->signal_widget : widget;
  int width = -1;
  int height = -1;
  int i;
  PangoAttrList *markup_attributes = NULL;
  char *markup_text = NULL;
  GError *markup_error = NULL;
  GtkInputPurpose purpose = GTK_INPUT_PURPOSE_FREE_FORM;
  if (opts->input_purpose &&
      ((!GTK_IS_ENTRY(target) && !GTK_IS_TEXT_VIEW(target)) ||
       !gn4_input_purpose(opts->input_purpose, &purpose))) return FALSE;
  gboolean masked = purpose == GTK_INPUT_PURPOSE_PASSWORD || purpose == GTK_INPUT_PURPOSE_PIN;
  if (masked && (!GTK_IS_ENTRY(target) || (opts->has_secret && !opts->secret))) return FALSE;

  /* Defense in depth: native callers cannot turn video file options into URI
   * loads. Only the bounded media worker's validated local cache reaches GTK. */
  if (GTK_IS_VIDEO(widget) && opts->text && opts->text[0] &&
      (!g_path_is_absolute(opts->text) || !g_file_test(opts->text, G_FILE_TEST_IS_REGULAR)))
    return FALSE;

  /* Validate markup and chat option target types before mutating widgets.
   * pango_parse_markup does not permit HTML links, scripts or resources. */
  if ((opts->icon_position && (!opts->icon_name || !opts->label ||
       (strcmp(opts->icon_position, "top") && strcmp(opts->icon_position, "start")))) ||
      (opts->icon_name && (!GTK_IS_BUTTON(target) || !opts->icon_name[0] ||
       !g_utf8_validate(opts->icon_name, -1, NULL))) ||
      (opts->has_icon_size && (!GTK_IS_BUTTON(target) ||
       !isfinite(opts->icon_size) || opts->icon_size < 1 || opts->icon_size > 256 ||
       floor(opts->icon_size) != opts->icon_size ||
       (!opts->icon_name && (!gn4_button_image(GTK_BUTTON(target)) ||
        (opts->label && !gn4_button_caption(GTK_BUTTON(target))))))) ||
      (opts->has_max_width && (!G_TYPE_CHECK_INSTANCE_TYPE(widget, gn4_clamp_get_type()) ||
       opts->max_width < 1 || opts->max_width > 16384)) ||
      (opts->has_lens_shortcuts && !GTK_IS_WINDOW(widget)) ||
      (opts->has_selectable && !GTK_IS_LABEL(target)) ||
      (opts->has_max_width_chars && (!GTK_IS_LABEL(target) ||
       opts->max_width_chars < 1 || opts->max_width_chars > 4096)) ||
      (opts->has_change_events && !GTK_IS_ENTRY(target)) ||
      (opts->has_submit_on_enter && !GTK_IS_TEXT_VIEW(target)) ||
      (opts->has_chat_shortcuts && !GTK_IS_WINDOW(widget)) ||
      (opts->has_modal && !GTK_IS_WINDOW(widget)) ||
      (opts->transient_for_class && !GTK_IS_WINDOW(widget)) ||
      (opts->has_secret && !GTK_IS_ENTRY(target)) ||
      ((opts->has_follow_bottom || opts->has_scroll_end || opts->has_scroll_value) &&
       !GTK_IS_SCROLLED_WINDOW(widget)) ||
      (opts->has_scroll_value && !isfinite(opts->scroll_value)) ||
      (opts->clipboard_text && !g_utf8_validate(opts->clipboard_text, -1, NULL)))
    return FALSE;
  if (opts->has_min_children || opts->has_max_children) {
    if (!GTK_IS_FLOW_BOX(target))
      return FALSE;
    int min_children = opts->has_min_children ? opts->min_children :
        (int)gtk_flow_box_get_min_children_per_line(GTK_FLOW_BOX(target));
    int max_children = opts->has_max_children ? opts->max_children :
        (int)gtk_flow_box_get_max_children_per_line(GTK_FLOW_BOX(target));
    if (min_children < 1 || max_children < min_children || max_children > 16)
      return FALSE;
  }
  if (opts->markup &&
      (!GTK_IS_LABEL(target) ||
       !pango_parse_markup(opts->markup, -1, 0, &markup_attributes,
                           &markup_text, NULL, &markup_error))) {
    g_clear_error(&markup_error);
    return FALSE;
  }

  entry->suppress_events = TRUE;

  if (opts->has_max_width) {
    ((Gn4Clamp *)widget)->max_width = opts->max_width;
    gtk_widget_queue_resize(widget);
  }
  if (opts->has_change_events)
    entry->change_events = opts->change_events;

  if ((opts->has_playing || opts->has_orbit_scene || opts->has_orbit_pulse || opts->has_orbit_bpm) &&
      G_TYPE_CHECK_INSTANCE_TYPE(widget, gn4_orbit_get_type())) {
    Gn4Orbit *orbit = (Gn4Orbit *)widget;
    if (opts->has_orbit_bpm)
      orbit->bpm = CLAMP(opts->orbit_bpm, 20., 400.);
    if (opts->has_playing && orbit->playing != opts->playing) {
      orbit->playing = opts->playing;
      gn4_orbit_sync(orbit);
    }
    if (opts->has_orbit_scene)
      gn4_orbit_set_scene(orbit, (int)opts->orbit_scene);
    if (opts->has_orbit_pulse)
      gn4_orbit_pulse(orbit, opts->orbit_pulse);
  }
  if (opts->has_viewport) {
    entry->viewport_events = opts->viewport;
    entry->viewport_reported = FALSE;
  }
  if ((entry->viewport_events || GTK_IS_VIDEO(widget)) && !entry->viewport_timer)
    entry->viewport_timer = g_timeout_add(100, gn4_viewport_tick, entry);
  if (GTK_IS_VIDEO(widget)) {
    gboolean unmuting = opts->has_muted && entry->video_muted && !opts->muted;
    if (opts->has_muted) entry->video_muted = opts->muted;
    if (opts->has_loop) entry->video_loop = opts->loop;
    gtk_video_set_autoplay(GTK_VIDEO(widget), FALSE);
    gtk_video_set_loop(GTK_VIDEO(widget), entry->video_loop);
    if (opts->text) gn4_video_file(entry, opts->text);
    if (entry->video_stream) {
      gtk_media_stream_set_muted(entry->video_stream, entry->video_muted);
      if (unmuting) gn4_video_restore_volume(entry);
      gtk_media_stream_set_loop(entry->video_stream, entry->video_loop);
    }
    if (opts->has_playing) {
      entry->video_playing = opts->playing;
      if (opts->playing) gn4_video_exclusive(entry);
    }
    gn4_viewport_tick(entry);
  }

#ifdef HAVE_LIBSHUMATE
  if (SHUMATE_IS_SIMPLE_MAP(target)) {
    ShumateViewport *viewport =
        shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(target));

    if (opts->source_id && !gn4_map_set_source(target, opts->source_id)) {
      entry->suppress_events = FALSE;
      return FALSE;
    }

    if (opts->has_latitude || opts->has_longitude) {
      double latitude = opts->has_latitude
                            ? opts->latitude
                            : shumate_location_get_latitude(SHUMATE_LOCATION(viewport));
      double longitude = opts->has_longitude
                             ? opts->longitude
                             : shumate_location_get_longitude(SHUMATE_LOCATION(viewport));
      shumate_location_set_location(SHUMATE_LOCATION(viewport), latitude, longitude);
    }
    if (opts->has_zoom_level)
      shumate_viewport_set_zoom_level(viewport, opts->zoom_level);
    if (opts->has_show_zoom_buttons)
      shumate_simple_map_set_show_zoom_buttons(SHUMATE_SIMPLE_MAP(target),
                                               opts->show_zoom_buttons);
  }
#endif

  if (opts->has_pointer_events)
    gn4_pointer_events(entry, opts->pointer_events);
  if (opts->icon_position) {
    gn4_icon_button(GTK_BUTTON(target), opts);
  } else if (opts->label) {
    if (GTK_IS_BUTTON(target))
      gn4_button_set_text(GTK_BUTTON(target), opts->label);
    else if (GTK_IS_LABEL(target)) {
      gtk_label_set_text(GTK_LABEL(target), opts->label);
      gtk_label_set_attributes(GTK_LABEL(target), NULL);
    }
  }
  if (opts->icon_name && !opts->icon_position &&
      g_strcmp0(gtk_button_get_icon_name(GTK_BUTTON(target)), opts->icon_name) != 0)
    gtk_button_set_icon_name(GTK_BUTTON(target), opts->icon_name);
  if (opts->has_icon_size)
    gtk_image_set_pixel_size(GTK_IMAGE(gn4_button_image(GTK_BUTTON(target))),
                             (int)opts->icon_size);
  /* Mask before any text/change notification. A keyboard mode change must
   * never unmask an already protected entry. */
  if (opts->has_secret || opts->input_purpose) {
    g_object_set_data(G_OBJECT(target), "erm-symbols",
        !g_strcmp0(opts->input_purpose, "symbols") ? GINT_TO_POINTER(1) : NULL);
    if (GTK_IS_ENTRY(target)) {
      gboolean secret = masked || (opts->has_secret ? opts->secret :
                                   !gtk_entry_get_visibility(GTK_ENTRY(target)));
      if (secret) {
        GtkInputHints hints = gtk_entry_get_input_hints(GTK_ENTRY(target));
        gtk_entry_set_input_hints(GTK_ENTRY(target), hints | GTK_INPUT_HINT_PRIVATE |
                                  GTK_INPUT_HINT_NO_SPELLCHECK | GTK_INPUT_HINT_NO_EMOJI);
      }
      gtk_entry_set_visibility(GTK_ENTRY(target), !secret);
      if (secret) purpose = (purpose == GTK_INPUT_PURPOSE_DIGITS ||
                             purpose == GTK_INPUT_PURPOSE_NUMBER ||
                             purpose == GTK_INPUT_PURPOSE_PIN)
          ? GTK_INPUT_PURPOSE_PIN : GTK_INPUT_PURPOSE_PASSWORD;
      gtk_entry_set_input_purpose(GTK_ENTRY(target), purpose);
    } else {
      gtk_text_view_set_input_purpose(GTK_TEXT_VIEW(target), purpose);
    }
    erm_vk_reset(target);
  }
  if (opts->text) {
    if (GTK_IS_LABEL(target)) {
      gtk_label_set_text(GTK_LABEL(target), opts->text);
      gtk_label_set_attributes(GTK_LABEL(target), NULL);
    } else if (GTK_IS_EDITABLE(target))
      gtk_editable_set_text(GTK_EDITABLE(target), opts->text);
    else if (GTK_IS_TEXT_VIEW(target))
      gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(target)),
                               opts->text, -1);
    else if (GTK_IS_PICTURE(target))
      gtk_picture_set_filename(GTK_PICTURE(target),
                               opts->text[0] ? opts->text : NULL);
  }
  if (opts->has_reveal_start && GTK_IS_TEXT_VIEW(target)) {
    GtkTextView *view = GTK_TEXT_VIEW(target);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(view);
    GtkTextIter start, end;
    gtk_text_buffer_get_iter_at_offset(buffer, &start, (int)opts->reveal_start);
    gtk_text_buffer_get_iter_at_offset(buffer, &end, (int)opts->reveal_end);
    gtk_text_buffer_select_range(buffer, &start, &end);
    /* A mark survives deferred layout after replacing a large page. */
    gtk_text_view_scroll_to_mark(view, gtk_text_buffer_get_insert(buffer),
                                 0.0, TRUE, 0.0, 0.5);
  }
  if (opts->markup) {
    gtk_label_set_text(GTK_LABEL(target), markup_text);
    gtk_label_set_attributes(GTK_LABEL(target), markup_attributes);
    pango_attr_list_unref(markup_attributes);
    g_free(markup_text);
  }
  if (opts->has_selectable)
    gtk_label_set_selectable(GTK_LABEL(target), opts->selectable);
  if (opts->has_submit_on_enter) {
    entry->submit_on_enter = opts->submit_on_enter;
    g_object_set_data(G_OBJECT(target), "erm-submit", opts->submit_on_enter ? entry : NULL);
    gn4_chat_install_keys(entry);
    erm_vk_reset(target);
  }
  if (opts->has_lens_shortcuts) {
    entry->lens_shortcuts = opts->lens_shortcuts;
    gn4_chat_install_keys(entry);
  }
  if (opts->has_chat_shortcuts) {
    entry->chat_shortcuts = opts->chat_shortcuts;
    gn4_chat_install_keys(entry);
  }
  if (opts->has_follow_bottom || opts->has_scroll_end || opts->has_scroll_value) {
    gn4_chat_install_scroll(entry);
    if (opts->has_follow_bottom) {
      entry->follow_bottom = opts->follow_bottom;
      entry->chat_bottom_pinned = gn4_chat_near_bottom(entry->chat_adjustment);
    }
    if (opts->has_scroll_end && opts->scroll_end) {
      entry->chat_scroll_restore = FALSE;
      entry->chat_scroll_force = TRUE;
      entry->chat_bottom_pinned = TRUE;
      gn4_chat_queue_scroll(entry);
    }
    if (opts->has_scroll_value) {
      entry->chat_scroll_restore = TRUE;
      entry->chat_scroll_value = opts->scroll_value;
      entry->chat_scroll_force = FALSE;
      gn4_chat_queue_scroll(entry);
    }
  }
  if (opts->clipboard_text)
    gdk_clipboard_set_text(gtk_widget_get_clipboard(widget), opts->clipboard_text);
  if (opts->title && GTK_IS_WINDOW(widget))
    gtk_window_set_title(GTK_WINDOW(widget), opts->title);
  if (GTK_IS_WINDOW(widget) &&
      (opts->wm_class || opts->wm_instance || opts->window_role))
    gn4_apply_window_identity(entry, opts);
  if (GTK_IS_WINDOW(widget) && opts->transient_for_class) {
    gboolean found_parent = FALSE;
    GHashTableIter iter;
    gpointer key, value;
    g_hash_table_iter_init(&iter, entry->state->widgets);
    while (g_hash_table_iter_next(&iter, &key, &value)) {
      Gn4Widget *other = value;
      if (other != entry && !other->destroying && GTK_IS_WINDOW(other->widget) &&
          gtk_widget_has_css_class(other->widget, opts->transient_for_class)) {
        gtk_window_set_transient_for(GTK_WINDOW(widget), GTK_WINDOW(other->widget));
        found_parent = TRUE;
        break;
      }
    }
    if (!found_parent)
      return FALSE;
  }
  if (GTK_IS_WINDOW(widget) && opts->has_modal)
    gtk_window_set_modal(GTK_WINDOW(widget), opts->modal);
  if (opts->tooltip)
    gtk_widget_set_tooltip_text(widget, opts->tooltip);
  /* Apply explicit accessibility properties after updating the button
   * content and tooltip so the action name and hint follow the icon. */
  if (opts->accessible_label)
    gtk_accessible_update_property(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_PROPERTY_LABEL,
                                   opts->accessible_label, -1);
  if (opts->accessible_description)
    gtk_accessible_update_property(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION,
                                   opts->accessible_description, -1);
  if (opts->placeholder && GTK_IS_ENTRY(target))
    gtk_entry_set_placeholder_text(GTK_ENTRY(target), opts->placeholder);
  if (opts->has_editable) {
    if (GTK_IS_TEXT_VIEW(target))
      gtk_text_view_set_editable(GTK_TEXT_VIEW(target), opts->editable);
    else if (GTK_IS_EDITABLE(target))
      gtk_editable_set_editable(GTK_EDITABLE(target), opts->editable);
  }
  if ((opts->hscroll || opts->vscroll) && GTK_IS_SCROLLED_WINDOW(widget)) {
    GtkPolicyType horizontal, vertical;
    gtk_scrolled_window_get_policy(GTK_SCROLLED_WINDOW(widget),
                                   &horizontal, &vertical);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(widget),
        opts->hscroll ? gn4_scroll_policy(opts->hscroll) : horizontal,
        opts->vscroll ? gn4_scroll_policy(opts->vscroll) : vertical);
  }
  if (opts->has_scroll_y && GTK_IS_SCROLLED_WINDOW(widget))
    gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget)),
                             opts->scroll_y);
  if (opts->classes) {
    gtk_widget_set_css_classes(widget, NULL);
    gn4_apply_css_classes(widget, opts->classes);
    if (target != widget) {
      gtk_widget_set_css_classes(target, NULL);
      gn4_apply_css_classes(target, opts->classes);
    }
  }
  if (opts->remove_class) {
    char **classes = g_strsplit_set(opts->remove_class, " \t\r\n", -1);
    for (int n = 0; classes[n]; n++) if (classes[n][0]) {
      gtk_widget_remove_css_class(widget, classes[n]);
      if (target != widget) gtk_widget_remove_css_class(target, classes[n]);
    }
    g_strfreev(classes);
  }
  if (opts->css_class) {
    gn4_apply_css_classes(widget, opts->css_class);
    if (target != widget)
      gn4_apply_css_classes(target, opts->css_class);
  }
  if (opts->align) {
    GtkAlign halign = gn4_align(opts->align);
    gtk_widget_set_halign(widget, halign);
    if (GTK_IS_LABEL(target))
      gtk_label_set_xalign(GTK_LABEL(target),
                           halign == GTK_ALIGN_END
                               ? 1.0f
                               : (halign == GTK_ALIGN_CENTER ? 0.5f : 0.0f));
  }
  if (opts->valign)
    gtk_widget_set_valign(widget, gn4_align(opts->valign));
  if (opts->orientation && GTK_IS_ORIENTABLE(target))
    gtk_orientable_set_orientation(GTK_ORIENTABLE(target),
                                   gn4_orientation(opts->orientation));
  if (opts->has_spacing && GTK_IS_BOX(target))
    gtk_box_set_spacing(GTK_BOX(target), opts->spacing);
  if (opts->has_homogeneous && GTK_IS_BOX(target))
    gtk_box_set_homogeneous(GTK_BOX(target), opts->homogeneous);
  if (GTK_IS_FLOW_BOX(target)) {
    GtkFlowBox *flow = GTK_FLOW_BOX(target);
    if (opts->has_spacing) {
      gtk_flow_box_set_row_spacing(flow, MAX(0, opts->spacing));
      gtk_flow_box_set_column_spacing(flow, MAX(0, opts->spacing));
    }
    if (opts->has_homogeneous)
      gtk_flow_box_set_homogeneous(flow, opts->homogeneous);
    if (opts->has_min_children)
      gtk_flow_box_set_min_children_per_line(flow, opts->min_children);
    if (opts->has_max_children)
      gtk_flow_box_set_max_children_per_line(flow, opts->max_children);
  }
  if (opts->has_wrap) {
    if (GTK_IS_LABEL(target)) {
      gtk_label_set_wrap(GTK_LABEL(target), opts->wrap);
      /* Long URLs and identifiers must not force transcript width beyond
       * its viewport. Match the editor's word/character wrapping policy. */
      gtk_label_set_wrap_mode(GTK_LABEL(target), PANGO_WRAP_WORD_CHAR);
    } else if (GTK_IS_TEXT_VIEW(target))
      gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(target),
          opts->wrap ? GTK_WRAP_WORD_CHAR : GTK_WRAP_NONE);
  }
  if (opts->has_max_width_chars)
    gtk_label_set_max_width_chars(GTK_LABEL(target), opts->max_width_chars);
  if (opts->has_width_chars) {
    if (GTK_IS_LABEL(target))
      gtk_label_set_width_chars(GTK_LABEL(target), opts->width_chars);
    else if (GTK_IS_ENTRY(target))
      gtk_editable_set_width_chars(GTK_EDITABLE(target), opts->width_chars);
  }
  if (opts->has_expand) {
    gtk_widget_set_hexpand(widget, opts->expand);
    gtk_widget_set_vexpand(widget, opts->expand);
  }
  if (opts->has_hexpand)
    gtk_widget_set_hexpand(widget, opts->hexpand);
  if (opts->has_vexpand)
    gtk_widget_set_vexpand(widget, opts->vexpand);
  if (opts->has_margin) {
    gtk_widget_set_margin_start(widget, opts->margin);
    gtk_widget_set_margin_end(widget, opts->margin);
    gtk_widget_set_margin_top(widget, opts->margin);
    gtk_widget_set_margin_bottom(widget, opts->margin);
  }
  if (opts->has_min_width)
    width = opts->min_width;
  else if (opts->has_width)
    width = opts->width;
  if (opts->has_min_height)
    height = opts->min_height;
  else if (opts->has_height)
    height = opts->height;
  if (width >= 0 || height >= 0)
    gtk_widget_set_size_request(widget, width, height);
  if (GTK_IS_WINDOW(widget) && (opts->has_width || opts->has_height))
    gtk_window_set_default_size(GTK_WINDOW(widget),
                                opts->has_width ? opts->width : -1,
                                opts->has_height ? opts->height : -1);

  if (GTK_IS_RANGE(target)) {
    GtkAdjustment *adjustment = gtk_range_get_adjustment(GTK_RANGE(target));
    double lower = opts->has_min ? opts->min : gtk_adjustment_get_lower(adjustment);
    double upper = opts->has_max ? opts->max : gtk_adjustment_get_upper(adjustment);
    double step = opts->has_step ? opts->step : gtk_adjustment_get_step_increment(adjustment);
    gtk_range_set_range(GTK_RANGE(target), lower, upper);
    gtk_range_set_increments(GTK_RANGE(target), step, step * 10.0);
    if (opts->has_value)
      gtk_range_set_value(GTK_RANGE(target), opts->value);
    if (opts->has_draw_value && GTK_IS_SCALE(target))
      gtk_scale_set_draw_value(GTK_SCALE(target), opts->draw_value);
  }

  if (GTK_IS_LIST_BOX(target)) {
    GtkListBox *list = GTK_LIST_BOX(target);
    int previous_selected = gn4_list_selected_index(list);

    if (opts->has_items) {
      gn4_list_clear(list);
      for (i = 0; i < opts->item_count; i++)
        gn4_list_append(list, opts->items[i]);
    }
    if (opts->add)
      gn4_list_append(list, opts->add);
    if (opts->selection) {
      GtkSelectionMode mode = GTK_SELECTION_SINGLE;
      if (strcmp(opts->selection, "none") == 0)
        mode = GTK_SELECTION_NONE;
      else if (strcmp(opts->selection, "multiple") == 0)
        mode = GTK_SELECTION_MULTIPLE;
      gtk_list_box_set_selection_mode(list, mode);
    }

    /*
     * selected_index is playback/UI state, while selection configures the
     * GtkSelectionMode. Keep these concepts separate. Programmatic selection
     * happens while suppress_events is true, so moving the highlight cannot be
     * mistaken for user intent.
     *
     * If the caller replaces items without specifying selected_index, preserve
     * the previous native index where possible. Callers that know the logical
     * current item should send both items and selected_index atomically.
     */
    if (opts->has_selected_index)
      gn4_list_select_index(list, opts->selected_index);
    else if (opts->has_items)
      gn4_list_select_index(list, previous_selected);
  }

  if (opts->has_enabled)
    gtk_widget_set_sensitive(widget, opts->enabled);
  if (opts->has_shown) {
    gtk_widget_set_visible(widget, opts->shown);
    /* FlowBox creates an intermediate child; hiding its logical child must
     * also remove that tile from layout rather than leave an empty cell. */
    GtkWidget *parent = gtk_widget_get_parent(widget);
    if (parent && GTK_IS_FLOW_BOX_CHILD(parent))
      gtk_widget_set_visible(parent, opts->shown);
    if (opts->shown && GTK_IS_WINDOW(widget)) {
      gn4_apply_window_identity(entry, opts);
      gtk_window_present(GTK_WINDOW(widget));
    }
  }
  if (opts->has_focus && opts->focus)
    gtk_widget_grab_focus(target);

  entry->suppress_events = FALSE;
  return TRUE;
}

static gboolean gn4_attach_widget(Gn4State *st, Gn4Widget *entry) {
  Gn4Widget *parent;
  if (entry->parent_id == 0)
    return GTK_IS_WINDOW(entry->widget);
  parent = gn4_widget_lookup(st, entry->parent_id);
  if (!parent)
    return FALSE;
  if (GTK_IS_WINDOW(parent->widget)) {
    if (gtk_window_get_child(GTK_WINDOW(parent->widget)) != NULL)
      return FALSE;
    GtkWindow *win = GTK_WINDOW(parent->widget);
    gtk_window_set_child(win, erm_vk_wrap(win, entry->widget, FALSE, gn4_keyboard_submit));
    return TRUE;
  }
  if (GN4_IS_MOTION(parent->widget))
    return gn4_motion_child(parent->widget, entry->widget);
  if (GTK_IS_BOX(parent->signal_widget)) {
    gtk_box_append(GTK_BOX(parent->signal_widget), entry->widget);
    return TRUE;
  }
  if (GTK_IS_FLOW_BOX(parent->signal_widget)) {
    gtk_flow_box_insert(GTK_FLOW_BOX(parent->signal_widget), entry->widget, -1);
    /* Focus belongs to the actual controls inside the tile. */
    GtkWidget *wrapper = gtk_widget_get_parent(entry->widget);
    if (wrapper && GTK_IS_FLOW_BOX_CHILD(wrapper))
      gtk_widget_set_focusable(wrapper, FALSE);
    return TRUE;
  }
  return FALSE;
}

static Gn4Widget *gn4_create_widget(Gn4State *st, long id, const char *type,
                                    long parent_id, Gn4Options *opts) {
  Gn4Widget *entry;
  GtkWidget *widget = NULL;
  GtkWidget *signal_widget = NULL;

  if (gn4_widget_lookup(st, id))
    return NULL;

  if (strcmp(type, "window") == 0) {
    widget = gtk_application_window_new(st->app);
    signal_widget = widget;
  } else if (strcmp(type, "box") == 0) {
    GtkOrientation orientation = gn4_orientation(opts->orientation);
    int spacing = opts->has_spacing ? opts->spacing : 0;
    widget = opts->orbit_field
        ? g_object_new(gn4_orbit_get_type(), "orientation", orientation, "spacing", spacing, NULL)
        : gtk_box_new(orientation, spacing);
    signal_widget = widget;
    if (opts->has_max_width && !opts->orbit_field)
      widget = gn4_clamp_new(signal_widget, opts->max_width);
  } else if (strcmp(type, "flow_box") == 0) {
    widget = gtk_flow_box_new();
    gtk_flow_box_set_selection_mode(GTK_FLOW_BOX(widget), GTK_SELECTION_NONE);
    gtk_flow_box_set_min_children_per_line(GTK_FLOW_BOX(widget), 1);
    gtk_flow_box_set_max_children_per_line(GTK_FLOW_BOX(widget), 6);
    signal_widget = widget;
  } else if (strcmp(type, "motion") == 0 || strcmp(type, "voice_meter") == 0) {
    widget = gn4_motion_new(strcmp(type, "voice_meter") == 0);
    signal_widget = widget;
  } else if (strcmp(type, "button") == 0) {
    widget = gtk_button_new_with_label(opts->label ? opts->label : "");
    signal_widget = widget;
  } else if (strcmp(type, "label") == 0) {
    widget = gtk_label_new(opts->text ? opts->text :
                                       (opts->label ? opts->label : ""));
    signal_widget = widget;
  } else if (strcmp(type, "entry") == 0) {
    widget = gtk_entry_new();
    signal_widget = widget;
  } else if (strcmp(type, "text_view") == 0) {
    widget = gtk_text_view_new();
    signal_widget = widget;
  } else if (strcmp(type, "list_view") == 0) {
    GtkWidget *list = gtk_list_box_new();
    widget = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(widget),
                                   GTK_POLICY_AUTOMATIC,
                                   GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(widget), list);
    signal_widget = list;
  } else if (strcmp(type, "scrolled_box") == 0) {
    GtkWidget *box = gtk_box_new(gn4_orientation(opts->orientation),
                                 opts->has_spacing ? opts->spacing : 0);
    widget = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(widget),
                                   GTK_POLICY_NEVER,
                                   GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(widget), box);
    /* Children attach to the inner box while sizing/margins apply to the
       outer scrolled window. */
    signal_widget = box;
  } else if (strcmp(type, "picture") == 0) {
    widget = gtk_picture_new();
    gtk_picture_set_can_shrink(GTK_PICTURE(widget), TRUE);
    signal_widget = widget;
  } else if (strcmp(type, "video") == 0) {
    widget = gtk_video_new();
    gtk_video_set_autoplay(GTK_VIDEO(widget), FALSE);
    signal_widget = widget;
  } else if (strcmp(type, "scale") == 0) {
    GtkOrientation scale_orientation = opts->orientation
                                           ? gn4_orientation(opts->orientation)
                                           : GTK_ORIENTATION_HORIZONTAL;
    widget = gtk_scale_new_with_range(scale_orientation,
                                      opts->has_min ? opts->min : 0.0,
                                      opts->has_max ? opts->max : 100.0,
                                      opts->has_step ? opts->step : 1.0);
    signal_widget = widget;
#ifdef HAVE_LIBSHUMATE
  } else if (strcmp(type, "map") == 0) {
    widget = GTK_WIDGET(shumate_simple_map_new());
    signal_widget = widget;
    if (!widget || !gn4_map_set_source(widget, SHUMATE_MAP_SOURCE_OSM_MAPNIK)) {
      if (widget) {
        g_object_ref_sink(widget);
        g_object_unref(widget);
      }
      return NULL;
    }
#endif
  } else {
    return NULL;
  }

  /* Keep every widget alive independently of its parent. GTK containers own
   * their children, so without this registry reference removing or destroying
   * a parent can leave entry->widget as a dangling pointer. */
  g_object_ref_sink(widget);

  entry = g_new0(Gn4Widget, 1);
  entry->id = id;
  entry->parent_id = parent_id;
  entry->type = g_strdup(type);
  entry->widget = widget;
  entry->signal_widget = signal_widget;
  entry->aux_signal_object = NULL;
  entry->state = st;
  entry->suppress_events = TRUE;
  entry->destroying = FALSE;
  entry->video_muted = TRUE;
  entry->video_volume = 1.0;

  g_hash_table_insert(st->widgets, GINT_TO_POINTER((gint)id), entry);
  if (!gn4_attach_widget(st, entry)) {
    /* Removing the entry releases the registry-owned reference. */
    g_hash_table_remove(st->widgets, GINT_TO_POINTER((gint)id));
    return NULL;
  }

  if (GN4_IS_MOTION(widget))
    g_signal_connect(widget, "motion-finished", G_CALLBACK(gn4_motion_finished), entry);
  if (GTK_IS_BUTTON(signal_widget))
    g_signal_connect(signal_widget, "clicked", G_CALLBACK(gn4_on_button_clicked),
                     entry);
  else if (GTK_IS_ENTRY(signal_widget)) {
    g_signal_connect(signal_widget, "activate", G_CALLBACK(gn4_on_entry_activate),
                     entry);
    g_signal_connect(signal_widget, "changed", G_CALLBACK(gn4_on_entry_changed),
                     entry);
  }
  else if (GTK_IS_RANGE(signal_widget))
    g_signal_connect(signal_widget, "value-changed",
                     G_CALLBACK(gn4_on_scale_changed), entry);
  else if (GTK_IS_LIST_BOX(signal_widget))
    g_signal_connect(signal_widget, "row-selected",
                     G_CALLBACK(gn4_on_list_selected), entry);
#ifdef HAVE_LIBSHUMATE
  else if (SHUMATE_IS_SIMPLE_MAP(signal_widget)) {
    ShumateViewport *viewport =
        shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(signal_widget));
    entry->aux_signal_object = G_OBJECT(viewport);
    g_signal_connect(viewport, "notify::latitude",
                     G_CALLBACK(gn4_on_map_viewport_notify), entry);
    g_signal_connect(viewport, "notify::longitude",
                     G_CALLBACK(gn4_on_map_viewport_notify), entry);
    g_signal_connect(viewport, "notify::zoom-level",
                     G_CALLBACK(gn4_on_map_viewport_notify), entry);
  }
#endif
  if (GTK_IS_VIDEO(widget))
    g_signal_connect(widget, "unmap", G_CALLBACK(gn4_on_video_unmap), entry);
  if (GTK_IS_WINDOW(widget))
    g_signal_connect(widget, "close-request", G_CALLBACK(gn4_on_window_close),
                     entry);

  if (!gn4_apply_options(entry, opts)) {
    gn4_destroy_widget(st, id);
    return NULL;
  }
  gn4_voice_notes_keys(entry);
  if (GTK_IS_ENTRY(signal_widget) || GTK_IS_TEXT_VIEW(signal_widget))
    erm_vk_watch(signal_widget);
  return entry;
}

static gboolean gn4_detach_widget(Gn4State *st, Gn4Widget *entry) {
  GtkWidget *widget;
  GtkWidget *parent_widget;
  Gn4Widget *logical_parent;

  if (!st || !entry || !entry->widget)
    return FALSE;

  widget = entry->widget;
  parent_widget = gtk_widget_get_parent(widget);
  if (!parent_widget)
    return TRUE;

  /* GtkFlowBox transparently wraps arbitrary children in GtkFlowBoxChild.
   * Remove the wrapper through FlowBox's public API; the registry continues
   * holding the logical widget until its normal teardown below. */
  if (GTK_IS_FLOW_BOX_CHILD(parent_widget)) {
    GtkWidget *flow = gtk_widget_get_parent(parent_widget);
    if (flow && GTK_IS_FLOW_BOX(flow)) {
      gtk_flow_box_remove(GTK_FLOW_BOX(flow), parent_widget);
      return TRUE;
    }
  }

  logical_parent = gn4_widget_lookup(st, entry->parent_id);
  if (logical_parent && GTK_IS_WINDOW(logical_parent->widget)) {
    ErmKeyboard *kb = erm_vk_for(widget);
    if (kb && kb->body == widget) {
      gtk_window_set_child(GTK_WINDOW(logical_parent->widget), NULL);
      return TRUE;
    }
  }
  if (logical_parent) {
    GtkWidget *expected_parent = logical_parent->signal_widget
                                     ? logical_parent->signal_widget
                                     : logical_parent->widget;
    if (expected_parent != parent_widget) {
      fprintf(stderr,
              "gtknode4: widget %ld parent mismatch: logical=%ld native=%s\n",
              entry->id, entry->parent_id,
              G_OBJECT_TYPE_NAME(parent_widget));
    }
  }

  /* GTK4 requires applications to use the owning container's public removal
   * API. gtk_widget_unparent() is reserved for GtkWidget implementations and
   * bypasses container bookkeeping. */
  if (GTK_IS_WINDOW(parent_widget)) {
    GtkWidget *child = gtk_window_get_child(GTK_WINDOW(parent_widget));
    if (child == widget) {
      gtk_window_set_child(GTK_WINDOW(parent_widget), NULL);
      return TRUE;
    }
  } else if (GN4_IS_MOTION(parent_widget)) {
    return gn4_motion_child(parent_widget, NULL);
  } else if (GTK_IS_BOX(parent_widget)) {
    gtk_box_remove(GTK_BOX(parent_widget), widget);
    return TRUE;
  } else if (GTK_IS_SCROLLED_WINDOW(parent_widget)) {
    GtkWidget *child =
        gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(parent_widget));
    if (child == widget) {
      gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(parent_widget), NULL);
      return TRUE;
    }
  } else if (GTK_IS_LIST_BOX(parent_widget)) {
    gtk_list_box_remove(GTK_LIST_BOX(parent_widget), widget);
    return TRUE;
  } else if (GTK_IS_GRID(parent_widget)) {
    gtk_grid_remove(GTK_GRID(parent_widget), widget);
    return TRUE;
  } else if (GTK_IS_STACK(parent_widget)) {
    gtk_stack_remove(GTK_STACK(parent_widget), widget);
    return TRUE;
  }

  fprintf(stderr,
          "gtknode4: cannot safely detach widget %ld (%s) from parent %s; "
          "leaving removal to the parent lifecycle\n",
          entry->id, entry->type ? entry->type : "unknown",
          G_OBJECT_TYPE_NAME(parent_widget));
  return FALSE;
}

static void gn4_destroy_widget(Gn4State *st, long id) {
  Gn4Widget *entry = gn4_widget_lookup(st, id);
  GHashTableIter iter;
  gpointer key;
  gpointer value;
  GArray *children;
  guint i;

  if (!entry || entry->destroying)
    return;

  entry->destroying = TRUE;
  entry->suppress_events = TRUE;

  /* Destroy the logical subtree from the leaves upward. Keeping one registry
   * reference per widget makes every pointer valid throughout this walk. */
  children = g_array_new(FALSE, FALSE, sizeof(long));
  g_hash_table_iter_init(&iter, st->widgets);
  while (g_hash_table_iter_next(&iter, &key, &value)) {
    Gn4Widget *candidate = value;
    if (candidate->parent_id == id)
      g_array_append_val(children, candidate->id);
  }
  for (i = 0; i < children->len; i++)
    gn4_destroy_widget(st, g_array_index(children, long, i));
  g_array_free(children, TRUE);

  entry = gn4_widget_lookup(st, id);
  if (!entry)
    return;

  gn4_disconnect_widget_signals(entry);

  if (GTK_IS_WINDOW(entry->widget)) {
    if (!gtk_widget_in_destruction(entry->widget))
      gtk_window_destroy(GTK_WINDOW(entry->widget));
  } else if (!gtk_widget_in_destruction(entry->widget)) {
    (void)gn4_detach_widget(st, entry);
  }

  /* The hash-table value destructor drops the registry-owned reference. */
  g_hash_table_remove(st->widgets, GINT_TO_POINTER((gint)id));
}

static gboolean gn4_decode_parent(const char *buf, int *idx, long *parent_id) {
  int type = 0;
  int size = 0;
  char atom[1024];
  if (ei_get_type(buf, idx, &type, &size) < 0)
    return FALSE;
  if (type == ERL_ATOM_EXT || type == ERL_SMALL_ATOM_EXT ||
      type == ERL_ATOM_UTF8_EXT || type == ERL_SMALL_ATOM_UTF8_EXT) {
    if (ei_decode_atom(buf, idx, atom) < 0 || strcmp(atom, "root") != 0)
      return FALSE;
    *parent_id = 0;
    return TRUE;
  }
  return ei_decode_long(buf, idx, parent_id) == 0;
}

static void gn4_handle_read(Gn4State *st, const erlang_ref *ref,
                            Gn4Widget *entry, const char *key) {
  GtkWidget *widget = entry->widget;
  GtkWidget *target = entry->signal_widget ? entry->signal_widget : widget;
  if (strcmp(key, "icon_name") == 0 && GTK_IS_BUTTON(target)) {
    GtkWidget *image = gn4_button_image(GTK_BUTTON(target));
    gn4_send_reply_ok_binary(st, ref, image ? gtk_image_get_icon_name(GTK_IMAGE(image)) : NULL);
  } else if (strcmp(key, "icon_size") == 0 && GTK_IS_BUTTON(target) &&
             gn4_button_image(GTK_BUTTON(target))) {
    gn4_send_reply_ok_long(st, ref, gtk_image_get_pixel_size(
        GTK_IMAGE(gn4_button_image(GTK_BUTTON(target)))));
  } else if (strcmp(key, "tooltip") == 0) {
    gn4_send_reply_ok_binary(st, ref, gtk_widget_get_tooltip_text(widget));
  } else if (strcmp(key, "max_width") == 0 &&
             G_TYPE_CHECK_INSTANCE_TYPE(widget, gn4_clamp_get_type())) {
    gn4_send_reply_ok_long(st, ref, ((Gn4Clamp *)widget)->max_width);
  } else if (strcmp(key, "lens_shortcuts") == 0 && GTK_IS_WINDOW(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->lens_shortcuts);
  } else if (strcmp(key, "allocated_height") == 0) {
    gn4_send_reply_ok_long(st, ref, gtk_widget_get_height(widget));
  } else if (strcmp(key, "allocated_width") == 0) {
    gn4_send_reply_ok_long(st, ref, gtk_widget_get_width(widget));
  } else if (strcmp(key, "viewport") == 0) {
    gboolean mapped;
    double fraction = gn4_viewport_fraction(entry, &mapped);
    ei_x_buff reply;
    ei_x_new_with_version(&reply);
    ei_x_encode_tuple_header(&reply, 4);
    ei_x_encode_atom(&reply, "gtknode4");
    ei_x_encode_atom(&reply, "reply");
    ei_x_encode_ref(&reply, (erlang_ref *)ref);
    ei_x_encode_tuple_header(&reply, 2);
    ei_x_encode_atom(&reply, "ok");
    ei_x_encode_map_header(&reply, 2);
    gn4_encode_viewport(&reply, fraction, mapped);
    ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff, reply.index);
    ei_x_free(&reply);
  } else if (strcmp(key, "video_audio") == 0 && GTK_IS_VIDEO(widget)) {
    ei_x_buff reply;
    ei_x_new_with_version(&reply);
    ei_x_encode_tuple_header(&reply, 4);
    ei_x_encode_atom(&reply, "gtknode4");
    ei_x_encode_atom(&reply, "reply");
    ei_x_encode_ref(&reply, (erlang_ref *)ref);
    ei_x_encode_tuple_header(&reply, 2);
    ei_x_encode_atom(&reply, "ok");
    gn4_encode_video_audio(&reply, entry);
    ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, reply.buff, reply.index);
    ei_x_free(&reply);
  } else if (strcmp(key, "video_source") == 0 && GTK_IS_VIDEO(widget)) {
    gn4_send_reply_ok_long(st, ref, entry->video_source);
  } else if (strcmp(key, "playing") == 0 && GTK_IS_VIDEO(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->video_stream &&
        gtk_media_stream_get_playing(entry->video_stream));
  } else if (strcmp(key, "muted") == 0 && GTK_IS_VIDEO(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->video_muted);
  } else if (strcmp(key, "loop") == 0 && GTK_IS_VIDEO(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->video_loop);
  } else if (GTK_IS_SCROLLED_WINDOW(widget) &&
             (strcmp(key, "scroll_y") == 0 || strcmp(key, "scroll_max") == 0 ||
              strcmp(key, "viewport_height") == 0)) {
    GtkAdjustment *adjustment = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget));
    double value = gtk_adjustment_get_value(adjustment);
    if (strcmp(key, "scroll_max") == 0)
      value = MAX(0, gtk_adjustment_get_upper(adjustment) - gtk_adjustment_get_page_size(adjustment));
    else if (strcmp(key, "viewport_height") == 0)
      value = gtk_adjustment_get_page_size(adjustment);
    gn4_send_reply_ok_double(st, ref, value);
  } else if (strcmp(key, "selected_text") == 0 && GTK_IS_TEXT_VIEW(target)) {
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(target));
    GtkTextIter start, end;
    char *selected = gtk_text_buffer_get_selection_bounds(buffer, &start, &end)
        ? gtk_text_buffer_get_text(buffer, &start, &end, TRUE) : NULL;
    gn4_send_reply_ok_binary(st, ref, selected ? selected : "");
    g_free(selected);
  } else if (strcmp(key, "text") == 0) {
    if (GTK_IS_EDITABLE(target))
      gn4_send_reply_ok_binary(st, ref,
                               gtk_editable_get_text(GTK_EDITABLE(target)));
    else if (GTK_IS_LABEL(target))
      gn4_send_reply_ok_binary(st, ref,
                               gtk_label_get_text(GTK_LABEL(target)));
    else if (GTK_IS_TEXT_VIEW(target)) {
      GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(target));
      GtkTextIter start, end;
      gtk_text_buffer_get_bounds(buffer, &start, &end);
      char *text = gtk_text_buffer_get_text(buffer, &start, &end, TRUE);
      gn4_send_reply_ok_binary(st, ref, text);
      g_free(text);
    }
    else
      gn4_send_reply_error(st, ref, "unsupported_property");
  } else if (strcmp(key, "label") == 0) {
    if (GTK_IS_BUTTON(target))
      gn4_send_reply_ok_binary(st, ref,
                               gn4_button_text(GTK_BUTTON(target)));
    else if (GTK_IS_LABEL(target))
      gn4_send_reply_ok_binary(st, ref,
                               gtk_label_get_text(GTK_LABEL(target)));
    else
      gn4_send_reply_error(st, ref, "unsupported_property");
  } else if (strcmp(key, "value") == 0 && GTK_IS_RANGE(target)) {
    gn4_send_reply_ok_double(st, ref, gtk_range_get_value(GTK_RANGE(target)));
  } else if (strcmp(key, "shown") == 0) {
    gn4_send_reply_ok_bool(st, ref, gtk_widget_get_visible(widget));
  } else if (strcmp(key, "enabled") == 0) {
    gn4_send_reply_ok_bool(st, ref, gtk_widget_get_sensitive(widget));
  } else if (strcmp(key, "editable") == 0 && GTK_IS_TEXT_VIEW(target)) {
    gn4_send_reply_ok_bool(st, ref, gtk_text_view_get_editable(GTK_TEXT_VIEW(target)));
  } else if (strcmp(key, "editable") == 0 && GTK_IS_EDITABLE(target)) {
    gn4_send_reply_ok_bool(st, ref, gtk_editable_get_editable(GTK_EDITABLE(target)));
  } else if (strcmp(key, "secret") == 0 && GTK_IS_ENTRY(target)) {
    gn4_send_reply_ok_bool(st, ref, !gtk_entry_get_visibility(GTK_ENTRY(target)));
  } else if (strcmp(key, "selectable") == 0 && GTK_IS_LABEL(target)) {
    gn4_send_reply_ok_bool(st, ref, gtk_label_get_selectable(GTK_LABEL(target)));
  } else if (strcmp(key, "submit_on_enter") == 0 && GTK_IS_TEXT_VIEW(target)) {
    gn4_send_reply_ok_bool(st, ref, entry->submit_on_enter);
  } else if (strcmp(key, "chat_shortcuts") == 0 && GTK_IS_WINDOW(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->chat_shortcuts);
  } else if (strcmp(key, "follow_bottom") == 0 && GTK_IS_SCROLLED_WINDOW(widget)) {
    gn4_send_reply_ok_bool(st, ref, entry->follow_bottom);
  } else if (strcmp(key, "scroll_value") == 0 && GTK_IS_SCROLLED_WINDOW(widget)) {
    gn4_send_reply_ok_double(st, ref, gtk_adjustment_get_value(
        gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget))));
  } else if (strcmp(key, "scroll_at_end") == 0 && GTK_IS_SCROLLED_WINDOW(widget)) {
    gn4_send_reply_ok_bool(st, ref, gn4_chat_near_bottom(
        gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget))));
  } else if ((strcmp(key, "hscroll") == 0 || strcmp(key, "vscroll") == 0) &&
             GTK_IS_SCROLLED_WINDOW(widget)) {
    GtkPolicyType horizontal, vertical;
    gtk_scrolled_window_get_policy(GTK_SCROLLED_WINDOW(widget),
                                   &horizontal, &vertical);
    gn4_send_reply_ok_atom(st, ref, gn4_scroll_policy_name(
        strcmp(key, "hscroll") == 0 ? horizontal : vertical));
  } else if (strcmp(key, "title") == 0 && GTK_IS_WINDOW(widget)) {
    gn4_send_reply_ok_binary(st, ref,
                             gtk_window_get_title(GTK_WINDOW(widget)));
  } else if (strcmp(key, "selected_index") == 0 && GTK_IS_LIST_BOX(target)) {
    gn4_send_reply_ok_long(
        st, ref, (long)gn4_list_selected_index(GTK_LIST_BOX(target)));
  } else if (strcmp(key, "items") == 0 && GTK_IS_LIST_BOX(target)) {
    gn4_send_reply_ok_list_items(st, ref, GTK_LIST_BOX(target));
#ifdef HAVE_LIBSHUMATE
  } else if (strcmp(key, "latitude") == 0 && SHUMATE_IS_SIMPLE_MAP(target)) {
    ShumateViewport *viewport =
        shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(target));
    gn4_send_reply_ok_double(
        st, ref, shumate_location_get_latitude(SHUMATE_LOCATION(viewport)));
  } else if (strcmp(key, "longitude") == 0 && SHUMATE_IS_SIMPLE_MAP(target)) {
    ShumateViewport *viewport =
        shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(target));
    gn4_send_reply_ok_double(
        st, ref, shumate_location_get_longitude(SHUMATE_LOCATION(viewport)));
  } else if (strcmp(key, "zoom_level") == 0 && SHUMATE_IS_SIMPLE_MAP(target)) {
    ShumateViewport *viewport =
        shumate_simple_map_get_viewport(SHUMATE_SIMPLE_MAP(target));
    gn4_send_reply_ok_double(st, ref, shumate_viewport_get_zoom_level(viewport));
  } else if (strcmp(key, "source_id") == 0 && SHUMATE_IS_SIMPLE_MAP(target)) {
    ShumateMapSource *source =
        shumate_simple_map_get_map_source(SHUMATE_SIMPLE_MAP(target));
    const char *source_id = source ? shumate_map_source_get_id(source) : "";
    gn4_send_reply_ok_binary(st, ref, source_id ? source_id : "");
  } else if (strcmp(key, "show_zoom_buttons") == 0 &&
             SHUMATE_IS_SIMPLE_MAP(target)) {
    gn4_send_reply_ok_bool(
        st, ref,
        shumate_simple_map_get_show_zoom_buttons(SHUMATE_SIMPLE_MAP(target)));
#endif
  } else {
    gn4_send_reply_error(st, ref, "unsupported_property");
  }
}

static void gn4_handle_tuple_command(Gn4State *st, const char *buf, int *idx,
                                     int arity, const char *command,
                                     const erlang_ref *ref, gboolean reply) {
  long id = 0;
  long parent_id = 0;
  Gn4Widget *entry;
  Gn4Options opts;
  char *type = NULL;
  char *key = NULL;

  if (strcmp(command, "motion") == 0 && arity == 4) {
    char *action = NULL;
    if (ei_decode_long(buf, idx, &id) < 0 || !(action = gn4_decode_string(buf, idx))) {
      if (reply) gn4_send_reply_error(st, ref, "badarg");
    } else if (!(entry = gn4_widget_lookup(st, id))) {
      if (reply) gn4_send_reply_error(st, ref, "widget_not_found");
    } else {
      ei_x_buff result;
      ei_x_new_with_version(&result);
      ei_x_encode_tuple_header(&result, 4);
      ei_x_encode_atom(&result, "gtknode4"); ei_x_encode_atom(&result, "reply");
      if (reply) ei_x_encode_ref(&result, (erlang_ref *)ref);
      else ei_x_encode_atom(&result, "undefined");
      gn4_motion_command(entry->widget, action, buf, idx, &result);
      if (reply) ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, result.buff, result.index);
      ei_x_free(&result);
    }
    g_free(action);
    return;
  }

  if (strcmp(command, "create") == 0 && arity == 5) {
    gn4_options_init(&opts);
    if (ei_decode_long(buf, idx, &id) < 0 ||
        !(type = gn4_decode_string(buf, idx)) ||
        !gn4_decode_parent(buf, idx, &parent_id) ||
        !gn4_decode_options(buf, idx, &opts)) {
      if (reply)
        gn4_send_reply_error(st, ref, "badarg");
    } else if (gn4_create_widget(st, id, type, parent_id, &opts)) {
      if (reply)
        gn4_send_reply_ok(st, ref);
    } else if (reply) {
      fprintf(stderr,
              "gtknode4: widget create failed id=%ld type=%s parent=%ld\n",
              id, type ? type : "<null>", parent_id);
      gn4_send_reply_error(st, ref, "create_failed");
    }
    g_free(type);
    gn4_options_clear(&opts);
    return;
  }

  if (strcmp(command, "config") == 0 && arity == 3) {
    gn4_options_init(&opts);
    if (ei_decode_long(buf, idx, &id) < 0 ||
        !gn4_decode_options(buf, idx, &opts)) {
      if (reply)
        gn4_send_reply_error(st, ref, "badarg");
    } else if (!(entry = gn4_widget_lookup(st, id))) {
      if (reply)
        gn4_send_reply_error(st, ref, "widget_not_found");
    } else {
      gboolean applied = gn4_apply_options(entry, &opts);
      if (reply) {
        if (applied)
          gn4_send_reply_ok(st, ref);
        else
          gn4_send_reply_error(st, ref, "config_failed");
      }
    }
    gn4_options_clear(&opts);
    return;
  }

  if (strcmp(command, "read") == 0 && arity == 3) {
    if (ei_decode_long(buf, idx, &id) < 0 ||
        !(key = gn4_decode_string(buf, idx))) {
      if (reply)
        gn4_send_reply_error(st, ref, "badarg");
    } else if (!(entry = gn4_widget_lookup(st, id))) {
      if (reply)
        gn4_send_reply_error(st, ref, "widget_not_found");
    } else if (reply) {
      gn4_handle_read(st, ref, entry, key);
    }
    g_free(key);
    return;
  }

  if (strcmp(command, "destroy") == 0 && arity == 2) {
    if (ei_decode_long(buf, idx, &id) < 0) {
      if (reply)
        gn4_send_reply_error(st, ref, "badarg");
    } else if (!gn4_widget_lookup(st, id)) {
      if (reply)
        gn4_send_reply_error(st, ref, "widget_not_found");
    } else {
      gn4_destroy_widget(st, id);
      if (reply)
        gn4_send_reply_ok(st, ref);
    }
    return;
  }

  if (strcmp(command, "load_ui") == 0 && arity == 2) {
    char *filename = gn4_decode_string(buf, idx);
    gboolean ok = filename && gn4_load_ui(st, filename);
    if (reply) {
      if (ok)
        gn4_send_reply_ok(st, ref);
      else
        gn4_send_reply_error(st, ref, "load_ui_failed");
    }
    g_free(filename);
    return;
  }

  if (strcmp(command, "set_label") == 0 && arity == 3) {
    char *name = gn4_decode_string(buf, idx);
    char *text = gn4_decode_string(buf, idx);
    gboolean ok = name && text && gn4_set_widget_label(st, name, text);
    if (reply) {
      if (ok)
        gn4_send_reply_ok(st, ref);
      else
        gn4_send_reply_error(st, ref, "set_label_failed");
    }
    g_free(name);
    g_free(text);
    return;
  }

  if (strcmp(command, "get_label") == 0 && arity == 2) {
    char *name = gn4_decode_string(buf, idx);
    GtkWidget *widget = name ? gn4_get_widget(st, name) : NULL;
    const char *text = NULL;
    if (GTK_IS_BUTTON(widget))
      text = gn4_button_text(GTK_BUTTON(widget));
    else if (GTK_IS_LABEL(widget))
      text = gtk_label_get_text(GTK_LABEL(widget));
    if (reply) {
      if (text)
        gn4_send_reply_ok_binary(st, ref, text);
      else
        gn4_send_reply_error(st, ref, "widget_not_found");
    }
    g_free(name);
    return;
  }

  if (strcmp(command, "set_stylesheet") == 0 && arity == 3) {
    char *name = gn4_decode_string(buf, idx);
    char *css = gn4_decode_string(buf, idx);
    char *error_message = NULL;
    gboolean ok = name && css && gn4_set_stylesheet(st, name, css,
                                                    &error_message);
    if (reply) {
      if (ok)
        gn4_send_reply_ok(st, ref);
      else if (error_message)
        gn4_send_reply_error_detail(st, ref, "stylesheet_failed",
                                    error_message);
      else
        gn4_send_reply_error(st, ref, "stylesheet_failed");
    }
    g_free(error_message);
    g_free(name);
    g_free(css);
    return;
  }

  if (strcmp(command, "remove_stylesheet") == 0 && arity == 2) {
    char *name = gn4_decode_string(buf, idx);
    gboolean ok = name && gn4_remove_stylesheet(st, name);
    if (reply) {
      if (ok)
        gn4_send_reply_ok(st, ref);
      else
        gn4_send_reply_error(st, ref, "stylesheet_remove_failed");
    }
    g_free(name);
    return;
  }

  if (reply)
    gn4_send_reply_error(st, ref, "unsupported_command");
}

static void gn4_handle_command(Gn4State *st, const char *buf, int *idx,
                               const erlang_ref *ref, gboolean reply) {
  int type = 0;
  int size = 0;
  int arity = 0;
  char *command;
  if (ei_get_type(buf, idx, &type, &size) < 0) {
    if (reply)
      gn4_send_reply_error(st, ref, "badarg");
    return;
  }

  if (type == ERL_ATOM_EXT || type == ERL_SMALL_ATOM_EXT ||
      type == ERL_ATOM_UTF8_EXT || type == ERL_SMALL_ATOM_UTF8_EXT) {
    command = gn4_decode_string(buf, idx);
    if (!command) {
      if (reply)
        gn4_send_reply_error(st, ref, "badarg");
      return;
    }
    if (strcmp(command, "sync") == 0) {
      gn4_dispatch_gtk(st);
      if (reply)
        gn4_send_reply_ok(st, ref);
    } else if (strcmp(command, "shutdown") == 0) {
      st->running = FALSE;
      if (reply)
        gn4_send_reply_ok(st, ref);
    } else if (reply) {
      gn4_send_reply_error(st, ref, "unsupported_command");
    }
    g_free(command);
    return;
  }

  if (ei_decode_tuple_header(buf, idx, &arity) < 0 || arity < 1 ||
      !(command = gn4_decode_string(buf, idx))) {
    if (reply)
      gn4_send_reply_error(st, ref, "badarg");
    return;
  }
  gn4_handle_tuple_command(st, buf, idx, arity, command, ref, reply);
  g_free(command);
}

gboolean gn4_parse_args(Gn4State *st, int argc, char **argv) {
  int i;
  const char *cookie_env = "GTKNODE4_COOKIE";
  memset(st, 0, sizeof(*st));
  st->dist_fd = -1;
  /* Distinguish rapid native restarts from stale distributed-node state. */
  st->creation = (unsigned int)getpid();
  if (st->creation == 0)
    st->creation = 1;
  st->peer_regname = gn4_strdup("gtknode4");
  st->register_name = gn4_strdup("gtknode4");

  for (i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--test-mode") == 0) {
      st->test_mode = TRUE;
      continue;
    }
    if (i + 1 >= argc) {
      fprintf(stderr, "gtknode4: missing value for %s\n", argv[i]);
      return FALSE;
    }
    if (strcmp(argv[i], "--name") == 0)
      st->node_name = gn4_strdup(argv[++i]);
    else if (strcmp(argv[i], "--peer") == 0)
      st->peer_node = gn4_strdup(argv[++i]);
    else if (strcmp(argv[i], "--register") == 0) {
      g_free(st->register_name);
      st->register_name = gn4_strdup(argv[++i]);
    } else if (strcmp(argv[i], "--controller") == 0) {
      g_free(st->peer_regname);
      st->peer_regname = gn4_strdup(argv[++i]);
    } else if (strcmp(argv[i], "--cookie-env") == 0)
      cookie_env = argv[++i];
    else if (strcmp(argv[i], "--protocol") == 0)
      i++;
    else {
      fprintf(stderr, "gtknode4: unknown option %s\n", argv[i]);
      return FALSE;
    }
  }

  if (!st->node_name || !st->peer_node) {
    fprintf(stderr, "gtknode4: --name and --peer are required\n");
    return FALSE;
  }
  st->cookie = gn4_strdup(getenv(cookie_env));
  if (!st->cookie || st->cookie[0] == '\0') {
    fprintf(stderr, "gtknode4: cookie environment %s is missing\n", cookie_env);
    return FALSE;
  }
  {
    const char *at = strchr(st->node_name, '@');
    st->alive_name = at ? g_strndup(st->node_name, (gsize)(at - st->node_name))
                        : gn4_strdup(st->node_name);
  }
  st->running = TRUE;
  return TRUE;
}

gboolean gn4_init_erlang(Gn4State *st) {
  if (ei_init() < 0) {
    fprintf(stderr, "gtknode4: ei_init failed: erl_errno=%d (%s)\n",
            erl_errno, strerror(erl_errno));
    return FALSE;
  }
  if (gn4_connect_identity(&st->ec, st->node_name, st->alive_name,
                           st->cookie, st->creation) < 0) {
    fprintf(stderr,
            "gtknode4: ei_connect_init for %s failed: erl_errno=%d (%s)\n",
            st->alive_name, erl_errno, strerror(erl_errno));
    return FALSE;
  }
  st->dist_fd = ei_connect(&st->ec, st->peer_node);
  if (st->dist_fd < 0) {
    fprintf(stderr,
            "gtknode4: ei_connect to %s failed: result=%d erl_errno=%d (%s)\n",
            st->peer_node, st->dist_fd, erl_errno, strerror(erl_errno));
    return FALSE;
  }
  fprintf(stderr, "gtknode4: connected to %s as %s\n", st->peer_node,
          st->node_name);
  return TRUE;
}

static void gn4_app_activate(GApplication *app, gpointer user_data) {
  (void)app;
  (void)user_data;
  /* Windows are created explicitly by gtkgs. */
}

gboolean gn4_init_gtk(Gn4State *st, int *argc, char ***argv) {
  GError *error = NULL;
  (void)argc;
  (void)argv;
  gtk_init();
  st->app = gtk_application_new("org.damagebdd.gtknode4",
                                G_APPLICATION_NON_UNIQUE);
  if (!st->app)
    return FALSE;
  g_signal_connect(st->app, "activate", G_CALLBACK(gn4_app_activate), st);
  if (!g_application_register(G_APPLICATION(st->app), NULL, &error)) {
    fprintf(stderr, "gtknode4: GTK application registration failed: %s\n",
            error ? error->message : "unknown");
    g_clear_error(&error);
    return FALSE;
  }
  st->widgets = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL,
                                      gn4_widget_free);
  st->stylesheets = g_hash_table_new_full(g_str_hash, g_str_equal, g_free,
                                         g_object_unref);
  if (!st->widgets || !st->stylesheets)
    return FALSE;
  return TRUE;
}

gboolean gn4_poll_erlang(Gn4State *st) {
  struct pollfd descriptor;
  ei_x_buff message_buffer;
  erlang_msg message;
  int result;
  int idx = 0;
  int version = 0;
  int envelope_arity = 0;
  char *tag = NULL;
  char *kind = NULL;
  erlang_ref ref;

  if (st->dist_fd < 0) {
    st->running = FALSE;
    return FALSE;
  }
  descriptor.fd = st->dist_fd;
  descriptor.events = POLLIN;
  descriptor.revents = 0;
  /* Wait for commands between GTK turns. Chained widget operations can
   * proceed as soon as the next request arrives, including during a click. */
  result = poll(&descriptor, 1, 5);
  if (result == 0)
    return TRUE;
  if (result < 0) {
    if (errno == EINTR)
      return TRUE;
    fprintf(stderr, "gtknode4: distribution poll failed: %s\n", strerror(errno));
    st->running = FALSE;
    return FALSE;
  }
  if (descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)) {
    fprintf(stderr, "gtknode4: distribution socket closed: revents=0x%x\n",
            (unsigned)descriptor.revents);
    st->running = FALSE;
    return FALSE;
  }
  if (!(descriptor.revents & POLLIN))
    return TRUE;

  if (ei_x_new(&message_buffer) < 0) {
    fprintf(stderr, "gtknode4: distribution buffer allocation failed\n");
    st->running = FALSE;
    return FALSE;
  }
  /* POLLIN guarantees bytes, not a complete packet. Bound a stalled read.
   * On failure abandon this connection: libei may have consumed a partial
   * packet, so retrying it as a fresh message could corrupt the stream. */
  result = ei_xreceive_msg_tmo(st->dist_fd, &message, &message_buffer,
                             GN4_RECEIVE_TIMEOUT_MS);
  if (result == ERL_TICK) {
    ei_x_free(&message_buffer);
    return TRUE;
  }
  if (result != ERL_MSG) {
    fprintf(stderr,
            "gtknode4: distribution receive failed: result=%d erl_errno=%d (%s)\n",
            result, erl_errno, strerror(erl_errno));
    ei_x_free(&message_buffer);
    st->running = FALSE;
    return FALSE;
  }
  if (message.msgtype != ERL_REG_SEND && message.msgtype != ERL_SEND) {
    ei_x_free(&message_buffer);
    return TRUE;
  }

  if (ei_decode_version(message_buffer.buff, &idx, &version) < 0 ||
      ei_decode_tuple_header(message_buffer.buff, &idx, &envelope_arity) < 0 ||
      !(tag = gn4_decode_string(message_buffer.buff, &idx)) ||
      strcmp(tag, "gtknode4") != 0 ||
      !(kind = gn4_decode_string(message_buffer.buff, &idx))) {
    fprintf(stderr, "gtknode4: malformed protocol envelope\n");
    goto done;
  }

  if (strcmp(kind, "call") == 0 && envelope_arity == 4) {
    if (ei_decode_ref(message_buffer.buff, &idx, &ref) < 0) {
      fprintf(stderr, "gtknode4: malformed call reference\n");
      goto done;
    }
    gn4_handle_command(st, message_buffer.buff, &idx, &ref, TRUE);
  } else if (strcmp(kind, "cast") == 0 && envelope_arity == 3) {
    gn4_handle_command(st, message_buffer.buff, &idx, NULL, FALSE);
  } else {
    fprintf(stderr, "gtknode4: unsupported protocol envelope\n");
  }

done:
  g_free(tag);
  g_free(kind);
  ei_x_free(&message_buffer);
  return TRUE;
}

gboolean gn4_send_hello(Gn4State *st) {
  ei_x_buff hello;
#ifdef HAVE_LIBSHUMATE
  const char *widgets[] = {"window", "box", "flow_box", "button", "label",
                           "entry", "text_view", "list_view", "scale",
                           "picture", "video", "scrolled_box", "motion", "voice_meter", "map"};
#else
  const char *widgets[] = {"window", "box", "flow_box", "button", "label",
                           "entry", "text_view", "list_view", "scale",
                           "picture", "video", "scrolled_box", "motion", "voice_meter"};
#endif
  const int widget_count = (int)(sizeof(widgets) / sizeof(widgets[0]));
  int i;
  ei_x_new_with_version(&hello);
  ei_x_encode_tuple_header(&hello, 5);
  ei_x_encode_atom(&hello, "gtknode4");
  ei_x_encode_atom(&hello, "hello");
  ei_x_encode_long(&hello, GN4_PROTOCOL_VERSION);
  ei_x_encode_tuple_header(&hello, 2);
  ei_x_encode_atom(&hello, st->register_name);
  ei_x_encode_atom(&hello, st->node_name);
  ei_x_encode_map_header(&hello, 14);
  ei_x_encode_atom(&hello, "virtual_keyboard");
  ei_x_encode_atom(&hello, erm_vk_enabled() ? "true" : "false");
  ei_x_encode_atom(&hello, "video_preflight");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "video_audio");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "lens_layout");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "chat_ui");
  ei_x_encode_long(&hello, 2);
  ei_x_encode_atom(&hello, "motion"); ei_x_encode_long(&hello, 1);
  ei_x_encode_atom(&hello, "protocol");
  ei_x_encode_long(&hello, GN4_PROTOCOL_VERSION);
  ei_x_encode_atom(&hello, "widgets");
  ei_x_encode_list_header(&hello, widget_count);
  for (i = 0; i < widget_count; i++)
    ei_x_encode_atom(&hello, widgets[i]);
  ei_x_encode_empty_list(&hello);
  ei_x_encode_atom(&hello, "test_mode");
  ei_x_encode_atom(&hello, st->test_mode ? "true" : "false");
  ei_x_encode_atom(&hello, "css");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "style_commands");
  ei_x_encode_list_header(&hello, 2);
  ei_x_encode_atom(&hello, "set_stylesheet");
  ei_x_encode_atom(&hello, "remove_stylesheet");
  ei_x_encode_empty_list(&hello);
  ei_x_encode_atom(&hello, "pointer_events");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "list_selection_index");
  ei_x_encode_atom(&hello, "true");
  ei_x_encode_atom(&hello, "libshumate");
#ifdef HAVE_LIBSHUMATE
  ei_x_encode_atom(&hello, "true");
#else
  ei_x_encode_atom(&hello, "false");
#endif
  if (ei_reg_send(&st->ec, st->dist_fd, st->peer_regname, hello.buff,
                  hello.index) < 0) {
    ei_x_free(&hello);
    return FALSE;
  }
  ei_x_free(&hello);
  return TRUE;
}

gboolean gn4_load_ui(Gn4State *st, const char *filename) {
  GError *error = NULL;
  GtkBuilder *builder = gtk_builder_new();
  if (!gtk_builder_add_from_file(builder, filename, &error)) {
    fprintf(stderr, "gtknode4: loading UI %s failed: %s\n", filename,
            error ? error->message : "unknown");
    g_clear_error(&error);
    g_object_unref(builder);
    return FALSE;
  }
  gn4_connect_signals(st, builder);
  g_clear_object(&st->builder);
  st->builder = builder;
  return TRUE;
}

GtkWidget *gn4_get_widget(Gn4State *st, const char *name) {
  GObject *object;
  if (!st->builder || !name)
    return NULL;
  object = gtk_builder_get_object(st->builder, name);
  return object && GTK_IS_WIDGET(object) ? GTK_WIDGET(object) : NULL;
}

gboolean gn4_set_widget_label(Gn4State *st, const char *widget_name,
                              const char *text) {
  GtkWidget *widget = gn4_get_widget(st, widget_name);
  if (GTK_IS_BUTTON(widget)) {
    gn4_button_set_text(GTK_BUTTON(widget), text);
    return TRUE;
  }
  if (GTK_IS_LABEL(widget)) {
    gtk_label_set_text(GTK_LABEL(widget), text);
    return TRUE;
  }
  return FALSE;
}

void gn4_connect_signals(Gn4State *st, GtkBuilder *builder) {
  (void)st;
  (void)builder;
}

void gn4_signal_handler(GtkWidget *widget, const char *signal_name,
                        gpointer user_data) {
  (void)widget;
  (void)signal_name;
  (void)user_data;
}

gboolean gn4_main_loop(Gn4State *st) {
  while (st->running) {
    gn4_dispatch_gtk(st);
    if (!st->running)
      break;
    if (!gn4_poll_erlang(st))
      return FALSE;
  }
  return TRUE;
}

void gn4_cleanup(Gn4State *st) {
  if (!st)
    return;
  if (st->stylesheets) {
    GdkDisplay *display = gdk_display_get_default();
    if (display)
      g_hash_table_foreach(st->stylesheets, gn4_remove_provider_for_display,
                           display);
    g_hash_table_destroy(st->stylesheets);
    st->stylesheets = NULL;
  }
  if (st->widgets) {
    /* Use the same leaf-first, container-aware destruction path during normal
     * shutdown. Never destroy a window while registry entries still contain
     * unowned pointers to its descendants. */
    while (g_hash_table_size(st->widgets) > 0) {
      GHashTableIter iter;
      gpointer key = NULL;
      gpointer value = NULL;
      long destroy_id = 0;

      g_hash_table_iter_init(&iter, st->widgets);
      while (g_hash_table_iter_next(&iter, &key, &value)) {
        Gn4Widget *entry = value;
        if (destroy_id == 0)
          destroy_id = entry->id;
        if (entry->parent_id == 0 ||
            !gn4_widget_lookup(st, entry->parent_id)) {
          destroy_id = entry->id;
          break;
        }
      }

      if (destroy_id == 0)
        break;
      gn4_destroy_widget(st, destroy_id);
    }
    g_hash_table_destroy(st->widgets);
    st->widgets = NULL;
  }
  g_clear_object(&st->builder);
  g_clear_object(&st->app);
  if (st->dist_fd >= 0)
    close(st->dist_fd);
  g_free(st->node_name);
  g_free(st->alive_name);
  g_free(st->cookie);
  g_free(st->peer_node);
  g_free(st->peer_regname);
  g_free(st->register_name);
}

int main(int argc, char **argv) {
  Gn4State state;
  if (!gn4_parse_args(&state, argc, argv)) {
    gn4_cleanup(&state);
    return 1;
  }
  if (!gn4_init_erlang(&state) || !gn4_init_gtk(&state, &argc, &argv) ||
      !gn4_send_hello(&state)) {
    gn4_cleanup(&state);
    return 1;
  }
  gboolean clean_shutdown = gn4_main_loop(&state);
  gn4_cleanup(&state);
  return clean_shutdown ? 0 : 1;
}
