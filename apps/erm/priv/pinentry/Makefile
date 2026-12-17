PREFIX ?= /usr/local
LIBEXECDIR ?= $(PREFIX)/libexec
PKG_CONFIG ?= pkg-config
CFLAGS ?= -O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2
WARN = -std=c11 -Wall -Wextra -Wpedantic
ASSUAN_CFLAGS = $(shell $(PKG_CONFIG) --cflags libassuan)
ASSUAN_LIBS = $(shell $(PKG_CONFIG) --libs libassuan)

.PHONY: all clean install test
all: erm-pinentry

erm-pinentry: erm-pinentry.c
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(ASSUAN_CFLAGS) -o $@ $< $(LDFLAGS) $(ASSUAN_LIBS)

install: erm-pinentry
	install -d -m 0755 "$(DESTDIR)$(LIBEXECDIR)"
	install -m 0755 erm-pinentry "$(DESTDIR)$(LIBEXECDIR)/erm-pinentry"
	ln -sfn erm-pinentry "$(DESTDIR)$(LIBEXECDIR)/erm-askpass"

test: erm-pinentry
	python3 test.py

clean:
	rm -f erm-pinentry
