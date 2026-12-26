/* Probe Linux input metadata only. The greeter never opens an event stream. */
#ifndef ERM_DM_KEYBOARD_H
#define ERM_DM_KEYBOARD_H

#include <dirent.h>
#include <fcntl.h>
#include <linux/input.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

/* Sysfs prints the most significant word first. All the keys we check fit
 * in the last word on both 32-bit and 64-bit kernels. */
static bool erm_dm_last_word(int event, const char *attr, unsigned long long *word) {
  char buf[512];
  int file = openat(event, attr, O_RDONLY | O_CLOEXEC);
  if (file < 0) return false;
  ssize_t n = read(file, buf, sizeof buf - 1);
  close(file);
  if (n <= 0 || n == (ssize_t)sizeof buf - 1) return false;
  buf[n] = 0;
  if (buf[n - 1] == '\n') buf[n - 1] = 0;
  const char *hex = strrchr(buf, ' ');
  hex = hex ? hex + 1 : buf;
  size_t len = strspn(hex, "0123456789abcdefABCDEF");
  if (!len || len > 16 || hex[len]) return false;
  *word = strtoull(hex, NULL, 16);
  return true;
}

static bool erm_dm_has_keyboard(const char *input_dir) {
  /* Require the digit and Q–P rows plus common editing and letter keys.
   * A power button, touchscreen, media remote or numpad is insufficient. */
  const unsigned required = ((1u << (KEY_0 + 1)) - (1u << KEY_1)) |
                            ((1u << (KEY_P + 1)) - (1u << KEY_Q)) |
                            (1u << KEY_A) | (1u << KEY_S) |
                            (1u << KEY_ENTER) | (1u << KEY_BACKSPACE);
  DIR *inputs = opendir(input_dir);
  if (!inputs) return false;
  bool found = false;
  struct dirent *de;
  while (!found && (de = readdir(inputs))) {
    const char *name = de->d_name;
    if (strncmp(name, "event", 5) || !name[5]) continue;
    if (strspn(name + 5, "0123456789") != strlen(name + 5)) continue;
    /* uinput can report a USB bus. Do keep Bluetooth HID via virtual/misc/uhid. */
    char path[512];
    ssize_t n = readlinkat(dirfd(inputs), name, path, sizeof path - 1);
    if (n > 0) {
      path[n] = 0;
      if (strstr(path, "/devices/virtual/input/")) continue;
    }
    int event = openat(dirfd(inputs), name, O_DIRECTORY | O_RDONLY | O_CLOEXEC);
    if (event < 0) continue;
    unsigned long long keys, bus;
    found = erm_dm_last_word(event, "device/capabilities/key", &keys) &&
            (keys & required) == required &&
            erm_dm_last_word(event, "device/id/bustype", &bus) && bus != BUS_VIRTUAL;
    close(event);
  }
  closedir(inputs);
  return found;
}

/* Manual display is always available. Only the hardware-dependent case
 * needs a recheck while the entry remains focused. */
enum erm_dm_keyboard_policy { DM_KB_SHOW, DM_KB_MANUAL, DM_KB_ATTACHED };

static enum erm_dm_keyboard_policy erm_dm_keyboard_policy(const char *setting,
                                                          const char *input_dir) {
  if (setting && (!strcmp(setting, "1") || !strcasecmp(setting, "true"))) return DM_KB_SHOW;
  if (setting && (!strcmp(setting, "0") || !strcasecmp(setting, "false"))) return DM_KB_MANUAL;
  return erm_dm_has_keyboard(input_dir) ? DM_KB_ATTACHED : DM_KB_SHOW;
}
#endif
