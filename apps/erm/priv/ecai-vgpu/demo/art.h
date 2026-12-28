// Pixel art is generated locally. Atlas pages are 64 by 64 and index zero
// is transparent for the billboard sprites.
#define INK 0x100f19
#define PALE 0xffedcc
#define GOLD 0xffab42
#define HOT 0xff5825
#define AQUA 0x55f7df
#define STEEL 0x464455
#define GREY 0x918a88
#define SLATE 0x252330
int atlas[12*4096];
int page,art_ready;
int rgb(int r,int g,int b){
    return (clampi(r,0,255)<<16)|(clampi(g,0,255)<<8)|clampi(b,0,255);
}
int mixc(int a,int b,int f){
    int t=256-f;
    return (((((a>>16)&255)*t+((b>>16)&255)*f)>>8)<<16) |
           (((((a>>8)&255)*t+((b>>8)&255)*f)>>8)<<8) |
           (((a&255)*t+(b&255)*f)>>8);
}
int shade(int c,int f){
    return (((((c>>16)&255)*f)>>8)<<16)|((((((c>>8)&255)*f)>>8))<<8)|(((c&255)*f)>>8);
}
int grit(int x,int y){
    int n=(x*317+y*7919+131)&32767;
    return ((n*n*1 + 2017*n + 1597)>>7)&255;
}
void dot(int x,int y,int c){
    if(page>=0){
        if(x>=0&&x<64&&y>=0&&y<64)atlas[page*4096+y*64+x]=c;
    }else if(x>=0&&x<WIDTH&&y>=0&&y<HEIGHT)pixels[y*WIDTH+x]=0xff000000u|c;
}
void box(int x,int y,int w,int h,int c){
    int xmax=imin(page<0?WIDTH:64,x+w), ymax=imin(page<0?HEIGHT:64,y+h);
    for(int b=imax(0,y);b<ymax;b++)for(int a=imax(0,x);a<xmax;a++)dot(a,b,c);
}
void line(int x,int y,int u,int v,int c){
    int n=imax(abs(x-u),abs(y-v));
    if(!n){dot(x,y,c);return;}
    for(int i=0;i<=n;i++)dot(x+(u-x)*i/n,y+(v-y)*i/n,c);
}
void disc(int x,int y,int r,int c){
    for(int j=-r;j<=r;j++){
        int d=(int)sqrt(r*r-j*j);
        box(x-d,y+j,d*2+1,1,c);
    }
}
void ring(int x,int y,int r,int c){
    for(int k=0;k<4096;k+=12)dot(x+(int)(cs(k)*r),y+(int)(sn(k)*r),c);
}
void diamond(int x,int y,int w,int h,int c){
    for(int j=-h;j<=h;j++){
        int d=w*(h-abs(j))/h;
        box(x-d,y+j,d*2+1,1,c);
    }
}
void wall_art(int mat){
    page=mat;
    for(int y=0;y<64;y++) for(int x=0;x<64;x++){
        int n=grit(x,y),a=imin(x,63-x),b=imin(y,63-y);
        int c=0;
        if(mat==0){
            int t=grit(x/8,y/8)%12;
            c=rgb(54+t,48+t,56+t);
            if(a==0||b==0)c=INK;
            else if(x==1||y==1)c=0x847679;
            else if(a==2||b==2)c=0x282633;
            else if((a==5||b==5)&&a+b>14)c=0x423941;
            if(a+b<11)c=a+b==10?0xb38656:0x242331;
            if(a==7&&b==7)c=0xd29054;
            if(a>11&&a<24&&b>10&&b<13)c=(x%4==0)?0x645b59:0x241f2c;
        }else if(mat==1){
            int z=(x+((y/16)&1)*16)&31;
            int h=y&15;
            int q=grit((x+((y/16)&1)*16)/32,y/16)%27;
            c=rgb(80+q,64+q,70+q);
            if(!z||!h)c=0x1b1925;
            if(z==1||h==1)c=0xb6866d;
            if(z==31||h==15)c=0x302633;
            if((z<5||z>27)&&h==4)c=0x362b31;
        }else{
            c=(a<7?0x4c4147:0x33303d);
            if(a==0||a==7||a==11||a==12)c=INK;
            if(a==1||a==8||a==13)c=0x978384;
            if(a>14)c=b<12?0x413945:0x524654;
            if(a>16&&b==12)c=INK;
            if(a>16&&b==13)c=0x827075;
            if(a>17&&b>16&&b<29)c=(y%4<2?INK:0x776068);
            if(a>=2&&a<=4&&b>9&&b<28)c=(mat==3?HOT:0x8f6455);
            if(a==3&&b>10&&b<27&&mat==3)c=0xffdf75;
            if(a<7&&b%12==5)c=INK;
        }
        if(mat){
            if(b==0||b==6||b==57)c=INK;
            if(y==1||y==57)c=0xbe9373;
            if(b>=2&&b<=5)c=a%8==0?INK:0x524147;
            if(b==7)c=0x211925;
            if(b>7&&b<10&&mat==2)c=((x+y)%10>4?GOLD:INK);
        }
        int g=(n%27)-13;
        if(n<5)g-=24;
        dot(x,y,rgb((c>>16)+g,((c>>8)&255)+g,(c&255)+g));
    }
    if(mat==3||mat==4){
        int accent=mat==4?AQUA:HOT;
        box(16,8,32,48,INK);
        for(int y=10;y<54;y++)box(18,y,28,1,(y%4==0)?0x381e26:0x221821);
        diamond(32,31,14,20,accent);
        diamond(32,31,12,17,INK);
        diamond(32,31,8,12,accent);
        diamond(32,31,5,8,INK);
        diamond(32,31,2,5,PALE);
        for(int i=0;i<3;i++)box(26+5*i,52,3,1,accent);
    }
}
void drone_art(int heavy){
    page=5+heavy;
    int core=heavy?AQUA:GOLD, plate=heavy?0x85bec4:0xc72c21;
    int rim=heavy?0xd5fffd:0xff8952;
    ring(32,29,23,0xbd3021);ring(32,29,22,core);
    for(int k=0;k<12;k++){
        int a=k*4096/12;
        box(31+(int)(cs(a)*23),28+(int)(sn(a)*23),3,3,HOT);
    }
    for(int j=0;j<2;j++){
        int s=j*2-1;
        for(int i=0;i<3;i++){
            int x=32+s*(26-i*3),y=13+i*12;
            for(int w=-2;w<=2;w++)line(x+w,y,32+s*10,y+20,INK);
            for(int w=-1;w<=1;w++)line(x+w,y+2,32+s*12,y+17,plate);
            line(x,y,32+s*9,y+17,rim);
        }
        line(32+s*9,36,32+s*18,54,INK);
        line(32+s*8,37,32+s*17,52,HOT);
    }
    diamond(32,32,11,28,INK);
    diamond(32,32,9,24,plate);
    diamond(32,36,4,20,core);
    disc(32,31,16,INK);disc(32,31,14,plate);disc(32,32,12,0x521526);
    for(int s=-1;s<=1;s+=2){
        for(int r=0;r<7;r++)line(32+s*2,26+r,32+s*(18-r),14+r,plate);
        line(32,26,32+s*18,14,rim);
        line(32,27,32+s*18,15,rim);
        line(32,40,32+s*14,33,rim);
        line(32,41,32+s*11,37,INK);
        line(32+s*4,38,32+s*6,45,core);
    }
    diamond(32,31,16,8,INK);diamond(32,31,12,5,HOT);
    diamond(32,31,9,4,core);disc(32,31,3,PALE);
    box(31,27,2,9,INK);dot(31,29,PALE);
    diamond(32,17,3,6,INK);diamond(32,16,1,3,core);
    if(heavy){ring(32,29,26,AQUA);ring(32,29,27,INK);}
}
void build_art(void){
    if(art_ready)return;
    for(int m=0;m<5;m++)wall_art(m);
    drone_art(0);drone_art(1);
    page=7;
    ring(32,31,25,0x38c3b5);ring(32,31,23,0x308581);
    diamond(32,31,15,29,INK);diamond(32,31,13,27,AQUA);
    diamond(32,31,10,23,0x117e8c);diamond(32,31,7,17,0x1d344e);
    diamond(32,31,4,12,PALE);line(32,6,32,54,AQUA);
    for(int k=0;k<4;k++)diamond(6+k*17,31,2,4,PALE);
    page=8;
    box(9,16,46,33,INK);box(11,18,42,27,0xdbdcc5);
    box(13,21,38,22,0x22333c);box(28,23,8,18,AQUA);box(22,28,20,8,AQUA);
    box(21,11,22,5,INK);box(25,13,14,3,0xb6cebb);
    page=9;
    diamond(32,32,29,30,HOT);disc(32,32,22,0xff3520);
    disc(32,32,16,GOLD);disc(32,32,11,0xffffd1);
    page=-1;art_ready=1;
}
