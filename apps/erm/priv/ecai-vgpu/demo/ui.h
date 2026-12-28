// Modified for the CUDA Driver API guest port of Rift Foundry.
// Five-column glyphs, least significant bit at the top. ASCII 32..90.
int typeface[59*5]={
0,0,0,0,0, 0,0,95,0,0, 0,7,0,7,0, 20,127,20,127,20,
36,42,127,42,18, 99,19,8,100,99, 54,73,85,34,80, 0,5,3,0,0,
0,28,34,65,0, 0,65,34,28,0, 20,8,62,8,20, 8,8,62,8,8, 0,80,48,0,0,
8,8,8,8,8, 0,96,96,0,0, 96,16,8,4,3,
62,81,73,69,62, 0,66,127,64,0, 98,81,73,73,70, 34,65,73,73,54,
24,20,18,127,16, 39,69,69,69,57, 62,73,73,73,50, 1,113,9,5,3,
54,73,73,73,54, 38,73,73,73,62, 0,54,54,0,0, 0,86,54,0,0,
8,20,34,65,0, 20,20,20,20,20, 65,34,20,8,0, 2,1,81,9,6, 62,65,93,85,30,
126,17,17,17,126, 127,73,73,73,54, 62,65,65,65,34, 127,65,65,34,28,
127,73,73,73,65, 127,9,9,9,1, 62,65,73,73,122, 127,8,8,8,127,
65,65,127,65,65, 32,64,64,64,63, 127,8,20,34,65, 127,64,64,64,64,
127,2,12,2,127, 127,4,8,16,127, 62,65,65,65,62, 127,9,9,9,6,
62,65,81,33,94, 127,9,25,41,70, 70,73,73,73,49, 1,1,127,1,1,
63,64,64,64,63, 31,32,64,32,31, 127,32,24,32,127, 99,20,8,20,99,
7,8,112,8,7, 97,81,73,69,67
};
void glyph(int x,int y,int c,int s,int col){
    if(c<32||c>90)return;
    for(int a=0;a<5;a++)for(int b=0;b<7;b++)
        if(typeface[(c-32)*5+a]&(1<<b))box(x+a*s,y+b*s,s,s,col);
}
int letters(const char *str){
    int n=0;while(str[n])n++;return n;
}
void label(int x,int y,const char *str,int s,int col){
    for(int i=0;str[i];i++)glyph(x+i*6*s,y,str[i],s,col);
}
void centered(int y,const char *str,int s,int col){
    label((WIDTH-(6*letters(str)-1)*s)/2,y,str,s,col);
}
void number(int x,int y,int value,int digits,int s,int c){
    for(int i=digits-1;i>=0;i--){
        glyph(x+i*6*s,y,48+value%10,s,c);value=value/10;
    }
}
void veil(int x,int y,int w,int h,int c,int opacity){
    for(int j=y;j<y+h;j++)for(int i=x;i<x+w;i++)
        dot(i,j,mixc(pixels[j*WIDTH+i],c,opacity));
}
// Foreshortened rail assembly, drawn from back to front.
void weapon(void){
    int x=240+(int)(sn(stride)*5), y=202+(int)(sn(stride*2)*2)+recoil;
    if(recoil>6){
        int r=4*(recoil-5);
        diamond(x,y-19,r*2,r*3,0xfe6326);
        diamond(x,y-23,r,r*3,0xffcc57);
        diamond(x,y-21,r/2,r*2,0xfff2ba);
        for(int a=0;a<8;a++){
            int dir0=(a+1)*229+2048;
            line(x,y-9,x+(int)(cs(dir0)*r*4),y-10+(int)(sn(dir0)*r*4),PALE);
        }
    }
    for(int j=0;j<93;j++){
        int w=14+j*5/7;
        box(x-w,y+j-12,w*2+1,1,0x0c0e19);
        box(x-w+4,y+j-12,w*2-7,1,0x333341);
        box(x-w+8,y+j-12,w*2-15,1,0x191a26);
        if(j<29){
            box(x-11,y+j-12,23,1,(j%5==0?0x966b52:0x434554));
            box(x-5,y+j-12,11,1,INK);
            box(x-2,y+j-12,5,1,(j%5?AQUA:0x126573));
        }
    }
    for(int s=-1;s<=1;s+=2){
        for(int j=0;j<94;j++){
            int w=17+j*7/10, a=9+j*4/10;
            int k=s<0?x-w:x+a;
            int t=y+j-6;
            box(k,t,w-a+1,1,INK);
            if(j>2&&j<44)box(k+1,t,w-a-2,1,j%8<2?0x53303a:0xda471c);
            if(j>4&&j<37)box(k+3,t,w-a-6,1,j%8<2?0xc44516:0xffb440);
            if(j>=44){
                box(k+2,t,w-a-3,1,0x6f6571);
                box(k+4,t,w-a-7,1,j<49?PALE:0xb9ac99);
                if(j>=54&&j<74)box(k+7,t,w-a-13,1,j%7<4?INK:0x65606a);
            }
        }
        int a=x+14*s;
        box(a-3,y-18,7,14,INK);box(a-2,y-16,5,8,0x786f71);
        box(a-1,y-16,3,5,AQUA);
        line(x+20*s,y+2,x+47*s,y+37,0xaca099);
        line(x+26*s,y+13,x+46*s,y+39,0x80808a);
    }
    for(int i=0;i<63;i++){
        int w=10+imin(19,i/2);
        box(x-w,y+13+i,2*w+1,1,INK);
        if(i>2)box(x-w+2,y+13+i,w*2-3,1,i<8?0x918587:STEEL);
        if(i>6)box(x-w+5,y+13+i,w*2-9,1,0x292938);
        if(i>11)box(x-w+7,y+13+i,w*2-13,1,INK);
    }
    diamond(x,y+36,12,12,0x306773);diamond(x,y+36,10,10,INK);
    diamond(x,y+36,7,7,AQUA);diamond(x,y+36,4,4,INK);
    box(x-10,y+53,21,2,AQUA);
}
void wayfinder(void){
    double dx=(target==3?12.5:ix[target])-px,dy=(target==3?1.1:iy[target])-py;
    double forward=dx*cs(dir)+dy*sn(dir), side=dy*cs(dir)-dx*sn(dir);
    int shift=clampi((int)(atan2(side,forward)*23),-64,64);
    veil(157,8,166,16,INK,186);
    box(171,15,139,1,0x776769);
    for(int i=-6;i<=6;i++)box(240+i*11,13,1,5,0xc8ab88);
    box(240,11,1,9,PALE);
    diamond(240+shift,15,5,6,INK);
    diamond(240+shift,15,3,4,AQUA);
    glyph(160,12,60,1,GOLD);glyph(315,12,62,1,GOLD);
}
void mapview(void){
    int l=165,t=60;
    veil(l-9,t-22,168,183,INK,226);
    centered(t-15,"FOUNDRY  /  NORTH",1,PALE);
    for(int i=0;i<CELLS;i++)if(world[i])box(l+(i%SIDE)*6,t+(i/SIDE)*6,6,6,world[i]==4?AQUA:0x807178);
    for(int i=0;i<ENEMIES;i++)if(alive[i])box(l+(int)(ex[i]*6)-1,t+(int)(ey[i]*6)-1,3,3,HOT);
    for(int i=0;i<ITEMS;i++)if(!taken[i]){
        int a=l+(int)(ix[i]*6),b=t+(int)(iy[i]*6);
        if(i<3)diamond(a,b,3,4,AQUA);
        else glyph(a-2,b-3,43,1,PALE);
    }
    int x=l+(int)(px*6),y=t+(int)(py*6);
    disc(x,y,3,GOLD);line(x,y,x+(int)(cs(dir)*8),y+(int)(sn(dir)*8),PALE);
}
void hud(void){
    wayfinder();
    veil(8,8,91,16,INK,205);
    diamond(16,15,4,6,AQUA);diamond(16,15,2,3,INK);
    label(25,12,"CORES",1,PALE); number(65,12,collected,1,1,AQUA);label(74,12,"/ 3",1,PALE);
    veil(396,8,76,16,INK,205);
    label(403,12,"KILLS",1,GOLD);number(438,12,frags,2,1,PALE);label(451,12,"/12",1,GREY);
    veil(8,238,120,24,INK,218);
    box(15,247,11,4,HOT);box(19,243,3,12,HOT);
    number(33,243,hp,3,2,hp<=30?HOT:PALE);
    for(int i=0;i<10;i++)box(73+i*5,244,4,12,(hp>i*10)?HOT:STEEL);
    veil(352,238,120,24,INK,218);
    label(359,243,"ARC DRIVER",1,PALE);
    for(int i=0;i<10;i++)box(359+i*6,254,5,2,(i<10-recoil)?AQUA:STEEL);
    label(428,243,"INF",2,AQUA);
    int c=hitmark?HOT:PALE;
    for(int s=-1;s<=1;s+=2){
        box(240+s*7-2,135,5,1,c);box(240,135+s*7-2,1,5,c);
        if(hitmark){line(240+4*s,131,240+9*s,126,c);line(240+4*s,139,240+9*s,144,c);}
    }
    dot(240,135,AQUA);
    if(feedback||backend_hint||dist2(px,py,12.5,1.0)<2.8){
        veil(145,32,190,15,INK,198);
        if(backend_hint)centered(36,indexed?"DEVICE LIGHT MAP":"DIRECT LIGHTS",1,GOLD);
        else if(feedback)centered(36,message==1?"CORE RECOVERED":message==2?"ALL CORES / REACH NORTH GATE":message==3?"ARMOUR RESTORED":message==4?"GATE LOCKED / FIND ALL CORES":"USE AT NORTH GATE",1,AQUA);
        else centered(36,collected==3?"E / OPEN NORTH GATE":"NORTH GATE LOCKED",1,AQUA);
    }
    if(show_map)mapview();
}
void logo(int left,int top,const char *name,int scale,int tint){
    int n=letters(name);
    for(int layer=4;layer>=0;layer--){
        for(int j=0;j<7*scale;j++){
            int y=top+j+layer;
            int off=(7*scale-j)/5;
            for(int i=0;i<n;i++)for(int k=0;k<5;k++){
                int mask=typeface[(name[i]-32)*5+k];
                if(mask&(1<<(j/scale))){
                    int c=layer?(layer==1?0xaf3623:INK):mixc(tint,0x812320,j*80/(7*scale));
                    box(left+off+(6*i+k)*scale,y,scale+1,1,c);
                }
            }
        }
    }
}
void menu(void){
    if(mode==0){
        for(int x=0;x<285;x++){
            int alpha=clampi(236-imax(0,x-205)*3,0,255);
            veil(x,0,1,HEIGHT,0x0f101b,alpha);
        }
        box(22,28,19,2,HOT);label(48,26,"E C A I   /   0 1",1,AQUA);
        logo(18,51,"RIFT",7,PALE);logo(18,112,"FOUNDRY",5,HOT);
        label(23,169,"COLLECT THREE CORES.",1,PALE);
        label(23,181,"OPEN THE NORTH GATE.",1,PALE);
        box(22,209,154,24,HOT);box(26,213,2,16,INK);
        label(35,217,"ENTER  /  TAP TO START",1,INK);
        label(23,247,"M  MAP     E  USE     SPACE  FIRE",1,0xc7b7a7);
    }else{
        veil(0,0,WIDTH,HEIGHT,INK,168);
        veil(76,60,328,148,INK,227);
        int c=mode==4?HOT:AQUA;
        box(76,60,328,2,c);box(76,206,328,2,c);
        centered(77,"E C A I   /   R I F T   F O U N D R Y",1,c);
        centered(100,mode==3?"GATE OPEN":mode==4?"SIGNAL LOST":"PAUSED",4,PALE);
        if(mode==2){
            centered(145,"WASD  MOVE    ARROWS  TURN    SHIFT  RUN",1,PALE);
            centered(160,"E  USE    M  MAP    SPACE  FIRE    B  LIGHTS",1,PALE);
        }else{
            label(144,148,"CORES",1,PALE);number(182,148,collected,1,1,c);
            label(208,148,"KILLS",1,PALE);number(246,148,frags,2,1,c);
            number(278,148,ticks/60,4,1,c);label(308,148,"SEC",1,PALE);
        }
        centered(183,mode==2?"ENTER  /  TAP TO RESUME":"ENTER  /  TAP TO RESTART",1,c);
    }
}
void draw_game(void){
    if(mode==0){
        double old=py; int saved_dir=dir;
        py=19.9; dir=2830; scene(); sprites(); py=old; dir=saved_dir;
    }else{scene();sprites();}
    if(mode!=0)weapon();
    if(flash||ping){
        int level=flash?flash:ping;
        for(int i=0;i<level*2;i++){
            int col=flash?0xe33720:0x29f6df,f=(2*level-i)*4;
            veil(i,i,WIDTH-2*i,1,col,f);veil(i,HEIGHT-1-i,WIDTH-2*i,1,col,f);
            veil(i,i,1,HEIGHT-2*i,col,f);veil(WIDTH-1-i,i,1,HEIGHT-2*i,col,f);
        }
    }
    if(mode==1)hud();else menu();
}
