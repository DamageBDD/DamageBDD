/* Exercise the same renderer helpers used by the launcher and window list. */
#define main gtknode4_main
#include "gtknode4.c"
#undef main
#include <assert.h>

int main(void) {
  gtk_init();
  GtkButton *button = GTK_BUTTON(g_object_ref_sink(gtk_button_new_with_label("Plain")));
  assert(!gn4_button_image(button) && !strcmp(gn4_button_text(button), "Plain"));
  Gn4Options opts = {.label = "ERM Workbench", .icon_position = "top",
                     .icon_name = "no-such-erm-icon-for-this-test"};
  gn4_icon_button(button, &opts);
  GtkImage *icon = GTK_IMAGE(gn4_button_image(button));
  assert(icon && !strcmp(gtk_image_get_icon_name(icon), "application-x-executable-symbolic"));
  assert(!strcmp(gn4_button_text(button), opts.label));
  assert(gtk_label_get_lines(gn4_button_caption(button)) == 2);
  opts.icon_position = "start";
  opts.label = "One very long title that should never widen the window list\nWorkspace 1";
  gn4_icon_button(button, &opts);
  GtkWidget *child = gtk_button_get_child(button);
  assert(gtk_orientable_get_orientation(GTK_ORIENTABLE(child)) == GTK_ORIENTATION_HORIZONTAL);
  int minimum;
  gtk_widget_measure(GTK_WIDGET(button), GTK_ORIENTATION_HORIZONTAL, -1, &minimum, NULL, NULL, NULL);
  assert(minimum < 300 && !strcmp(gn4_button_text(button), opts.label));
  gn4_button_set_text(button, "New title");
  assert(gn4_button_image(button) && !strcmp(gn4_button_text(button), "New title"));
  gtk_button_set_icon_name(button, "go-home-symbolic");
  assert(gn4_button_image(button) && !gn4_button_caption(button));
  g_object_unref(button);
  puts("ok - GTKGS icon fallback, caption, ellipsis and button reuse");
  return 0;
}
