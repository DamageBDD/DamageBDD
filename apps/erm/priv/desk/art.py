"""Resolution-independent artwork for ERM Desk. The pet has no idle timer."""
from math import pi, sin
import cairo


def _rgb(hexcode):
    return tuple(c / 255 for c in bytes.fromhex(hexcode))


def _paint(cr, colour):
    if isinstance(colour, str):
        cr.set_source_rgb(*_rgb(colour))
    else:
        _, top, _, bottom = cr.path_extents()
        gradient = cairo.LinearGradient(0, top, 0, bottom)
        for i, c in enumerate(colour):
            gradient.add_color_stop_rgb(i / (len(colour) - 1), *_rgb(c))
        cr.set_source(gradient)


def _box(cr, x, y, w, h, r, colour):
    for a, (cx, cy) in enumerate(((x+w-r, y+h-r), (x+r, y+h-r),
                                  (x+r, y+r), (x+w-r, y+r))):
        cr.arc(cx, cy, r, a*pi/2, (a+1)*pi/2)
    cr.close_path()
    _paint(cr, colour)
    cr.fill()


def _path(cr, colour, width, *points):
    for x, y in points:
        cr.line_to(x, y)
    _paint(cr, colour)
    if width:
        cr.set_line_width(width)
        cr.stroke()
    else:
        cr.fill()


def _home(cr):
    _box(cr, 44, 11, 8, 19, 2, ('fff8df', 'd3a080'))
    _box(cr, 10, 26, 44, 31, 5, ('fff8e2', 'ffdbb4'))
    _path(cr, 'fff8e2', 0, (10, 27), (32, 9), (54, 27))
    _path(cr, 'e3b296', 0, (10, 29), (32, 11), (54, 29), (54, 35), (32, 17), (10, 35))
    roof = ((7, 29), (30, 10), (32, 9), (34, 10), (57, 29))
    _path(cr, 'ffcbc0', 8, *roof)
    cr.translate(0, 1)
    _path(cr, ('ffab88', 'f45b54'), 8, *roof)
    _box(cr, 24, 32, 16, 24, 4, ('405374', '657fa0'))
    _box(cr, 24, 43, 16, 13, 0, ('576f91', '657fa0'))
    _box(cr, 35, 44, 3, 3, 1.5, 'ffcc78')
    _box(cr, 29, 21, 6, 6, 3, '659abc')


def _folder(cr, key):
    back, lip, front = {
        'downloads': ('23989e', 'b4fff7', ('62e7d7', '20b6c3')),
        'documents': ('4869cb', 'd6e3ff', ('91b5ff', '617aec')),
        'folder': ('db8a34', 'fff5b0', ('ffda74', 'ffa547')),
    }[key]
    _box(cr, 5, 10, 26, 22, 5, back)
    _path(cr, back, 0, (26, 10), (29, 11), (37, 18), (26, 18))
    _box(cr, 5, 16, 54, 38, 5, back)
    _box(cr, 9, 20, 46, 18, 3, ('ffffff', 'd8e7ff'))
    _box(cr, 4, 24, 56, 31, 6, lip)
    _box(cr, 4, 25.5, 56, 30, 6, front)
    if key == 'downloads':
        _path(cr, '106178', 4, (32, 32), (32, 48))
        _path(cr, '106178', 4, (25, 41), (32, 48), (39, 41))
    if key == 'documents':
        _box(cr, 24, 30, 16, 20, 2, '455fb7')
        _box(cr, 24, 29, 16, 20, 2, ('ffffff', 'eaf2ff'))
        for i, width in enumerate((10, 10, 6)):
            _box(cr, 27, 33 + 4*i, width, 2, 1, '6e82c4')


def _trash(cr):
    _box(cr, 23, 7, 18, 13, 4, 'cdddea')
    _box(cr, 27, 11, 10, 7, 1, '637d9b')
    _path(cr, ('8396b9', 'edf4ff', 'b8cde5'), 0, (11, 18), (53, 18),
          (50, 53), (47, 57), (17, 57), (14, 53))
    for x, dx in ((21, 1), (32, 0), (43, -1)):
        _path(cr, 'f2fbff', 4, (x, 29), (x+dx, 49))
        _path(cr, '859eb9', 4, (x, 28), (x+dx, 48))
    _box(cr, 7, 14, 50, 8, 4, ('ffffff', 'c7d9ee'))


