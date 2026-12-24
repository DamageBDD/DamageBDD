#include <cairo.h>
#include <pango/pangocairo.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
static int text(cairo_t *cr,const char *s,int x,int y,int w,int h,int size,int bold){
 PangoLayout *l=pango_cairo_create_layout(cr); PangoFontDescription *f=pango_font_description_new();
 pango_font_description_set_family(f,"DejaVu Sans"); pango_font_description_set_weight(f,bold?PANGO_WEIGHT_BOLD:PANGO_WEIGHT_NORMAL);
 pango_layout_set_text(l,s,-1); pango_layout_set_width(l,w*PANGO_SCALE); pango_layout_set_wrap(l,PANGO_WRAP_WORD_CHAR);
 int tw,th; do {pango_font_description_set_absolute_size(f,size*PANGO_SCALE); pango_layout_set_font_description(l,f); pango_layout_get_pixel_size(l,&tw,&th); if(tw<=w&&th<=h)break;}while(--size>=12);
 int ok=size>=12; if(ok){cairo_move_to(cr,x,y);pango_cairo_show_layout(cr,l);} pango_font_description_free(f);g_object_unref(l);return ok;
}
int main(int argc,char **argv){
 if(argc!=9)return 64; int w=atoi(argv[2]),h=atoi(argv[3]); if(w<256||h<256||w>4096||h>4096)return 64;
 uint32_t seed=(uint32_t)strtoul(argv[4],NULL,10); int doom=!strcmp(argv[5],"crypto_doom"); if(!doom&&strcmp(argv[5],"geometric"))return 64;
 cairo_surface_t *s=cairo_image_surface_create(CAIRO_FORMAT_ARGB32,w,h); cairo_t *c=cairo_create(s);
 cairo_set_source_rgb(c,.035,.045,.065);cairo_paint(c);
 double r=doom?1:.15,g=doom?.25:.8,b=doom?.08:.95;
 for(int i=0;i<48;i++){seed=seed*1664525u+1013904223u;double x=(seed%10000)/10000.0*w;seed=seed*1664525u+1013904223u;double y=(seed%10000)/10000.0*h*.44;cairo_set_source_rgba(c,r,g,b,.16);cairo_arc(c,x,y,w*(.02+i*.002),0,6.2831853);cairo_stroke(c);}
 cairo_set_source_rgb(c,r,g,b); int m=w/12; cairo_rectangle(c,m,h*.47,w/8,h*.008);cairo_fill(c);
 cairo_set_source_rgb(c,.96,.96,.96);int ok=text(c,argv[6],m,h*.50,w-2*m,h*.24,w/10,1);
 cairo_set_source_rgb(c,r,g,b);ok=ok&&text(c,argv[7],m,h*.76,w-2*m,h*.10,w/25,0);
 cairo_set_source_rgb(c,.9,.9,.9);ok=ok&&text(c,argv[8],m,h*.89,w-2*m,h*.08,w/24,1);
 cairo_status_t status=ok?cairo_surface_write_to_png(s,argv[1]):CAIRO_STATUS_INVALID_SIZE;cairo_destroy(c);cairo_surface_destroy(s);return status==CAIRO_STATUS_SUCCESS?0:65;
}
