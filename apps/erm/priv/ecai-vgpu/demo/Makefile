CC ?= cc
CFLAGS ?= -O3
SDL_LIBS ?= -l:libSDL2-2.0.so.0
SRC = main.c driver.c native.c engine.c
HEADERS = game.h scene.h art.h world.h ui.h sdl2_abi.h
BIN = ../build/rift-guest
.PHONY: all verify smoke
all: $(BIN)
$(BIN): $(SRC) $(HEADERS)
	mkdir -p ../build
	$(CC) $(CFLAGS) -std=gnu11 -Wall -Wextra -ffp-contract=off $(SRC) -o $@ $(LDFLAGS) $(SDL_LIBS) -ldl -lm
verify: $(BIN)
	cd .. && ./build/rift-guest --verify
smoke: $(BIN)
	cd .. && SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy ECAI_SMOKE_FRAMES=12 ./build/rift-guest
