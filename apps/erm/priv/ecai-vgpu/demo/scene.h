// Modified for the CUDA Driver API guest port of Rift Foundry.
// Shading and drawing. Integer light falloff keeps the two execution paths
// exactly comparable. The static map is computed once at process start.
double depth[WIDTH];
int horizon;
int radiance(int x,int y){
    if(indexed)return (int)lightfield[y*FIELD+x];
    int red=0,blue=0;
    for(int l=0;l<light_count;l++){
        int dx=lx[l]-x,dy=ly[l]-y,r=radius[l]*radius[l],remain=r-dx*dx-dy*dy;
        if(remain>0){
            int glow=(remain*126)/r;
            if(tone[l])blue+=glow;
            else red+=glow;
        }
    }
    return (imin(190,red)<<8)|imin(180,blue);
}
int lit(int col,int light,int brightness){
    int r=light>>8,b=light&255;
    return rgb(((col>>16)*brightness>>8)+r/2,
        ((((col>>8)&255)*brightness)>>8)+(r>>3)+(b>>2),
        (((col&255)*brightness)>>8)+(b>>2));
}
int sky[1280*144];
void sky_art(void){
    for(int x=0;x<1280;x++){
        int ridge=101+(int)(sn(x*37)*8+sn(x*13)*14+sn(x*99)*3)+grit(x,9)%4;
        int ridge2=115+(int)(sn(x*29)*8+sn(x*55)*5)+grit(x,10)%5;
        int tower=grit(x/19,5);
        int peak=(tower&63)+48;
        for(int y=0;y<144;y++){
            int c=y<62?mixc(0x27152e,0xee4822,y*4):mixc(0xee4822,0xffcc64,imin(254,(y-62)*4));
            int v=grit(x/15+y/2,y/2);
            if(v<46&&y<92)c=mixc(c,0x562030,23);
            if(y<60&&grit(x,y)==3)c=PALE;
            if(y>ridge)c=mixc(0xa4342a,0xff9f45,imin(250,(y-ridge)*5));
            if(x%19>3&&(tower&4)&&y>peak){
                int w=x%19;
                if(y>peak+8||(w>=9&&w<=11))c=w==5?0x9c3c34:0x572332;
                if(y>peak+10&&w==7&&y%4<2)c=GOLD;
            }
            if(y>ridge2)c=0x382231;
            sky[y*1280+x]=c;
        }
    }
}
void background(void){
    int shift=dir*1280/4096+1280;
    for(int y=0;y<horizon;y++) for(int x=0;x<WIDTH;x++){
        int u=(shift+((x-240)*4)/5)%1280;
        pixels[y*WIDTH+x]=0xff000000u|sky[clampi(135-horizon+y,0,143)*1280+u];
    }
    int sun=240+(((3072-dir+2048)&4095)-2048)*5/13;
    if(sun>-80&&sun<WIDTH+80){
        int cy=horizon-77;
        for(int a=0;a<5;a++)ring(sun,cy,37+a,0xff963a);
        ring(sun,cy,46,0xe9752e);
        ring(sun,cy,49,0xff8533);
        for(int k=0;k<32;k++){
            int a=k*128;
            int r=k%4?46:54;
            line(sun+(int)(cs(a)*42),cy+(int)(sn(a)*42),sun+(int)(cs(a)*r),cy+(int)(sn(a)*r),GOLD);
        }
        disc(sun,cy,37,0xffb039);disc(sun,cy,35,0xffeca3);
        disc(sun,cy-2,33,0x611e29);disc(sun,cy-3,32,0x231522);
        for(int j=0;j<3;j++)dot(sun+grit(j,4)%26-13,cy+grit(j,3)%28-14,0x623345);
        line(sun-61,cy+19,sun-32,cy+19,GOLD);
        line(sun+30,cy+16,sun+70,cy+16,GOLD);
        line(sun-63,cy+22,sun-39,cy+22,0xff8233);
    }
    for(int n=0;n<90;n++){
        int x=(grit(n,14)*7+ticks/7)%WIDTH;
        int y=(grit(n,2)*3+144*400000-(ticks%1000000)/(2+n%6))%144;
        if(y<horizon)dot(x,y,(n%2)?GOLD:0xffdf89);
    }
}
void scene(void){
    double dx=cs(dir),dy=sn(dir);
    horizon=135+(int)(sn(stride*2)*1.7)+imax(0,recoil-6);
    background();
    for(int y=horizon;y<HEIGHT;y++){
        double d=121.0/(y-horizon+0.5);
        double u=px+d*(dx+dy),v=py+d*(dy-dx);
        double du=-dy*d/240.0,dv=dx*d/240.0;
        int bright=clampi((int)(338-d*46),66,250);
        for(int x=0;x<WIDTH;x++){
            int col=0x251d29;
            if(u>=0&&v>=0&&u<SIDE&&v<SIDE){
                int a=(int)(u*64),b=(int)(v*64);
                int tex=atlas[((b&63)*64)+(a&63)];
                int l=radiance(a>>1,b>>1);
                col=lit(tex,l,bright);
                if(((a%64==8||a%64==55)&&b%64>17&&b%64<46)&&((int)u==12||(int)v==17)){
                    col=shade(GOLD,bright);
                }
            }
            pixels[y*WIDTH+x]=0xff000000u|col;
            u+=du;v+=dv;
        }
    }
    for(int x=0;x<WIDTH;x++){
        double plane=(x-240)/240.0;
        double ax=dx-dy*plane,ay=dy+dx*plane;
        double d=cast_ray(px,py,ax,ay);
        depth[x]=d;
        int size=(int)(240.0/d),bottom=horizon+size/2;
        int high=size*(material==2?86:material==4?107:70)/64;
        int top=bottom-high;
        double hx=px+ax*d,hy=py+ay*d;
        int u=(int)(64*(sidehit?hx:hy))&63;
        int tx=clampi((int)(hx*32),0,799),ty=clampi((int)(hy*32),0,799);
        int l=radiance(tx,ty);
        int brightness=clampi((int)((sidehit?285:221)-d*19),65,256);
        int end=imin(HEIGHT,bottom);
        for(int y=imax(0,top);y<end;y++){
            int v=(y-top)*64/high;
            int tex=atlas[material*4096+v*64+u];
            int col=lit(tex,l,brightness);
            if((tex>>16)>210||((tex>>8)&255)>200)col=tex;
            if(y-top<imax(1,size/69))col=0xffa457;
            if(d>6)col=mixc(col,0x924134,imin(160,(int)(d-6)*16));
            if(recoil>7&&d<3.0)col=mixc(col,0xffae45,48);
            dot(x,y,col);
        }
    }
}
int order[64], count_draw;
double zs[64],us[64];
void add_sprite(int id,double x,double y){
    double dx=x-px,dy=y-py;
    double z=cs(dir)*dx+sn(dir)*dy,u=cs(dir)*dy-sn(dir)*dx;
    if(z<0.12||fabs(u)>z+0.62)return;
    zs[id]=z;us[id]=u;
    int i=count_draw;
    while(i>0&&zs[order[i-1]]<z){order[i]=order[i-1];i--;}
    order[i]=id;count_draw++;
}
void sprites(void){
    count_draw=0;
    for(int i=0;i<ENEMIES;i++)if(alive[i]||hurt[i])add_sprite(i,ex[i],ey[i]);
    for(int i=0;i<ITEMS;i++)if(!taken[i])add_sprite(i+ENEMIES,ix[i],iy[i]);
    for(int i=0;i<SHOTS;i++)if(life[i])add_sprite(i+ENEMIES+ITEMS,bx[i],by[i]);
    for(int k=0;k<count_draw;k++){
        int id=order[k];
        double z=zs[id];
        int mid=240+(int)(us[id]*240.0/z);
        int art=id<ENEMIES?(id>=10?6:5):id<ENEMIES+3?7:id<ENEMIES+ITEMS?8:9;
        int size=imax(2,(int)((art==5?215:art==6?264:art==7?148:art==8?127:52)/z));
        int cy=horizon+(int)(sn(ticks*17+id*677)*size/17.0);
        if(art==8)cy=horizon+(int)(78.0/z);
        if(art==9)cy=horizon;
        int x0=mid-size/2,y0=cy-size/2;
        int erupt=id<ENEMIES&&!alive[id];
        if(art!=9&&!erupt){
            int floor_y=horizon+(int)(120.0/z),w=size*2/5;
            for(int a=imax(0,mid-w);a<=imin(WIDTH-1,mid+w);a++)if(z<depth[a]){
                int h=(w-abs(mid-a))/6;
                for(int b=imax(0,floor_y-h);b<imin(HEIGHT,floor_y+h);b++)
                    dot(a,b,shade(pixels[b*WIDTH+a],114));
            }
        }
        if(erupt){
            for(int i=0;i<18;i++){
                int angle=i*731, rad=(19-hurt[id])*size/28;
                int x=mid+(int)(cs(angle)*rad),y=cy+(int)(sn(angle)*rad);
                if(x>=0&&x<WIDTH&&depth[x]>z)disc(x,y,1+hurt[id]*size/350,(i%2)?HOT:GOLD);
            }
            continue;
        }
        int white=id<ENEMIES&&hurt[id]>4;
        for(int a=imax(0,x0);a<imin(WIDTH,x0+size);a++){
            if(z>=depth[a])continue;
            int u=(a-x0)*64/size;
            for(int b=imax(0,y0);b<imin(HEIGHT,y0+size);b++){
                int v=(b-y0)*64/size;
                int col=atlas[art*4096+v*64+u];
                if(col)dot(a,b,white?0xffffe9:col);
            }
        }
    }
}
