// Modified for the CUDA Driver API guest port of Rift Foundry.
#ifndef RIFT_GAME_H
#define RIFT_GAME_H
#define WIDTH 480
#define HEIGHT 270
#define FORWARD 1
#define BACK 2
#define LEFT 4
#define RIGHT 8
#define TURNL 16
#define TURNR 32
#define FIRE 64
#define USE 128
#define SPRINT 256
#define START 512
#define PAUSE 1024
#define MAP 2048
#define TOGGLE 4096
#define SIDE 25
#define CELLS (SIDE*SIDE)
#define LIGHTS 48
#define ENEMIES 12
#define SHOTS 32
#define ITEMS 7
#ifndef TRANSLATE
extern unsigned int pixels[WIDTH*HEIGHT];
extern int sounds, mode, indexed, show_map, ticks, hp, collected, frags, dir, feedback, prev;
extern int world[CELLS], light_count;
extern int lx[LIGHTS],ly[LIGHTS],radius[LIGHTS],tone[LIGHTS];
extern double px,py;
extern int alive[ENEMIES],cool[ENEMIES],hurt[ENEMIES],life[SHOTS],taken[ITEMS];
extern double ex[ENEMIES],ey[ENEMIES],bx[SHOTS],by[SHOTS],vx[SHOTS],vy[SHOTS];
void init_game(void);
void step_game(int keys, int turn);
void draw_game(void);
#define FIELD (SIDE*32)
extern unsigned int lightfield[FIELD*FIELD];
int load_lightfield(void);
int radiance(int x,int y);
int play(void);
void build_art(void);
#endif
#endif
