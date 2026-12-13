#ifndef GTKNODE4_ORBIT_H
#define GTKNODE4_ORBIT_H

#include <gtk/gtk.h>
#include <math.h>

/* A GtkBox paints the orbital study behind its normal, accessible children.
 * The mesh is a tube round a (2,3) torus knot. Sample the elliptical cross
 * sections once. Camera motion only transforms their vertices. */
enum { GN4_RINGS = 96, GN4_SIDES = 24 };
typedef struct {
  double x, y, z;
} Gn4Vertex;
typedef struct {
  double x, y, depth;
} Gn4Projection;
typedef struct {
  GtkBox parent;
  double time, bpm, yaw, pitch, drag_yaw, drag_pitch;
  gint64 last_frame;
  guint tick;
  gulong settings_handler;
  gboolean playing;
} Gn4Orbit;
typedef GtkBoxClass Gn4OrbitClass;
G_DEFINE_TYPE(Gn4Orbit, gn4_orbit, GTK_TYPE_BOX)

static Gn4Vertex gn4_mesh[GN4_RINGS][GN4_SIDES];
static Gn4Vertex gn4_centerline(double t) {
  double radius = 1.0 + 0.34 * cos(3 * t);
  return (Gn4Vertex){radius * cos(2 * t), radius * sin(2 * t), 0.46 * sin(3 * t)};
}
static Gn4Vertex gn4_unit(Gn4Vertex v) {
  double length = sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
  return (Gn4Vertex){v.x / length, v.y / length, v.z / length};
}
static void gn4_build_mesh(void) {
  for (int i = 0; i < GN4_RINGS; i++) {
    double t = 2 * G_PI * i / GN4_RINGS;
    Gn4Vertex p = gn4_centerline(t), next = gn4_centerline(t + 0.001);
    Gn4Vertex d = gn4_unit((Gn4Vertex){next.x - p.x, next.y - p.y, next.z - p.z});
    Gn4Vertex a = gn4_unit((Gn4Vertex){-d.y, d.x, 0});
    Gn4Vertex b = {-d.z * a.y, d.z * a.x, d.x * a.y - d.y * a.x};
    for (int j = 0; j < GN4_SIDES; j++) {
      double u = 2 * G_PI * j / GN4_SIDES, c = 0.16 * cos(u), s = 0.135 * sin(u);
      gn4_mesh[i][j] = (Gn4Vertex){p.x + c * a.x + s * b.x, p.y + c * a.y + s * b.y,
                                   p.z + c * a.z + s * b.z};
    }
  }
}

typedef struct {
  double cy, sy, cp, sp, scale, x, y;
} Gn4Camera;
static Gn4Projection gn4_project(const Gn4Camera *cam, Gn4Vertex p) {
  double x = cam->cy * p.x - cam->sy * p.y, y = cam->sy * p.x + cam->cy * p.y;
  double depth = y * cam->sp + p.z * cam->cp;
  double scale = cam->scale * 4.8 / (4.8 - depth);
  return (Gn4Projection){cam->x + scale * x, cam->y + scale * (y * cam->cp - p.z * cam->sp),
                         depth};
}

static void gn4_satellite(cairo_t *cr, Gn4Projection p, double size) {
  cairo_pattern_t *glow = cairo_pattern_create_radial(p.x, p.y, 0, p.x, p.y, size * 4.0);
  cairo_pattern_add_color_stop_rgba(glow, 0, 1, 0.76, 0.42, 0.47);
  cairo_pattern_add_color_stop_rgba(glow, 1, 0.96, 0.60, 0.26, 0);
  cairo_set_source(cr, glow);
  cairo_arc(cr, p.x, p.y, size * 4.0, 0, 2 * G_PI);
  cairo_fill(cr);
  cairo_pattern_destroy(glow);
  cairo_set_source_rgba(cr, 1, 0.81, 0.52, 0.96);
  cairo_arc(cr, p.x, p.y, size, 0, 2 * G_PI);
  cairo_fill(cr);
}

