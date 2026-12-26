/* Synthetic sysfs tree. No display server, privileged devices or GTK needed. */
#define _GNU_SOURCE
#include "../../c_src/erm_dm_keyboard.h"
#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <sys/stat.h>

static void attribute(const char *path, const char *value) {
  FILE *f = fopen(path, "w");
  assert(f);
  assert(fputs(value, f) >= 0);
  assert(fclose(f) == 0);
}

int main(void) {
  char tmp[] = "/tmp/erm-dm-input-XXXXXX";
  assert(mkdtemp(tmp) && chdir(tmp) == 0);
  assert(!erm_dm_has_keyboard("missing"));
  assert(erm_dm_keyboard_policy(NULL, "missing") == DM_KB_SHOW);
  assert(!erm_dm_has_keyboard("."));
  assert(erm_dm_keyboard_policy("auto", ".") == DM_KB_SHOW);
  assert(erm_dm_keyboard_policy("0", ".") == DM_KB_MANUAL);
  assert(erm_dm_keyboard_policy("FALSE", ".") == DM_KB_MANUAL);
  const char *dirs[] = {"devices", "devices/virtual", "devices/virtual/input",
                        "devices/virtual/misc", "devices/virtual/misc/uhid",
                        "keyboard", "keyboard/device", "keyboard/device/id",
                        "keyboard/device/capabilities"};
  size_t count = sizeof dirs / sizeof *dirs;
  for (size_t i = 0; i < count; i++) assert(mkdir(dirs[i], 0700) == 0);
  assert(symlink("missing", "event0") == 0); /* Device removed during discovery. */
  assert(symlink("keyboard", "event12") == 0);
  const char *bus = "keyboard/device/id/bustype";
  const char *keys = "keyboard/device/capabilities/key";
  attribute(bus, "0003\n");
  assert(!erm_dm_has_keyboard("."));
  attribute(keys, "100000 0\n"); /* Power */
  assert(!erm_dm_has_keyboard("."));
  attribute(keys, "400000000000000 0 0 0 0 0\n"); /* Touch */
  assert(!erm_dm_has_keyboard("."));
  attribute(keys, "ffffffffffffffff 10004ffc\n"); /* Digits and editing only */
  assert(!erm_dm_has_keyboard("."));
  attribute(keys, "-1\n");
  assert(!erm_dm_has_keyboard("."));
  attribute(keys, "402000000 3803078f800d001 feffffdfffefffff fffffffffffffffe\n");
  assert(erm_dm_has_keyboard("."));
  assert(erm_dm_keyboard_policy(NULL, ".") == DM_KB_ATTACHED);
  assert(erm_dm_keyboard_policy("auto", ".") == DM_KB_ATTACHED);
  assert(erm_dm_keyboard_policy("1", ".") == DM_KB_SHOW);
  assert(erm_dm_keyboard_policy("True", ".") == DM_KB_SHOW);
  assert(erm_dm_keyboard_policy("0", ".") == DM_KB_MANUAL);
  attribute(bus, "0011\n"); /* i8042, 32-bit bitmap */
  attribute(keys, "feffffdf ffefffff ffffffff fffffffe\n");
  assert(erm_dm_has_keyboard("."));
  attribute(bus, "0006\n");
  assert(!erm_dm_has_keyboard("."));
  attribute(bus, "0003\n"); /* A virtual device posing as USB */
  assert(unlink("event12") == 0);
  assert(symlink("../../../keyboard", "devices/virtual/input/event12") == 0);
  assert(symlink("./devices/virtual/input/event12", "event12") == 0);
  assert(!erm_dm_has_keyboard("."));
  assert(unlink("event12") == 0);
  assert(unlink("devices/virtual/input/event12") == 0);
  attribute(bus, "0005\n"); /* Bluetooth HID */
  assert(symlink("../../../../keyboard", "devices/virtual/misc/uhid/event12") == 0);
  assert(symlink("./devices/virtual/misc/uhid/event12", "event12") == 0);
  assert(erm_dm_has_keyboard("."));
  assert(unlink("event12") == 0);
  assert(!erm_dm_has_keyboard("."));
  assert(erm_dm_keyboard_policy(NULL, ".") == DM_KB_SHOW);
  assert(unlink("devices/virtual/misc/uhid/event12") == 0);
  assert(unlink("event0") == 0);
  assert(unlink(keys) == 0);
  assert(unlink(bus) == 0);
  while (count) assert(rmdir(dirs[--count]) == 0);
  assert(chdir("/") == 0 && rmdir(tmp) == 0);
  return 0;
}
