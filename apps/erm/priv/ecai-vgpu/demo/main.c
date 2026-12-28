// SPDX-License-Identifier: Apache-2.0
// Rift Foundry guest port. Adapted original native replay and fingerprints.
#define _POSIX_C_SOURCE 200809L
#include "game.h"
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>


extern int recoil, flash, ping, message, hitmark, stride, target, backend_hint;

enum { FRAMES = 720 };
static const struct { int key, duration; } route[] = {
    {FORWARD,48}, {LEFT,108}, {RIGHT,216}, {LEFT,108}, {FORWARD,65},
    {RIGHT,24}, {FORWARD,56}, {LEFT,24}, {FORWARD,70}, {USE,1}
};

/* START enters play without advancing the game clock. Each subsequent
 * input advances exactly one tick. No enemy or item state is patched. */
static int input(int tick) {
    for (size_t i=0; i<sizeof route/sizeof route[0]; ++i) {
        if (tick < route[i].duration) return SPRINT | FIRE | route[i].key;
        tick -= route[i].duration;
    }
    fprintf(stderr,"Replay route ended early\n");
    exit(1);
}

/* Rolling FNV-1a fingerprints over full native bytes. These compare the
 * two paths on the same build. They are not cryptographic attestations. */
#define OFFSET UINT64_C(14695981039346656037)
static uint64_t append(uint64_t h, const void *ptr, size_t size) {
    const unsigned char *p = ptr;
    for (size_t i=0; i<size; ++i) h = (h ^ p[i]) * UINT64_C(1099511628211);
    return h;
}

static uint64_t state_hash(uint64_t h) {
    /* Omit the implementation selector and immutable level data. */
    const int scalars[] = {
        mode, ticks, hp, collected, frags, dir, sounds, show_map, feedback,
        prev, recoil, flash, ping, message, hitmark, stride, target, backend_hint
    };
#define RECORD(x) h = append(h, &(x), sizeof(x))
    RECORD(scalars); RECORD(px); RECORD(py);
    RECORD(alive); RECORD(cool); RECORD(hurt); RECORD(ex); RECORD(ey);
    RECORD(life); RECORD(bx); RECORD(by); RECORD(vx); RECORD(vy); RECORD(taken);
#undef RECORD
    return h;
}

static int verify(void) {
    static uint64_t states[FRAMES], frames[FRAMES];
    indexed=0;
    for (int y=0; y<FIELD; y++) for (int x=0; x<FIELD; x++) {
        unsigned direct=(unsigned)radiance(x,y);
        if(lightfield[y*FIELD+x]!=direct) {
            fprintf(stderr,"Light mismatch at (%d,%d)\n", x,y);
            return 1;
        }
    }
    fprintf(stderr,"Verified %d light samples against direct calculation\n",FIELD*FIELD);
    for(int pass=0;pass<2;pass++) {
        init_game();
        indexed=pass;
        step_game(START,0);
        uint64_t state=OFFSET, frame=OFFSET;
        for(int i=0;i<FRAMES;i++) {
            step_game(input(i),0);
            if(ticks!=i+1 || hp<=0 || indexed!=pass ||
               (i+1<FRAMES ? mode!=1 : (mode!=3 || collected!=3 || !(sounds&64)))) {
                fprintf(stderr,"Replay diverged at tick %d\n",i+1);
                return 1;
            }
            uint64_t after=state_hash(state);
            memset(pixels,pass?0xa4:0x5b,sizeof pixels);
            draw_game();
            if(indexed!=pass || state_hash(state)!=after) {
                fprintf(stderr,"Drawing changed simulation at tick %d\n",i+1);
                return 1;
            }
            state=after;
            frame=append(frame,pixels,sizeof pixels);
            if(pass && (states[i]!=state || frames[i]!=frame)) {
                fprintf(stderr,"Replay mismatch at tick %d\n",i+1);
                return 1;
            }
            states[i]=state;
            frames[i]=frame;
        }
    }
    printf("RIFT_VERIFY_OK ticks=%d state=%016" PRIx64 " framebuffer=%016" PRIx64 "\n",
           FRAMES,states[FRAMES-1],frames[FRAMES-1]);
    return fflush(stdout) || ferror(stdout);
}

int main(int argc, char **argv) {
    int check=argc==2 && !strcmp(argv[1],"--verify");
    if(argc!=1 && !check) {
        int help=argc==2 && !strcmp(argv[1],"--help");
        fprintf(help?stdout:stderr,
            "Run from the directory containing lighting.ptx\n"
            "Usage: %s [--verify]\n",argv[0]);
        return help?0:2;
    }
    // The level and lights are constant across replays and retries.
    init_game();
    if(!load_lightfield())return 1;
    return check ? verify() : play();
}
