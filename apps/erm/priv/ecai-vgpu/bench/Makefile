CC ?= cc
CFLAGS ?= -O3
.PHONY: all clean
all: ../build/ptx-bench
../build/ptx-bench: main.c fixture.h
	mkdir -p ../build
	$(CC) $(CFLAGS) -ffp-contract=off -fno-fast-math -std=gnu11 -Wall -Wextra main.c -o $@ $(LDFLAGS) -ldl -lm
clean:
	rm -f ../build/ptx-bench