def _weather(cr):
    cr.save()
    cr.translate(25, 26)
    for _ in range(10):
        _path(cr, 'ffd477', 3, (0, -21), (0, -18))
        cr.rotate(pi/5)
    cr.restore()
    _box(cr, 11, 12, 28, 28, 14, ('fff591', 'ff9d36'))
    cr.move_to(21, 54)
    cr.curve_to(7, 54, 8, 35, 21, 35)
    cr.curve_to(24, 18, 48, 17, 50, 34)
    cr.curve_to(63, 34, 64, 54, 50, 54)
    _paint(cr, ('ffffff', 'd3eaff'))
    cr.fill()


def draw(cr, key, size):
    """Paint one icon within a square in logical pixels."""
    cr.save()
    cr.scale(size/64, size/64)
    cr.set_line_cap(cairo.LINE_CAP_ROUND)
    cr.set_line_join(cairo.LINE_JOIN_ROUND)
    cr.push_group()
    if key == 'home':
        _home(cr)
    elif key == 'trash':
        _trash(cr)
    elif key == 'weather':
        _weather(cr)
    else:
        _folder(cr, key)
    icon = cr.pop_group()
    cr.save()
    cr.translate(0, 2)
    cr.set_source_rgba(0.02, 0.07, 0.12, 0.22)
    cr.mask(icon)
    cr.restore()
    cr.set_source(icon)
    cr.paint()
    cr.restore()


# Pixel rows, two logical pixels per cell. Blank cells preserve the wallpaper.
_COLOURS = {k: _rgb(v) for k, v in {
    '#': '362535', 'o': 'ffac54', 's': 'df713c', 'w': 'fff4db',
    'p': 'ff9589', 'h': 'ff6a89', 'z': 'c6e7ff',
}.items()}
_CAT = (
    '   ##        ##',
    '   #o#      #o#',
    '   #po######op#  #######',
    '   #poosososoop###ooosooo##',
    '  #oooosososoooo#oooosssooo#',
    '  #ssoooooooooss#ooooossooo#  ##',
    '  #ooooooooooooo#ooooooooooo##oo#',
    '  #opooowwwooopo#ooooooooooo#os#',
    '   #wwwwo#owwww#woooooooooo#sos#',
    '   #wwwwwwwwwww#wwwwwwwwooossos#',
    '    ##wwwwwww##wwwwwwwwwwwwww##',
    '   #www#####www#wwwwwww######',
    '    ###     ###########',
)
_HEART = (' hh hh ', 'hwhhhhh', 'hhhhhhh', ' hhhhh ', '  hhh  ', '   h   ')
_Z = ('zzzz', '  z ', ' z  ', 'zzzz')


def cat(cr, frame):
    """A sleeping cat (0) or one tap animation (1–20), in 78 × 64."""
    cr.save()
    cr.set_antialias(cairo.ANTIALIAS_NONE)

    def pixels(rows, x, y, scale=2):
        for i, row in enumerate(rows):
            for j, p in enumerate(row):
                if p != ' ':
                    cr.set_source_rgb(*_COLOURS[p])
                    cr.rectangle(x+j*scale, y+i*scale, scale, scale)
                    cr.fill()

    y = 34 - 2*round(6*sin(pi*frame/20))
    pixels(_CAT, 5, y)
    for x in (17, 29):
        if frame:
            pixels(('#', '#'), x, y+12)
        else:
            pixels(('###',), x-2, y+12)
    if not frame:
        pixels(_Z, 30, 25, 1)
        pixels(_Z, 39, 15)
    else:
        pixels(_HEART, 18, 12-frame//2)
        if frame > 4:
            pixels(_HEART, 42, 24-frame)
    cr.restore()
