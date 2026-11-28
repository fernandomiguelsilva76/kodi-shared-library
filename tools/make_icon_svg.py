#!/usr/bin/env python3
"""Writes tools/icon.svg: a shield holding the shared library (a disk stack wrapped in film strip)
linked to two TVs, on a warm sunburst. Then run tools/render_icon.py to turn it into the PNG icons."""
import math
import os

HERE = os.path.dirname(os.path.abspath(__file__))
INK = '#0D1838'          # outline colour (cartoon style, like most Kodi add-on icons)


def rays(cx, cy, n=18, r=420, half_angle=4.2):
    out = []
    for i in range(n):
        a = math.radians(i * 360.0 / n)
        d = math.radians(half_angle)
        p1 = (cx + r * math.sin(a - d), cy - r * math.cos(a - d))
        p2 = (cx + r * math.sin(a + d), cy - r * math.cos(a + d))
        out.append('<polygon points="%d,%d %.1f,%.1f %.1f,%.1f"/>' % (cx, cy, p1[0], p1[1], p2[0], p2[1]))
    return '\n    '.join(out)


def sprockets(cx, top, rx, ry, y_off, w=12, h=8):
    """Small holes along the front of the film band (follows the cylinder's curve)."""
    out = []
    for x in range(int(cx - rx + 16), int(cx + rx - 8), 22):
        t = (x + w / 2.0 - cx) / rx
        y = top + ry * math.sqrt(max(0.0, 1 - t * t)) + y_off
        out.append('<rect x="%d" y="%.1f" width="%d" height="%d" rx="2"/>' % (x, y - h / 2.0, w, h))
    return '\n    '.join(out)


def tv(x, y, w=172, h=118):
    sx, sy, sw, sh = x + 14, y + 14, w - 28, h - 28
    cx, cy = sx + sw / 2.0, sy + sh / 2.0
    return '''
  <g filter="url(#shadow)">
    <rect x="{cx0}" y="{sy2}" width="36" height="20" fill="#24345E" stroke="{ink}" stroke-width="8"/>
    <rect x="{bx}" y="{by}" width="96" height="16" rx="8" fill="#24345E" stroke="{ink}" stroke-width="8"/>
    <rect x="{x}" y="{y}" width="{w}" height="{h}" rx="18" fill="#24345E" stroke="{ink}" stroke-width="10"/>
    <rect x="{sx}" y="{sy}" width="{sw}" height="{sh}" rx="8" fill="url(#screen)"/>
    <path d="M{sx} {sy3} L{sx2} {sy} L{sx4} {sy} Z" fill="#FFFFFF" opacity="0.18"/>
    <polygon points="{p1x},{p1y} {p1x},{p2y} {p3x},{cy}" fill="#FFFFFF" stroke="{ink}" stroke-width="5" stroke-linejoin="round"/>
  </g>'''.format(ink=INK, x=x, y=y, w=w, h=h, sx=sx, sy=sy, sw=sw, sh=sh, cy=cy,
                 cx0=x + w / 2.0 - 18, sy2=y + h - 4, bx=x + w / 2.0 - 48, by=y + h + 14,
                 sy3=sy + sh * 0.65, sx2=sx + sw * 0.45, sx4=sx + sw * 0.75,
                 p1x=cx - 16, p1y=cy - 24, p2y=cy + 24, p3x=cx + 26)


