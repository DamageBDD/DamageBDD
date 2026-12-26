/* Monitor and animation checks independent of a running desktop. */
#include "../../c_src/erm_dm_layout.h"
#undef NDEBUG
#include <assert.h>

static void check(int w, int h, int dock) {
  ErmDmLayout a = erm_dm_layout(w, h, 1);
  assert(a.keyboard_height == dock);
  assert(a.keyboard_height + a.field_height == h);
  assert(a.field_height >= 110);
  assert(a.field_width <= w && a.field_width <= 800 && a.field_width >= 300);
  assert(a.keyboard_height / 5 >= 39);
  ErmDmLayout hidden = erm_dm_layout(w, h, 0);
  assert(hidden.field_width == a.field_width);
  assert(hidden.field_height == h && hidden.keyboard_height == 0);
}

int main(void) {
  check(320, 568, 284);
  check(360, 640, 320);
  check(720 / 2, 1440 / 2, 360);
  check(568, 320, 198);
  check(640, 360, 223);
  check(800, 1280, 640);
  check(1200, 1920, 960);
  check(1366, 768, 422);
  check(1920, 1080, 594);
  assert(erm_dm_slide(0) == 1.0);
  assert(erm_dm_slide(ERM_DM_SLIDE_US / 2) == 0.125);
  for (int t = 1; t <= ERM_DM_SLIDE_US; t += 1000)
    assert(erm_dm_slide(t) < erm_dm_slide(t - 1));
  assert(erm_dm_slide(ERM_DM_SLIDE_US) == 0.0);
  assert(erm_dm_slide(ERM_DM_SLIDE_US + 16000) == 0.0);
  return 0;
}
