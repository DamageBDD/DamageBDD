// Modified for the CUDA Driver API guest port of Rift Foundry.
// SPDX-License-Identifier: Apache-2.0
// Fixed 60 Hz simulation. Only horizontal movement affects the camera.
#include "game.h"
#ifndef TRANSLATE
#include <math.h>
#include <stdlib.h>
#endif
#include "world.h"

unsigned int pixels[WIDTH*HEIGHT];
int sounds, mode, indexed, show_map, ticks, hp, collected, frags, dir, feedback, prev;
int recoil, flash, ping, message, hitmark, stride, target, backend_hint;
double px,py;
int alive[ENEMIES],cool[ENEMIES],hurt[ENEMIES],life[SHOTS],taken[ITEMS];
double ex[ENEMIES],ey[ENEMIES],bx[SHOTS],by[SHOTS],vx[SHOTS],vy[SHOTS];
double sx[ENEMIES]={12.5, 10.2,15.7, 5.2,19.8, 2.5,22.5, 11.5,16.4, 8.8, 11.5,14.6};
double sy[ENEMIES]={17.6,14.2,13.4,17.5,17.5, 12.4,11.5,8.6, 5.4,4.8, 2.6,3.8};
double ix[ITEMS]={3.5,21.5,12.5, 3.5,21.5,12.5, 6.5};
double iy[ITEMS]={17.5,17.5,4.5, 8.5, 8.5, 12.5,5.5};
int light_count;
int lx[LIGHTS],ly[LIGHTS],radius[LIGHTS],tone[LIGHTS];
double trig[4096];
int imin(int a,int b){return a<b?a:b;}
int imax(int a,int b){return a>b?a:b;}
int clampi(int a,int b,int c){return imin(c,imax(a,b));}
double sq(double n){return n*n;}
double dist2(double x,double y,double u,double v){return sq(x-u)+sq(y-v);}
int cell(double x,double y){
    if(x<0 || y<0 || x>=SIDE || y>=SIDE)return 1;
    return world[(int)y*SIDE+(int)x];
}
int fits(double x,double y,double r){
    return !cell(x-r,y-r)&&!cell(x+r,y-r)&&!cell(x-r,y+r)&&!cell(x+r,y+r);
}
double sn(int a){return trig[a&4095];}
double cs(int a){return trig[(a+1024)&4095];}
void addlight(double x,double y,int r,int blue){
    if(light_count>=LIGHTS)return;
    int i=light_count++;
    lx[i]=(int)(x*32); ly[i]=(int)(y*32); radius[i]=r*32; tone[i]=blue;
}
#include "art.h"
#ifndef TRANSLATE
void sky_art(void);
#endif
void init_game(void){
    mode=0; px=12.5; py=21.5; dir=3072; ticks=0; hp=100;
    show_map=0; indexed=1; recoil=0; flash=0; ping=0; message=0;
    collected=0; frags=0; prev=0; sounds=0; feedback=0; hitmark=0;
    stride=0; target=0; backend_hint=0;
    for(int i=0;i<4096;i++) trig[i]=sin(i*6.283185307179586/4096.0);
    for(int i=0;i<ENEMIES;i++){
        alive[i]=(i>=10?5:3); hurt[i]=0; cool[i]=70+((i*29)%95);
        ex[i]=sx[i];ey[i]=sy[i];
    }
    for(int i=0;i<SHOTS;i++){life[i]=0;bx[i]=0;by[i]=0;vx[i]=0;vy[i]=0;}
    for(int i=0;i<ITEMS;i++)taken[i]=0;
    light_count=0;
    for(int i=0;i<3;i++) addlight(ix[i],iy[i],4,1);
    for(int i=0;i<CELLS;i++) if(world[i]==3) addlight(i%SIDE+0.5,i/SIDE+0.5,3,0);
    addlight(12.5,0.5,5,1);
    addlight(2.5,5.5,3,0); addlight(22.5,5.5,3,0);
    addlight(9.5,16.5,3,0); addlight(15.5,16.5,3,0);
    addlight(12.5,21,2,1); addlight(3.5,22,3,0); addlight(21.5,22,3,0);
    if(!art_ready)sky_art();
    build_art();
}
// DDA returns distance in units of the (possibly unnormalized) direction
// vector. The outer ring of the map is solid. The same rays gate enemy fire.
int sidehit, material;
double cast_ray(double x,double y,double dx,double dy){
    int a=(int)x,b=(int)y, ax=dx<0?-1:1,ay=dy<0?-1:1;
    double u=dx==0?1e20:fabs(1.0/dx),v=dy==0?1e20:fabs(1.0/dy);
    double tx=(dx<0?x-a:a+1-x)*u,ty=(dy<0?y-b:b+1-y)*v, d=0;
    for(int k=0;k<2*SIDE;k++){
        if(tx<ty){a+=ax;d=tx;tx+=u;sidehit=0;}
        else {b+=ay;d=ty;ty+=v;sidehit=1;}
        material=world[b*SIDE+a]; if(material) return d;
    }
    return 100;
}
void notice(int type){message=type;feedback=100;}
void fire_bolt(int i,double dx,double dy,double d){
    for(int k=0;k<SHOTS;k++)if(!life[k]){
        double speed=i>=10?0.082:0.060;
        life[k]=190; bx[k]=ex[i];by[k]=ey[i];
        vx[k]=dx/d*speed;vy[k]=dy/d*speed;
        break;
    }
}
void shoot(void){
    double dx=cs(dir),dy=sn(dir);
    int best=-1;
    double closest=cast_ray(px,py,dx,dy);
    for(int i=0;i<ENEMIES;i++) if(alive[i]){
        double ux=ex[i]-px,uy=ey[i]-py,z=ux*dx+uy*dy;
        if(z>0 && z<closest && fabs(ux*dy-uy*dx)<0.34+z*0.025){
            if(cast_ray(px,py,ux,uy)>1.0){best=i;closest=z;}
        }
    }
    recoil=10;sounds|=1;
    if(best>=0){
        hurt[best]=7; hitmark=6; alive[best]--; sounds|=2;
        if(!alive[best]){frags++; sounds|=4;hurt[best]=17;}
    }
}
void enemy_tick(void){
    for(int i=0;i<ENEMIES;i++){
        if(hurt[i])hurt[i]--;
        if(!alive[i])continue;
        double dx=px-ex[i],dy=py-ey[i], d=sqrt(dx*dx+dy*dy);
        if(d>9.0||d<0.001||cast_ray(ex[i],ey[i],dx,dy)<1.0)continue;
        if(cool[i]>0)cool[i]--;
        if(!cool[i]){
            fire_bolt(i,dx,dy,d);
            cool[i]=(i>=10?80:126)+i*3;
        }
        double speed=d>3.4?0.012:d<1.7?-0.023:0;
        double sway=sn(ticks*12+i*512)*0.008;
        double a=ex[i]+(speed*dx+sway*dy)/d, b=ey[i]+(speed*dy-sway*dx)/d;
        if(fits(a,ey[i],0.21))ex[i]=a;
        if(fits(ex[i],b,0.21))ey[i]=b;
    }
    for(int i=0;i<SHOTS;i++)if(life[i]){
        bx[i]+=vx[i];by[i]+=vy[i];life[i]--;
        if(cell(bx[i],by[i]))life[i]=0;
        else if(dist2(px,py,bx[i],by[i])<0.075){
            life[i]=0;
            if(!flash){ flash=16; hp=imax(0,hp-10);sounds|=8; }
        }
    }
    if(hp<=0)mode=4;
}
void step_game(int keys,int turn){
    int down=keys&~prev;
    prev=keys; sounds=0;
    if(down&TOGGLE){indexed=!indexed;backend_hint=75;}
    if(mode!=1){
        if(mode==2){if(down&(PAUSE|START))mode=1;}
        else if(down&START){
            if(mode>=3){int save=indexed;init_game(); indexed=save;}
            mode=1;prev=keys; sounds=32;
        }
        return;
    }
    if(down&PAUSE){mode=2;return;}
    if(down&MAP)show_map=!show_map;
    ticks++;
    if(feedback)feedback--;
    if(backend_hint)backend_hint--;
    if(recoil)recoil--;
    if(flash)flash--;
    if(ping)ping--;
    if(hitmark)hitmark--;
    int f=!!(keys&FORWARD)-!!(keys&BACK),s=!!(keys&RIGHT)-!!(keys&LEFT);
    dir=(dir+clampi(turn,-1024,1024)+25*(!!(keys&TURNR)-!!(keys&TURNL)))&4095;
    double speed=(keys&SPRINT?0.083:0.055)*(f&&s?0.70710678:1.0);
    double x=px+(f*cs(dir)-s*sn(dir))*speed,y=py+(f*sn(dir)+s*cs(dir))*speed;
    if(fits(x,py,0.2))px=x;
    if(fits(px,y,0.2))py=y;
    if(f||s)stride=(stride+(keys&SPRINT?194:144))&4095;
    if((keys&FIRE)&&!recoil)shoot();
    double nearest=1e9;target=3;
    for(int i=0;i<ITEMS;i++)if(!taken[i]){
        double d=dist2(ix[i],iy[i],px,py);
        if(d<0.5 && (i<3||hp<100)){
            taken[i]=1; sounds|=16;ping=14;
            if(i<3){collected++;notice(collected<3?1:2);}
            else {hp=imin(100,hp+35);notice(3);}
        }else if(i<3 && d<nearest){target=i; nearest=d;}
    }
    if(down&USE){
        if(dist2(px,py,12.5,1.0)<2.8){
            if(collected==3){mode=3;sounds|=64;return;}
            notice(4);
        }else notice(5);
    }
    enemy_tick();
}


#include "scene.h"
#include "ui.h"