static void gn4_orbit_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
  Gn4Orbit *scene = (Gn4Orbit *)widget;
  int w = gtk_widget_get_width(widget), h = gtk_widget_get_height(widget);
  if (w > 1 && h > 1) {
    gboolean narrow = w < 660;
    double cx = w * (narrow ? 0.86 : 0.76), cy = narrow ? MIN(h * .30, 132) : h * .48;
    double scale = narrow ? MIN(w * .26, 100) : MIN(w * .15, h * .245);
    double yaw = scene->yaw + .16 * scene->time,
           pitch = scene->pitch + .10 * sin(.21 * scene->time);
    Gn4Camera cam = {cos(yaw), sin(yaw), cos(pitch), sin(pitch), scale, cx, cy};
    /* Explicit bounds keep drawing away from titles and avoid invalidating
     * the transport area. The view at phone widths is a peripheral fragment. */
    double left = w * (narrow ? .62 : .50);
    graphene_rect_t bounds = GRAPHENE_RECT_INIT(left, 0, w - left, h);
    cairo_t *cr = gtk_snapshot_append_cairo(snapshot, &bounds);
    cairo_rectangle(cr, left, 0, w - left, narrow ? MIN(214., h) : h);
    cairo_clip(cr);
    cairo_push_group(cr);
    cairo_pattern_t *halo = cairo_pattern_create_radial(cx, cy, 0, cx, cy, scale * 1.9);
    cairo_pattern_add_color_stop_rgba(halo, 0, .19, .43, .35, .18);
    cairo_pattern_add_color_stop_rgba(halo, 1, .09, .19, .16, 0);
    cairo_set_source(cr, halo);
    cairo_paint(cr);
    cairo_pattern_destroy(halo);
    /* Peripheral registration marks and two inclined reference orbits. */
    cairo_set_line_width(cr, 0.8);
    cairo_set_source_rgba(cr, .53, .74, .65, .17);
    for (int i = 0; i < 60; i++) {
      double t = 2 * G_PI * i / 60.0, a = 1.64, b = (i % 5 == 0) ? 1.68 : 1.655;
      cairo_move_to(cr, cx + scale * a * cos(t), cy + scale * .73 * a * sin(t));
      cairo_line_to(cr, cx + scale * b * cos(t), cy + scale * .73 * b * sin(t));
    }
    cairo_stroke(cr);
    for (int orbit = 0; orbit < 2; orbit++) {
      cairo_new_path(cr);
      for (int i = 0; i <= 160; i++) {
        double u = 2 * G_PI * i / 160.0, r = orbit ? 1.56 : 1.64;
        Gn4Projection q = gn4_project(
            &cam, (Gn4Vertex){r * cos(u), r * sin(u), orbit ? .37 * sin(u + .5) : 0});
        if (i == 0)
          cairo_move_to(cr, q.x, q.y);
        else
          cairo_line_to(cr, q.x, q.y);
      }
      cairo_set_source_rgba(cr, .52, .80, .70, orbit ? .23 : .36);
      cairo_stroke(cr);
    }
    Gn4Projection mesh[GN4_RINGS][GN4_SIDES];
    for (int i = 0; i < GN4_RINGS; i++)
      for (int j = 0; j < GN4_SIDES; j++)
        mesh[i][j] = gn4_project(&cam, gn4_mesh[i][j]);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    for (int pass = 0; pass < 2; pass++) {
      for (int i = 0; i < GN4_RINGS; i++) {
        double z = mesh[i][0].depth;
        if ((z >= 0) != (pass == 1))
          continue;
        double light = CLAMP((z + 1.4) / 2.8, 0., 1.);
        cairo_set_source_rgba(cr, .26 + .48 * light, .55 + .37 * light, .53 + .13 * light,
                              .25 + .65 * light);
        cairo_set_line_width(cr, .75 + .65 * light);
        cairo_move_to(cr, mesh[i][0].x, mesh[i][0].y);
        for (int j = 1; j < GN4_SIDES; j++)
          cairo_line_to(cr, mesh[i][j].x, mesh[i][j].y);
        cairo_close_path(cr);
        cairo_stroke(cr);
      }
    }
    for (int j = 0; j < GN4_SIDES; j += 3) {
      cairo_move_to(cr, mesh[0][j].x, mesh[0][j].y);
      for (int i = 1; i < GN4_RINGS; i++)
        cairo_line_to(cr, mesh[i][j].x, mesh[i][j].y);
      cairo_close_path(cr);
      cairo_set_source_rgba(cr, .61, .86, .73, .35);
      cairo_set_line_width(cr, .65);
      cairo_stroke(cr);
    }
    for (int i = 0; i < 3; i++) {
      double t = scene->time * (2 * G_PI / 16.) + 2 * G_PI * i / 3;
      /* A short tapered trail makes the direction visible at a glance. */
      Gn4Projection lead = gn4_project(&cam, gn4_centerline(t));
      for (int k = 1; k <= 16; k++) {
        double brightness = 1. - k / 17.;
        Gn4Projection tail = gn4_project(&cam, gn4_centerline(t - k * .012));
        cairo_set_source_rgba(cr, 1., .73, .36, .7 * brightness);
        cairo_set_line_width(cr, .6 + 1.3 * brightness);
        cairo_move_to(cr, lead.x, lead.y);
        cairo_line_to(cr, tail.x, tail.y);
        cairo_stroke(cr);
        lead = tail;
      }
      gn4_satellite(cr, gn4_project(&cam, gn4_centerline(t)), i ? 2.0 : 2.9);
    }
    cairo_pop_group_to_source(cr);
    cairo_pattern_t *mask = cairo_pattern_create_linear(left, 0, w, 0);
    double opacity = narrow ? .53 : 1.;
    cairo_pattern_add_color_stop_rgba(mask, 0, 1, 1, 1, 0);
    cairo_pattern_add_color_stop_rgba(mask, .27, 1, 1, 1, opacity * .87);
    cairo_pattern_add_color_stop_rgba(mask, .66, 1, 1, 1, opacity);
    cairo_mask(cr, mask);
    cairo_pattern_destroy(mask);
    cairo_destroy(cr);
  }
  GTK_WIDGET_CLASS(gn4_orbit_parent_class)->snapshot(widget, snapshot);
}

