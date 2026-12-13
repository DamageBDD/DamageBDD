#ifndef GTKNODE4_ORBIT_SCENES_H
#define GTKNODE4_ORBIT_SCENES_H

#include <stdlib.h>

/* Aurora is a pair of translucent ruled surfaces. Vary the sweep across each
 * rib so the contours fold over one another rather than stacking flat waves. */
enum { GN4_RIBS = 78, GN4_STRANDS = 29 };
typedef struct {
  Gn4Vertex foot, rise;
  double bow;
} Gn4RibbonRib;

static void gn4_ribbon_ribs(Gn4RibbonRib ribs[], int layer, double t, double beat) {
  for (int i = 0; i <= GN4_RIBS; i++) {
    double u = 2. * i / GN4_RIBS - 1., end = 1. - u * u;
    double phase = 3.7 * u + .24 * t + layer * 2.35;
    double crest = sin(phase), fold = cos(phase);
    double lift = sin(4.9 * u - .18 * t + layer * 1.7);
    double tail = .13 + .87 * end;
    ribs[i].foot =
        (Gn4Vertex){1.53 * u + .13 * end * fold, .33 * crest + .12 * layer,
                    (.56 + .17 * beat) * crest * tail + .21 * lift - .48 + .13 * layer};
    ribs[i].rise = (Gn4Vertex){(.19 + .16 * beat) * tail * fold, .40 * tail * lift,
                               tail * (.83 + .21 * fold + .26 * lift + beat * .52)};
    ribs[i].bow = tail * (.24 + .16 * beat) * cos(4.3 * u + .26 * t + layer);
  }
}

static Gn4Projection gn4_ribbon_point(const Gn4Camera *cam, const Gn4RibbonRib *rib,
                                      double v, double arc) {
  Gn4Vertex p = {rib->foot.x + v * rib->rise.x + arc * rib->bow,
                 rib->foot.y + v * rib->rise.y + .32 * arc * rib->bow,
                 rib->foot.z + v * rib->rise.z + .5 * arc * rib->bow};
  return gn4_project(cam, p);
}

static void gn4_ribbon_line(cairo_t *cr, const Gn4Camera *cam, const Gn4RibbonRib ribs[],
                            double v, gboolean reverse) {
  double arc = sin(G_PI * v);
  for (int i = 0; i <= GN4_RIBS; i++) {
    int k = reverse ? GN4_RIBS - i : i;
    Gn4Projection p = gn4_ribbon_point(cam, &ribs[k], v, arc);
    if (i == 0 && !reverse)
      cairo_move_to(cr, p.x, p.y);
    else
      cairo_line_to(cr, p.x, p.y);
  }
}

static void gn4_ribbon_color(cairo_t *cr, const Gn4Camera *cam, int layer, double alpha) {
  const double palette[][3] = {
      {.34, 1., .64}, {.14, .95, .92}, {.35, .56, 1.}, {.78, .39, 1.}, {1., .38, .62}};
  cairo_pattern_t *ink = cairo_pattern_create_linear(cam->x - 1.55 * cam->scale, cam->y,
                                                     cam->x + 1.55 * cam->scale, cam->y);
  for (int i = 0; i < 5; i++) {
    const double *rgb = palette[layer ? i : 4 - i];
    cairo_pattern_add_color_stop_rgba(ink, i / 4., rgb[0], rgb[1], rgb[2], alpha);
  }
  cairo_set_source(cr, ink);
  cairo_pattern_destroy(ink);
}

