/* Opt-in centered width constraint. Ordinary boxes keep GTK's default layout.
 * The inner box remains the protocol's child target, so adding/removing logical
 * children uses GtkBox's public ownership API as it does for scrolled boxes. */
#ifndef GTKNODE4_CLAMP_H
#define GTKNODE4_CLAMP_H

typedef struct { GtkWidget parent; GtkWidget *child; int max_width; } Gn4Clamp;
typedef struct { GtkWidgetClass parent; } Gn4ClampClass;
G_DEFINE_TYPE(Gn4Clamp, gn4_clamp, GTK_TYPE_WIDGET)

static GtkSizeRequestMode gn4_clamp_request_mode(GtkWidget *widget) {
  (void)widget;
  return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH;
}

static void gn4_clamp_measure(GtkWidget *widget, GtkOrientation orientation,
                              int for_size, int *minimum, int *natural,
                              int *minimum_baseline, int *natural_baseline) {
  Gn4Clamp *self = (Gn4Clamp *)widget;
  if (orientation == GTK_ORIENTATION_VERTICAL)
    for_size = for_size < 0 ? self->max_width : MIN(for_size, self->max_width);
  gtk_widget_measure(self->child, orientation, for_size, minimum, natural,
                     minimum_baseline, natural_baseline);
  if (orientation == GTK_ORIENTATION_HORIZONTAL) {
    /* Preserve children's actual minimum; a max-width is not permission to
     * allocate an unshrinkable control below its minimum size. */
    *natural = MAX(*minimum, MIN(*natural, self->max_width));
  }
}

static void gn4_clamp_allocate(GtkWidget *widget, int width, int height, int baseline) {
  Gn4Clamp *self = (Gn4Clamp *)widget;
  int minimum = 0;
  gtk_widget_measure(self->child, GTK_ORIENTATION_HORIZONTAL, -1,
                     &minimum, NULL, NULL, NULL);
  int child_width = MIN(width, MAX(minimum, self->max_width));
  GtkAllocation allocation = {(width - child_width) / 2, 0, child_width, height};
  gtk_widget_size_allocate(self->child, &allocation, baseline);
}

static void gn4_clamp_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
  gtk_widget_snapshot_child(widget, ((Gn4Clamp *)widget)->child, snapshot);
}

static void gn4_clamp_dispose(GObject *object) {
  Gn4Clamp *self = (Gn4Clamp *)object;
  if (self->child) {
    gtk_widget_unparent(self->child);
    self->child = NULL;
  }
  G_OBJECT_CLASS(gn4_clamp_parent_class)->dispose(object);
}

static void gn4_clamp_class_init(Gn4ClampClass *klass) {
  GObjectClass *object = G_OBJECT_CLASS(klass);
  GtkWidgetClass *widget = GTK_WIDGET_CLASS(klass);
  object->dispose = gn4_clamp_dispose;
  widget->get_request_mode = gn4_clamp_request_mode;
  widget->measure = gn4_clamp_measure;
  widget->size_allocate = gn4_clamp_allocate;
  widget->snapshot = gn4_clamp_snapshot;
  gtk_widget_class_set_css_name(widget, "ermclamp");
}

static void gn4_clamp_init(Gn4Clamp *self) { self->max_width = 680; }

static GtkWidget *gn4_clamp_new(GtkWidget *child, int max_width) {
  Gn4Clamp *self = g_object_new(gn4_clamp_get_type(), NULL);
  self->child = child;
  self->max_width = max_width;
  gtk_widget_set_parent(child, GTK_WIDGET(self));
  return GTK_WIDGET(self);
}
#endif