static gboolean gn4_orbit_tick(GtkWidget *w, GdkFrameClock *clock, gpointer unused) {
  (void)unused;
  Gn4Orbit *s = (Gn4Orbit *)w;
  gint64 now = gdk_frame_clock_get_frame_time(clock);
  if (!s->last_frame || now - s->last_frame >= 33000) {
    if (s->last_frame)
      s->time += MIN((now - s->last_frame) / 1000000., .1) * s->bpm / 120.;
    s->last_frame = now;
    gtk_widget_queue_draw(w);
  }
  return G_SOURCE_CONTINUE;
}
static void gn4_orbit_stop(Gn4Orbit *s) {
  if (s->tick)
    gtk_widget_remove_tick_callback(GTK_WIDGET(s), s->tick);
  s->tick = 0;
  s->last_frame = 0;
}
static void gn4_orbit_sync(Gn4Orbit *s) {
  GtkWidget *w = GTK_WIDGET(s);
  gboolean motion = TRUE;
  g_object_get(gtk_widget_get_settings(w), "gtk-enable-animations", &motion, NULL);
  if (s->playing && motion && gtk_widget_get_mapped(w)) {
    if (!s->tick)
      s->tick = gtk_widget_add_tick_callback(w, gn4_orbit_tick, NULL, NULL);
  } else
    gn4_orbit_stop(s);
}
static void gn4_orbit_motion_pref(GtkSettings *settings, GParamSpec *pspec, gpointer data) {
  (void)settings;
  (void)pspec;
  gn4_orbit_sync(data);
}
static void gn4_orbit_map(GtkWidget *w) {
  Gn4Orbit *s = (Gn4Orbit *)w;
  GTK_WIDGET_CLASS(gn4_orbit_parent_class)->map(w);
  s->settings_handler =
      g_signal_connect(gtk_widget_get_settings(w), "notify::gtk-enable-animations",
                       G_CALLBACK(gn4_orbit_motion_pref), s);
  gn4_orbit_sync(s);
}
static void gn4_orbit_unmap(GtkWidget *w) {
  Gn4Orbit *s = (Gn4Orbit *)w;
  gn4_orbit_stop(s);
  if (s->settings_handler) {
    g_signal_handler_disconnect(gtk_widget_get_settings(w), s->settings_handler);
    s->settings_handler = 0;
  }
  GTK_WIDGET_CLASS(gn4_orbit_parent_class)->unmap(w);
}
static void gn4_orbit_drag_start(GtkGestureDrag *drag, double x, double y, gpointer data) {
  (void)y;
  Gn4Orbit *s = data;
  int width = gtk_widget_get_width(GTK_WIDGET(s));
  if (width < 660 || x < .56 * width) {
    gtk_gesture_set_state(GTK_GESTURE(drag), GTK_EVENT_SEQUENCE_DENIED);
    return;
  }
  s->drag_yaw = s->yaw;
  s->drag_pitch = s->pitch;
  gtk_gesture_set_state(GTK_GESTURE(drag), GTK_EVENT_SEQUENCE_CLAIMED);
}
static void gn4_orbit_drag_update(GtkGestureDrag *drag, double dx, double dy,
                                  gpointer data) {
  if (!gtk_gesture_is_recognized(GTK_GESTURE(drag)))
    return;
  Gn4Orbit *s = data;
  s->yaw = s->drag_yaw + dx * .008;
  s->pitch = CLAMP(s->drag_pitch + dy * .008, -1.4, 1.4);
  gtk_widget_queue_draw(GTK_WIDGET(s));
}
static gboolean gn4_orbit_tooltip(GtkWidget *w, int x, int y, gboolean keyboard,
                                  GtkTooltip *tip, gpointer data) {
  (void)y;
  (void)data;
  if (keyboard || gtk_widget_get_width(w) < 660 || x < .56 * gtk_widget_get_width(w))
    return FALSE;
  gtk_tooltip_set_text(tip, "ECAI orbital study · Drag to rotate");
  return TRUE;
}
static void gn4_orbit_init(Gn4Orbit *s) {
  s->bpm = 120.;
  s->yaw = .48;
  s->pitch = .82;
  GtkGesture *drag = gtk_gesture_drag_new();
  g_signal_connect(drag, "drag-begin", G_CALLBACK(gn4_orbit_drag_start), s);
  g_signal_connect(drag, "drag-update", G_CALLBACK(gn4_orbit_drag_update), s);
  gtk_widget_add_controller(GTK_WIDGET(s), GTK_EVENT_CONTROLLER(drag));
  gtk_widget_set_has_tooltip(GTK_WIDGET(s), TRUE);
  g_signal_connect(s, "query-tooltip", G_CALLBACK(gn4_orbit_tooltip), NULL);
}
static void gn4_orbit_class_init(Gn4OrbitClass *klass) {
  GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
  widget->map = gn4_orbit_map;
  widget->unmap = gn4_orbit_unmap;
  widget->snapshot = gn4_orbit_snapshot;
  gn4_build_mesh();
}
#endif
