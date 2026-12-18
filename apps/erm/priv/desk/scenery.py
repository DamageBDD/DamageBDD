"""ERM's three built-in backgrounds. Paint once per size, no animation timer."""

from math import tau
from random import Random

import cairo


# Sky, sun, glow, distant rock, alpenglow, successive ridges, and deep water.
_THEMES = {
    'dusk': ('0f2348 284c78 807298 ed928b ffb77f ffdb9d',
             'fff6d0 ffa46f 967291 ffd6ba 625e86 374e71 183950 0b263d 061828 124364'),
    'dawn': ('103866 2876a2 72b7c5 fbc9a6 ffe0ac fff0d0',
             'fffce3 ffcc84 7096ae fff8e4 507e9a 2c6783 134c62 0a3447 051e2d 046985'),
    'night': ('080d28 141b45 32396e 69558c b47797 ee9c98',
              'f5f5ff c4c7ff 584e7d bcb2de 3d3868 282c58 151d40 09152d 050b1c 15224a'),
}


def _rgb(code):
    return tuple(n / 255 for n in bytes.fromhex(code))


def _mix(a, b, t):
    return tuple(x + t * (y - x) for x, y in zip(a, b))


def _gradient(start, end, stops):
    g = cairo.LinearGradient(0, start, 0, end)
    for offset, color in stops:
        g.add_color_stop_rgb(offset, *color)
    return g


def _glow(c, x, y, radius, color, opacity):
    g = cairo.RadialGradient(x, y, 0, x, y, radius)
    g.add_color_stop_rgba(0, *color, opacity)
    g.add_color_stop_rgba(1, *color, 0)
    c.set_source(g)
    c.rectangle(x - radius, y - radius, radius * 2, radius * 2)
    c.fill()


def _path(c, points):
    for x, y in points:
        c.line_to(x, y)


def _ridge(rng, points):
    """Irregular skyline between the fixed peaks."""
    for (x, y), (u, v) in zip(points, points[1:]):
        yield x, y
        steps = int((u - x) / 5)
        drift = 0
        for i in range(1, steps):
            drift = drift * .66 + rng.uniform(-2.6, 2.6)
            yield x + (u - x) * i / steps, y + (v - y) * i / steps + drift
    yield points[-1]


def _pine(c, x, y, h):
    """One subpath per tree. Batch the whole forest into a single fill."""
    c.move_to(x, y - h)
    branches = ((.06, .28), (.025, .25), (.1, .47), (.05, .43),
                (.13, .66), (.07, .6), (.17, .88), (.014, .83), (.014, 1))
    for k, v in branches:
        c.line_to(x + k * h, y - h + v * h)
    for k, v in reversed(branches):
        c.line_to(x - k * h, y - h + v * h)
    c.close_path()


def _fir(c, rng, x, y, height):
    """A layered silhouette for the taller foreground trees."""
    left = []
    right = []
    for i in range(1, 21):
        h = i / 20
        for side, points in ((-1, left), (1, right)):
            span = side * (.011 + h * .15) * height * rng.uniform(.72, 1.17)
            base = y - height * (1 - h + rng.uniform(0, .02))
            points.extend([(x + span * .72, base),
                           (x + span * .68, base - height * .012),
                           (x + span, base + height * (.02 + .02 * h)),
                           (x + span * .34, base + height * .012)])
    c.move_to(x, y - height)
    _path(c, left)
    _path(c, reversed(right))
    c.close_path()