def svg():
    cx, top, rx, ry, bottom = 256, 118, 80, 24, 222
    return '''<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512">
  <defs>
    <radialGradient id="bg" cx="256" cy="220" r="380" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#FFE97A"/>
      <stop offset="0.42" stop-color="#FFB300"/>
      <stop offset="1" stop-color="#E8590C"/>
    </radialGradient>
    <linearGradient id="shield" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#3D63B8"/>
      <stop offset="1" stop-color="#18295C"/>
    </linearGradient>
    <linearGradient id="metal" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="#B0BEC5"/>
      <stop offset="0.32" stop-color="#FFFFFF"/>
      <stop offset="1" stop-color="#78909C"/>
    </linearGradient>
    <linearGradient id="screen" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#5BE3F2"/>
      <stop offset="1" stop-color="#0277BD"/>
    </linearGradient>
    <linearGradient id="check" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#5EE08C"/>
      <stop offset="1" stop-color="#1E9E54"/>
    </linearGradient>
    <filter id="shadow" x="-25%" y="-25%" width="150%" height="150%">
      <feDropShadow dx="0" dy="7" stdDeviation="6" flood-color="#4A1F00" flood-opacity="0.45"/>
    </filter>
    <filter id="glow" x="-50%" y="-50%" width="200%" height="200%">
      <feGaussianBlur stdDeviation="5"/>
    </filter>
  </defs>

  <rect width="512" height="512" fill="url(#bg)"/>
  <g fill="#FFF6CC" opacity="0.38">
    {rays}
  </g>

  <!-- shield -->
  <g filter="url(#shadow)">
    <path d="M256 48 L420 100 V236 C420 346 348 414 256 458 C164 414 92 346 92 236 V100 Z"
          fill="url(#shield)" stroke="{ink}" stroke-width="12" stroke-linejoin="round"/>
  </g>
  <path d="M256 74 L398 119 V236 C398 330 338 390 256 430" fill="none" stroke="#FFFFFF"
        stroke-opacity="0.2" stroke-width="8" stroke-linecap="round"/>

  <!-- links from the library to both TVs -->
  <g fill="none" stroke-linecap="round">
    <path d="M196 236 C160 262 140 282 134 306" stroke="#7FF3FF" stroke-width="16" opacity="0.55" filter="url(#glow)"/>
    <path d="M316 236 C352 262 372 282 378 306" stroke="#7FF3FF" stroke-width="16" opacity="0.55" filter="url(#glow)"/>
    <path d="M196 236 C160 262 140 282 134 306" stroke="#4DD0E1" stroke-width="9" stroke-dasharray="2 16"/>
    <path d="M316 236 C352 262 372 282 378 306" stroke="#4DD0E1" stroke-width="9" stroke-dasharray="2 16"/>
  </g>

  <!-- the shared library: disk stack wrapped in film strip -->
  <g filter="url(#shadow)">
    <path d="M{x0} {top} V{bottom} A{rx} {ry} 0 0 0 {x1} {bottom} V{top}" fill="url(#metal)"
          stroke="{ink}" stroke-width="10" stroke-linejoin="round"/>
    <path d="M{x0} {b1} A{rx} {ry} 0 0 0 {x1} {b1} V{b2} A{rx} {ry} 0 0 1 {x0} {b2} Z" fill="#263238"
          stroke="{ink}" stroke-width="6" stroke-linejoin="round"/>
    <g fill="#FFD54F">
    {holes_top}
    {holes_bottom}
    </g>
    <path d="M{x0} {b3} A{rx} {ry} 0 0 0 {x1} {b3}" fill="none" stroke="{ink}" stroke-width="5" opacity="0.5"/>
    <ellipse cx="{cx}" cy="{top}" rx="{rx}" ry="{ry}" fill="#F5F7F8" stroke="{ink}" stroke-width="10"/>
    <ellipse cx="{cx}" cy="{top}" rx="{rxi}" ry="{ryi}" fill="none" stroke="#B0BEC5" stroke-width="4"/>
  </g>
  {tv_left}
  {tv_right}

  <!-- safeguard check -->
  <g filter="url(#shadow)">
    <circle cx="256" cy="352" r="36" fill="url(#check)" stroke="{ink}" stroke-width="10"/>
    <path d="M238 352 L251 366 L276 338" fill="none" stroke="#FFFFFF" stroke-width="10"
          stroke-linecap="round" stroke-linejoin="round"/>
  </g>
</svg>
'''.format(rays=rays(256, 220), ink=INK, cx=cx, top=top, rx=rx, ry=ry, bottom=bottom,
           x0=cx - rx, x1=cx + rx, b1=top + 34, b2=top + 70, b3=top + 98, rxi=rx - 22, ryi=ry - 8,
           holes_top=sprockets(cx, top + 34, rx, ry, 7),
           holes_bottom=sprockets(cx, top + 70, rx, ry, -7),
           tv_left=tv(46, 300), tv_right=tv(294, 300))


if __name__ == '__main__':
    path = os.path.join(HERE, 'icon.svg')
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        f.write(svg())
    print('wrote', path)
