/* The dock must not depend on the width of a nested widget or popup. */
#include "../../c_src/gtknode4/erm_keyboard_area.h"
#undef NDEBUG
#include <assert.h>

static void check(int w, int h, int top, int client) {
  ErmKeyboardArea a = erm_keyboard_area(w, h, top, client);
  assert(a.height >= 150 && a.height <= h * 56 / 100);
  assert(a.y == 0 || a.y + a.height == h);
  assert(a.inset_top >= 0 && a.inset_bottom >= 0);
  assert(!a.inset_top || !a.inset_bottom);
  int start = top + a.inset_top, end = top + client - a.inset_bottom;
  assert(end - start >= (client < 60 ? client : 60));
  assert(start >= a.y + a.height || end <= a.y);
}

int main(void) {
  /* Full-height phone, floating picker and a clock near either panel edge. */
  ErmKeyboardArea a = erm_keyboard_area(360,640,0,640);
  assert(a.y == 346 && a.height == 294 && a.inset_bottom == 294);
  a = erm_keyboard_area(1920,1080,40,566);
  assert(a.y > 0 && !a.inset_bottom && !a.inset_top);
  a = erm_keyboard_area(1366,768,38,566);
  assert(a.y > 0 && a.inset_bottom == 158);
  a = erm_keyboard_area(1366,768,164,566);
  assert(a.y == 0 && a.inset_top == 158);
  a = erm_keyboard_area(640,360,24,312);
  assert(a.height >= 180 && a.y - 24 >= 150);
  for (int h=320; h<=2160; h+=17)
    for (int top=0; top<=h-120; top+=19)
      for (int client=120; client<=h-top; client+=23) {
        check(360,h,top,client);
        check(1920,h,top,client);
      }
  return 0;
}
