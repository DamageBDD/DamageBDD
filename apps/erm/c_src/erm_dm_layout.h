/* Logical pixels, after display scaling. The credential row is bounded for
 * readability. The five keyboard rows always share the full output width. */
#ifndef ERM_DM_LAYOUT_H
#define ERM_DM_LAYOUT_H

typedef struct {
  int field_width;
  int field_height;
  int keyboard_height;
} ErmDmLayout;

static inline ErmDmLayout erm_dm_layout(int width, int height, int visible) {
  int inset = width < 480 ? 8 : 24;
  int field = width > inset * 2 ? width - inset * 2 : width;
  if (field > 800) field = 800;
  /* Leave more room for fingers when the short edge is vertical. */
  int portion = height < 480 ? 62 : width > height ? 55 : 50;
  int dock = visible ? height * portion / 100 : 0;
  return (ErmDmLayout){field, height - dock, dock};
}

/* Cubic ease-out. Keep keyboard input live from the first frame. */
#define ERM_DM_SLIDE_US 210000
static inline double erm_dm_slide(long long elapsed_us) {
  if (elapsed_us <= 0) return 1.0;
  if (elapsed_us >= ERM_DM_SLIDE_US) return 0.0;
  double remaining = 1.0 - (double)elapsed_us / ERM_DM_SLIDE_US;
  return remaining * remaining * remaining;
}
#endif
