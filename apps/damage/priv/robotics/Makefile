CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Werror
apitor_guard: apitor_guard.c
	$(CC) $(CFLAGS) $(shell pkg-config --cflags libsystemd) -o $@ $< $(shell pkg-config --libs libsystemd)
clean:
	rm -f apitor_guard