static void gn4_draw_aurora(cairo_t *cr, const Gn4Camera *stage, double t, double yaw,
                            double pitch, double beat) {
  Gn4Camera cam = *stage;
  /* Keep the curtains in front of the listener, including after long playback.
   * Horizontal drag changes the view through the folds; vertical drag tilts it. */
  double turn = .4 * sin(yaw - .48) + .14 * sin(.16 * t);
  double tilt = 1.17 + .46 * sin(pitch - .82);
  cam.cy = cos(turn);
  cam.sy = sin(turn);
  cam.cp = cos(tilt);
  cam.sp = sin(tilt);
  cam.scale *= 1.07;
  cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
  for (int layer = 0; layer < 2; layer++) {
    Gn4RibbonRib ribs[GN4_RIBS + 1];
    gn4_ribbon_ribs(ribs, layer, t, beat);
    gn4_ribbon_line(cr, &cam, ribs, 0., FALSE);
    gn4_ribbon_line(cr, &cam, ribs, 1., TRUE);
    cairo_close_path(cr);
    gn4_ribbon_color(cr, &cam, layer, .065 + .07 * beat);
    cairo_fill(cr);

    gn4_ribbon_color(cr, &cam, layer, (layer ? .57 : .32) + .16 * beat);
    cairo_set_line_width(cr, .75 + .32 * beat);
    for (int j = 1; j < GN4_STRANDS; j++)
      gn4_ribbon_line(cr, &cam, ribs, (double)j / GN4_STRANDS, FALSE);
    cairo_stroke(cr);
    gn4_ribbon_color(cr, &cam, layer, layer ? .94 : .73);
    cairo_set_line_width(cr, 1.4 + beat);
    gn4_ribbon_line(cr, &cam, ribs, 0., FALSE);
    gn4_ribbon_line(cr, &cam, ribs, 1., FALSE);
    cairo_stroke(cr);
  }
}

/* Prism is a stellated icosahedron. Duplicate each face's three corners so
 * an onset can open the seams and push its raised ridge outward. Sort the
 * translucent facets back to front for each new view. */
enum { GN4_PRISM_FACES = 20, GN4_PRISM_FACETS = GN4_PRISM_FACES * 3 };
typedef struct {
  Gn4Projection p[3];
  double depth, light;
  int color;
} Gn4PrismFacet;

static Gn4Vertex gn4_prism_ring(int index, gboolean upper) {
  double angle = 2 * G_PI * (index + (upper ? 0. : .5)) / 5.;
  return (Gn4Vertex){.96 * cos(angle), .96 * sin(angle), upper ? .48 : -.48};
}

static void gn4_prism_face(Gn4PrismFacet out[3], const Gn4Camera *cam, int color,
                           Gn4Vertex a, Gn4Vertex b, Gn4Vertex c, double beat) {
  Gn4Vertex center = {(a.x + b.x + c.x) / 3., (a.y + b.y + c.y) / 3.,
                      (a.z + b.z + c.z) / 3.};
  Gn4Vertex axis = gn4_unit(center);
  Gn4Vertex edges[] = {a, b, c};
  double gap = .14 * beat, relief = .28 + .33 * beat;
  Gn4Projection corner[3],
      peak = gn4_project(cam, (Gn4Vertex){center.x + axis.x * (relief + gap),
                                          center.y + axis.y * (relief + gap),
                                          center.z + axis.z * (relief + gap)});
  for (int k = 0; k < 3; k++) {
    Gn4Vertex v = {edges[k].x + axis.x * gap, edges[k].y + axis.y * gap,
                   edges[k].z + axis.z * gap};
    corner[k] = gn4_project(cam, v);
  }
  for (int k = 0; k < 3; k++) {
    Gn4Projection u = corner[k], v = corner[(k + 1) % 3];
    /* Cross the projected edges with view-space depth to light each bevel. */
    Gn4Vertex e = {(v.x - u.x) / cam->scale, (v.y - u.y) / cam->scale, v.depth - u.depth};
    Gn4Vertex f = {(peak.x - u.x) / cam->scale, (peak.y - u.y) / cam->scale,
                   peak.depth - u.depth};
    Gn4Vertex n = gn4_unit(
        (Gn4Vertex){e.y * f.z - e.z * f.y, e.z * f.x - e.x * f.z, e.x * f.y - e.y * f.x});
    double light = .26 + .74 * fabs(-.38 * n.x - .55 * n.y + .74 * n.z);
    out[k] =
        (Gn4PrismFacet){{u, v, peak}, (u.depth + v.depth + peak.depth) / 3., light, color};
  }
}

static int gn4_prism_depth(const void *a, const void *b) {
  double x = ((const Gn4PrismFacet *)a)->depth, y = ((const Gn4PrismFacet *)b)->depth;
  return (x > y) - (x < y);
}