def render(width: int, height: int, theme: str) -> cairo.ImageSurface:
    if width <= 0 or height <= 0:
        raise ValueError("Expected positive wallpaper dimensions")
    sky, palette = _THEMES.get(theme, _THEMES['dusk'])
    sky = list(map(_rgb, sky.split()))
    sun, glow, rock, snow, far, mid, near, woods, ink, depth = map(_rgb, palette.split())
    surface = cairo.ImageSurface(cairo.FORMAT_RGB24, width, height)
    c = cairo.Context(surface)
    # Bound the number of detail paths during transient one-pixel resizes.
    w = min(5200, width * 1000 / height)
    c.scale(width / w, height / 1000)
    scale = min(1, w / 900)
    rng = Random(11)
    sx, sy, r = .449 * w, 421, 72 * scale
    c.set_source(_gradient(0, 622, zip((0, .30, .54, .74, .88, 1), sky)))
    c.paint()
    _glow(c, sx, sy + 60, 460, glow, .53)
    _glow(c, sx, sy, r * 2.5, sun, .42)

    # Sparse stars and backlit wisps.
    for _ in range(int(w / (5 if theme == 'night' else 19))):
        x, y = rng.uniform(0, w), rng.uniform(0, 330)
        c.set_source_rgba(*sun, rng.uniform(.2, .9) * (1 - y / 380))
        c.arc(x, y, rng.uniform(.45, 1.35), 0, tau)
        c.fill()
    c.set_source_rgb(*sun)
    c.arc(sx, sy, r, 0, tau)
    c.fill()
    for _ in range(int(w / 68)):
        x, y = rng.uniform(0, w), rng.uniform(280, 495)
        span = rng.uniform(25, 155) * scale
        c.set_source_rgba(*sky[5], rng.uniform(.10, .28))
        _path(c, [(x - span, y), (x, y - 3), (x + span * .44, y - 9),
                  (x + span, y - 5), (x + span * .55, y - 2)])
        c.fill()

    # Place the skyline in proportion to the monitor and keep the sun round.
    def ridge(points, light, dark, base, trees=0):
        line = list(_ridge(rng, [(x * w, y) for x, y in points]))
        c.set_source(_gradient(min(y for _, y in line), base, [(0, light), (1, dark)]))
        _path(c, line)
        c.line_to(line[-1][0], base)
        c.line_to(line[0][0], base)
        c.close_path()
        if trees:
            for x, y in line:
                _pine(c, x, y + 7, rng.uniform(.32, 1) * trees + 8)
        c.fill()

    horizon = 610
    ridge([(0, 360), (.20, 422), (.24, 391), (.31, 493), (.34, 462), (.395, 513),
           (.427, 488), (.46, 531), (.50, 485), (.525, 496), (.57, 411), (.60, 432),
           (.668, 326), (.692, 367), (.701, 363), (.768, 449), (.88, 403), (1, 377)],
          rock, _mix(sky[-1], rock, .25), horizon)
    # Fractured, sun-facing snow fields.
    c.set_source_rgba(*snow, .86)
    for face in [
        [(.668, 326), (.633, 380), (.643, 372), (.621, 423), (.65, 384),
         (.657, 386), (.663, 352), (.671, 366), (.673, 351), (.69, 386)],
        [(.57, 411), (.544, 461), (.558, 446), (.553, 473), (.574, 431), (.59, 427)],
        [(.24, 391), (.231, 418), (.242, 407), (.252, 434), (.257, 430), (.27, 457)],
    ]:
        _path(c, [(x * w, y) for x, y in face])
        c.fill()
    ridge([(0, 318), (.12, 391), (.17, 362), (.235, 465), (.265, 453), (.323, 517),
           (.375, 527), (.425, 582), (.5, 596), (.57, 560), (.623, 485), (.672, 504),
           (.736, 417), (.755, 428), (.821, 359), (.93, 407), (1, 352)],
          far, _mix(sky[4], rock, .65), horizon)
    ridge([(0, 395), (.085, 424), (.17, 498), (.235, 514), (.285, 561), (.406, 601),
           (.51, 610), (.628, 586), (.68, 539), (.728, 522), (.78, 461), (.85, 456),
           (1, 341)], mid, _mix(mid, rock, .57), horizon)

    # Lake, broad vertical reflection and shimmering ripples.
    c.set_source(_gradient(horizon, 1000, [(0, sky[4]), (.13, rock), (.53, depth), (1, ink)]))
    c.rectangle(0, horizon, w, 390)
    c.fill()
    c.save()
    c.rectangle(0, horizon, w, 390)
    c.clip()
    c.translate(sx, horizon)
    c.scale(.53 * scale, 1)
    _glow(c, 0, 0, 356, sky[4], .86)
    c.restore()
    for _ in range(int(w / 2)):
        x, y = rng.uniform(0, w), rng.uniform(611, 990)
        c.set_source_rgba(*(sky[4] if rng.random() < .5 else ink), rng.uniform(.025, .17))
        c.rectangle(x, y, rng.uniform(8, 94) * scale, rng.uniform(.6, 2.8))
        c.fill()
    for _ in range(120):
        t = rng.random()
        x, y = rng.gauss(sx, (21 + t * 54) * scale), horizon + 310 * t * t
        c.set_source_rgba(*sun, .72 * (1 - t))
        span = rng.uniform(6, 60) * scale
        c.rectangle(x - span / 2, y, span, rng.uniform(.7, 3))
        c.fill()

    # Successive headlands frame the water.
    c.set_source_rgba(*near, .26)
    for edge, direction, extent, y in [(0, 1, .385, 625), (w, -1, .43, 648),
                                       (0, 1, .285, 674), (w, -1, .30, 701)]:
        for dy in range(0, 25, 3):
            end = edge + direction * w * (extent - dy * .003 + rng.uniform(-.03, .01))
            c.rectangle(edge, y + dy, end - edge, rng.uniform(.9, 2.5))
    c.fill()
    ridge([(0, 411), (.14, 504), (.22, 555), (.32, 600), (.385, 624)], near, mid, 625, 9)
    ridge([(.57, 646), (.715, 579), (.773, 556), (.892, 458), (1, 452)], near, mid, 648, 16)
    ridge([(0, 490), (.134, 567), (.193, 629), (.285, 672)], near, woods, 674, 31)
    ridge([(.7, 699), (.79, 644), (.847, 600), (1, 502)], near, woods, 701, 37)

    # A few swifts high above the pass.
    c.set_source_rgb(*woods)
    for x, y, size in [(.321, 337, 13), (.35, 323, 9), (.363, 350, 8), (.298, 365, 7)]:
        c.save()
        c.translate(w * x, y)
        c.scale(scale * size, scale * size)
        c.move_to(-1, -.4)
        c.curve_to(-.6, -.4, -.18, -.3, 0, 0)
        c.curve_to(.24, -.37, .61, -.53, 1, -.5)
        c.curve_to(.49, -.34, .22, -.16, 0, .31)
        c.close_path()
        c.fill()
        c.restore()

    # A single sail crossing the pool of light.
    c.save()
    c.translate(w * .55, 778)
    c.scale(scale, scale)
    c.set_source_rgba(*ink, .65)
    _path(c, [(-27, 4), (25, 4), (8, 8), (19, 10), (-8, 13), (14, 15), (-4, 23)])
    c.fill()
    c.set_source_rgb(*ink)
    _path(c, [(-24, -4), (29, -6), (19, 1), (-19, 1)])
    c.rectangle(-3, -69, 1.7, 66)
    c.fill()
    c.set_source_rgb(*sky[4])
    _path(c, [(0, -58), (21, -10), (0, -9)])
    c.fill()
    c.set_source_rgb(*sun)
    c.move_to(-5, -69)
    c.curve_to(-12, -39, -23, -34, -25, -10)
    c.line_to(-5, -9)
    c.fill()
    c.restore()

    ridge([(0, 645), (.099, 704), (.156, 811), (.24, 856), (.36, 1000)],
          woods, ink, 1008, 76 * scale)
    ridge([(.62, 1000), (.74, 949), (.82, 852), (.912, 808), (1, 711)],
          woods, ink, 1008, 62 * scale)
    c.set_source_rgb(*ink)
    for edge, direction in [(0, 1), (w, -1)]:
        for _ in range(int(w / 44)):
            d = rng.random()
            x = edge + direction * w * .29 * d
            _fir(c, rng, x, 943 + d * 100, (1 - d) * rng.uniform(170, 507) * scale + 40)
        c.fill()
    return surface
