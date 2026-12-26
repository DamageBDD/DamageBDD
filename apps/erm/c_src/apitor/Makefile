# Development installs under the app's priv. Userspace builds set APITOR_BINDIR
# to the final relx directory, which may already contain a cached port.
CC ?= cc
PKG_CONFIG ?= pkg-config
CFLAGS ?= -O2 -fstack-protector-strong
APITOR_BINDIR ?= ../../priv/bin
export APITOR_BINDIR

.PHONY: all check clean
all: erm_apitor.c check
	@set -eu; \
	out="$$APITOR_BINDIR/erm_apitor"; \
	mkdir -p -- "$$APITOR_BINDIR"; \
	tmp=$$(mktemp "$$out.XXXXXXXX"); \
	trap 'rm -f -- "$$tmp"' EXIT; \
	trap 'exit 1' HUP INT TERM; \
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -Wall -Wextra -Werror \
		$$($(PKG_CONFIG) --cflags gio-2.0 glib-2.0) $< -o "$$tmp" \
		$(LDFLAGS) $$($(PKG_CONFIG) --libs gio-2.0 glib-2.0) $(LDLIBS) -UERM_APITOR_TEST; \
	chmod 0755 "$$tmp"; \
	mv -fT -- "$$tmp" "$$out"; \
	echo "Built $$out"

# The desktop ships the production port even on hosts without a radio.
# Only build tools and headers are required. Never start BlueZ in the build.
check:
	@command -v "$(firstword $(CC))" >/dev/null 2>&1 && \
	    $(PKG_CONFIG) --exists gio-2.0 glib-2.0 || { \
	    echo 'ECAI Robotics Lab requires a C compiler, pkg-config and GLib/GIO development files.' >&2; \
	    exit 1; \
	}

clean:
	rm -f -- "$$APITOR_BINDIR/erm_apitor"