static void gn4_draw_prism(cairo_t *cr, const Gn4Camera *stage, double t, double beat) {
  const double palette[][3] = {
      {.12, .86, .92}, {.20, .54, 1.}, {.55, .36, 1.}, {.94, .35, .69}, {1., .61, .33}};
  Gn4Camera cam = *stage;
  cam.scale *= 1.015;
  Gn4PrismFacet facets[GN4_PRISM_FACETS];
  for (int i = 0; i < 5; i++) {
    Gn4Vertex a = gn4_prism_ring(i, TRUE), b = gn4_prism_ring(i + 1, TRUE);
    Gn4Vertex c = gn4_prism_ring(i, FALSE), d = gn4_prism_ring(i - 1, FALSE);
    Gn4PrismFacet *f = &facets[i * 12];
    gn4_prism_face(f, &cam, i, a, b, (Gn4Vertex){0, 0, 1.25}, beat);
    gn4_prism_face(f + 3, &cam, i, c, b, a, beat);
    gn4_prism_face(f + 6, &cam, (i + 1) % 5, d, c, a, beat);
    gn4_prism_face(f + 9, &cam, (i + 1) % 5, c, d, (Gn4Vertex){0, 0, -1.25}, beat);
  }
  qsort(facets, GN4_PRISM_FACETS, sizeof(facets[0]), gn4_prism_depth);
  cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
  for (int i = 0; i < GN4_PRISM_FACETS; i++) {
    const Gn4PrismFacet *f = &facets[i];
    const double *rgb = palette[f->color];
    double light = f->light;
    cairo_move_to(cr, f->p[0].x, f->p[0].y);
    cairo_line_to(cr, f->p[1].x, f->p[1].y);
    cairo_line_to(cr, f->p[2].x, f->p[2].y);
    cairo_close_path(cr);
    cairo_set_source_rgba(cr, rgb[0] * light, rgb[1] * light, rgb[2] * light,
                          .64 + .15 * beat);
    cairo_fill_preserve(cr);
    cairo_set_source_rgba(cr, .22 + .78 * rgb[0], .22 + .78 * rgb[1], .22 + .78 * rgb[2],
                          .40 + .32 * light + .18 * beat);
    cairo_set_line_width(cr, .72 + .36 * beat);
    cairo_stroke(cr);
    /* Fine cut lines catch the light on selected front-facing facets. */
    if (light > .71 && f->depth > 0.) {
      cairo_set_line_width(cr, .6);
      cairo_set_source_rgba(cr, .84, .94, 1., .26);
      for (int j = 1; j <= 3; j++) {
        double mix = .09 * j;
        cairo_move_to(cr, f->p[0].x * (1 - mix) + f->p[2].x * mix,
                      f->p[0].y * (1 - mix) + f->p[2].y * mix);
        cairo_line_to(cr, f->p[1].x * (1 - mix) + f->p[2].x * mix,
                      f->p[1].y * (1 - mix) + f->p[2].y * mix);
      }
      cairo_stroke(cr);
    }
  }
  /* A few distant crystalline motes give the rotating solid a frame. */
  for (int i = 0; i < 9; i++) {
    double a = 2 * G_PI * i / 9. + .075 * t;
    Gn4Projection p =
        gn4_project(stage, (Gn4Vertex){1.54 * cos(a), 1.54 * sin(a), .44 * sin(a * 2.)});
    if (p.depth < .5 && hypot(p.x - cam.x, p.y - cam.y) < cam.scale * 1.2)
      continue;
    const double *rgb = palette[i % 5];
    double r = (i % 3 == 0 ? 2.6 : 1.4) * (1. + beat * .8);
    cairo_move_to(cr, p.x - r, p.y);
    cairo_line_to(cr, p.x, p.y - 1.5 * r);
    cairo_line_to(cr, p.x + r, p.y);
    cairo_line_to(cr, p.x, p.y + 1.5 * r);
    cairo_close_path(cr);
    cairo_set_source_rgba(cr, rgb[0], rgb[1], rgb[2], .76);
    cairo_fill(cr);
  }
}
#endif
