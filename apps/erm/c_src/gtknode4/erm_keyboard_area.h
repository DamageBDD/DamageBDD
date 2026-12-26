#ifndef ERM_KEYBOARD_AREA_H
#define ERM_KEYBOARD_AREA_H

/* Monitor-relative logical pixels. Reserve only the intersection with the
 * active client, without changing desktop struts or the window geometry. */
typedef struct {
  int y, height, inset_top, inset_bottom;
} ErmKeyboardArea;

static inline ErmKeyboardArea erm_keyboard_area(int width, int height, int top, int client) {
  /* Leave room for search and results on rotated phones. */
  int percent = height < 480 ? 56 : width > height ? 42 : 46;
  int keys = height * percent / 100;
  int bottom = top + client;
  /* If a shallow search window straddles both possible edges, trim
   * the keys before allowing the input row to disappear. */
  int usable = client < 152 ? client : 152;
  int clearance = bottom > height - top ? bottom : height - top;
  int limit = clearance - usable;
  int minimum = height < 480 ? 150 : 204;
  if (limit < minimum) limit = minimum;
  if (keys > limit) keys = limit;
  int cover_bottom = bottom - (height - keys);
  int cover_top = keys - top;
  if (cover_bottom < 0) cover_bottom = 0;
  if (cover_top < 0) cover_top = 0;
  /* Bottom is the default. A low floating window can use the opposite
   * edge without being moved, even if the WM owns its position. */
  if (cover_top < cover_bottom)
    return (ErmKeyboardArea){0, keys, cover_top, 0};
  return (ErmKeyboardArea){height - keys, keys, 0, cover_bottom};
}
#endif
