CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror -fstack-protector-strong -D_FORTIFY_SOURCE=2
PKG_CONFIG ?= pkg-config
TARGET ?= ../priv/erm_greetd_auth
TTY_TARGET ?= ../priv/erm_tty_owner

.PHONY: all clean
all: $(TARGET) $(TTY_TARGET)

$(TARGET): erm_greetd_auth.c erm_dm_keyboard.h erm_dm_layout.h gtknode4/erm_virtual_keyboard.h
	mkdir -p $(dir $(TARGET))
	$(CC) $(CFLAGS) $(shell $(PKG_CONFIG) --cflags gtk4) $< -o $@ $(shell $(PKG_CONFIG) --libs gtk4)
	chmod 0755 $@

$(TTY_TARGET): erm_tty_owner.c
	mkdir -p $(dir $(TTY_TARGET))
	$(CC) $(CFLAGS) $< -o $@
	chmod 0755 $@

clean:
	rm -f $(TARGET) $(TTY_TARGET)
